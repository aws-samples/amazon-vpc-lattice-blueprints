#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Tests the deployed pattern and explains each result: the command it runs, the public address it reached (the proxy), which
# layer answers (the proxy, VPC Lattice or the service), the VPC the request entered VPC Lattice from, the identity the proxy
# passed on and the principal VPC Lattice authorized. It reads the deployment outputs of the IaC you name, sets up the identities
# itself (IAM Roles Anywhere credentials for each workload, Amazon Cognito test users) and deletes the test users on exit.
#
# Usage: test.sh terraform|cloudformation [-v] [workloads] [users] [attacks] [mqtt] [logs] [W1 ... M3]   (no step or test runs them all; -v prints each request and response in full)
#
# Set CURL to choose the curl binary.

set -o pipefail

usage() {
  sed -n 's/^# Usage: test.sh/Usage: test.sh/p' "${BASH_SOURCE[0]}"
}

PATTERN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IAC=""
VERBOSE=0
STEPS=()
FULL_STEPS=()
TESTS=()
ALL_TESTS="W1 W2 W3 W4 W5 U1 U2 U3 A1 A2 A3 A4 A5 A6 A7 A8 A9 M1 M2 M3"
step_of() {
  case "$1" in
    W*) echo workloads ;;
    U*) echo users ;;
    A*) echo attacks ;;
    M*) echo mqtt ;;
  esac
}
for arg in "$@"; do
  upper=$(tr '[:lower:]' '[:upper:]' <<< "${arg}")
  case "${arg}" in
    terraform | cloudformation) IAC=${arg} ;;
    -v | --verbose) VERBOSE=1 ;;
    workloads | users | attacks | mqtt | logs) STEPS+=("${arg}") FULL_STEPS+=("${arg}") ;;
    [WwUuAaMm][0-9])
      case " ${ALL_TESTS} " in
        *" ${upper} "*) TESTS+=("${upper}") STEPS+=("$(step_of "${upper}")") ;;
        *)
          printf 'Unknown test %s. The tests are: %s\n' "${arg}" "${ALL_TESTS}" >&2
          exit 2
          ;;
      esac
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
done
[ -n "${IAC}" ] || {
  usage >&2
  exit 2
}
# FULL_STEPS run every test; a test you name runs alone, in its step. Naming nothing runs everything.
if [ ${#STEPS[@]} -eq 0 ]; then
  STEPS=(workloads users attacks mqtt logs)
  FULL_STEPS=("${STEPS[@]}")
fi
wants() {
  case " ${STEPS[*]} " in *" $1 "*) return 0 ;; esac
  return 1
}
# selected <id>: whether the run includes this test, because you named it or the whole step
selected() {
  case " ${FULL_STEPS[*]-} ${TESTS[*]-} " in *" $(step_of "$1") "* | *" $1 "*) return 0 ;; esac
  return 1
}

# Colors on a terminal, unless NO_COLOR is set (https://no-color.org). Each layer has its own color: the proxy magenta, VPC Lattice
# blue and the service yellow, so you can see at a glance which one answered.
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  BOLD=$'\033[1m' DIM=$'\033[2m' ITALIC=$'\033[3m' INVERSE=$'\033[7m' RESET=$'\033[0m'
  RED=$'\033[31m' GREEN=$'\033[32m' YELLOW=$'\033[33m' BLUE=$'\033[34m' MAGENTA=$'\033[35m' CYAN=$'\033[36m'
else
  BOLD="" DIM="" ITALIC="" INVERSE="" RESET="" RED="" GREEN="" YELLOW="" BLUE="" MAGENTA="" CYAN=""
fi
die() {
  printf '%sError:%s %s\n' "${RED}" "${RESET}" "$*" >&2
  exit 1
}
WIDTH=$(tput cols 2> /dev/null || echo 100)
RULE=$(printf '%.0s─' $(seq $((WIDTH < 100 ? WIDTH : 100))))
section() { printf '\n%s%s%s\n%s%s  %s%s\n%s%s%s\n' "${CYAN}" "${RULE}" "${RESET}" "${BOLD}" "${CYAN}" "$1" "${RESET}" "${CYAN}" "${RULE}" "${RESET}"; }
note() { printf '%s%s%s\n' "${DIM}" "$*" "${RESET}"; }
# line <label> <value>: the label in its own color column, so the values line up and stand out
line() { printf '    %s%-8s%s %s\n' "${CYAN}" "$1" "${RESET}" "$2"; }
# test_header <id> <title>: the test ID as a badge
test_header() { printf '\n  %s%s %s %s %s%s%s\n' "${BOLD}${INVERSE}" "" "$1" "" "${RESET} " "${BOLD}$2" "${RESET}"; }
skip() { printf '    %s%s– SKIP%s   %s\n' "${BOLD}" "${YELLOW}" "${RESET}" "$1"; }
# Identity values in bold
em() { printf '%s%s%s' "${BOLD}" "$1" "${RESET}"; }

# ---------- TOOLS ----------
for tool in jq aws aws_signing_helper openssl python3; do
  command -v "${tool}" > /dev/null || die "${tool} is not installed (the pattern README lists the testing prerequisites)."
done

WORK=$(mktemp -d)
CREATED_USERS=()
cleanup() {
  local u
  for u in "${CREATED_USERS[@]}"; do
    aws cognito-idp admin-delete-user --region "${REGION}" --user-pool-id "${USER_POOL_ID}" --username "${u}" 2> /dev/null
  done
  rm -rf "${WORK}"
}
trap cleanup EXIT

# ---------- DEPLOYMENT OUTPUTS ----------
# Each IaC writes its outputs to $WORK/outputs.json in the same shape, and says how to renew a workload certificate
load_terraform() {
  command -v terraform > /dev/null || die "terraform is not installed (the pattern README lists the testing prerequisites)."
  # Includes the sensitive workload_certificates output
  terraform -chdir="${PATTERN_DIR}/terraform" output -json 2> /dev/null |
    jq 'with_entries(.value = .value.value)' > "${WORK}/outputs.json" || die "could not read the Terraform outputs."
  RENEW_CERT="cd terraform && terraform apply -replace=tls_locally_signed_cert.<workload>"
}
# The stacks the Makefile deployed: set REGION and STACK_PREFIX as you did for make deploy. The workload certificates are
# the files make certificates wrote to cloudformation/.build.
load_cloudformation() {
  local region=${REGION:-eu-west-1} prefix=${STACK_PREFIX:-vpclattice-public-ingress} build="${PATTERN_DIR}/cloudformation/.build" stack
  for stack in common identity network backends broker proxy; do
    aws cloudformation describe-stacks --region "${region}" --stack-name "${prefix}-${stack}" --query 'Stacks[0].Outputs' --output json 2> /dev/null |
      jq --arg stack "${stack}" '{($stack): (map({(.OutputKey): .OutputValue}) | add)}' > "${WORK}/stack-${stack}.json" ||
      die "could not read the outputs of stack ${prefix}-${stack} in ${region} (set REGION and STACK_PREFIX as for make deploy)."
  done
  jq -s add "${WORK}"/stack-*.json > "${WORK}/stacks.json" || die "could not read the CloudFormation outputs."
  for w in billing reporting; do
    [ -f "${build}/${w}.pem" ] || die "no ${w} certificate in ${build}: run make certificates in cloudformation/."
  done
  jq --rawfile billing_cert "${build}/billing.pem" --rawfile billing_key "${build}/billing-key.pem" \
    --rawfile reporting_cert "${build}/reporting.pem" --rawfile reporting_key "${build}/reporting-key.pem" '{
    endpoints: {orders: .backends.OrdersEndpoint, payments: .backends.PaymentsEndpoint, mqtt: .broker.MqttEndpoint},
    vpc_ids: {ingress: .network.IngressVpcId, broker: .broker.BrokerVpcId},
    workload_certificates: {
      billing: {certificate: $billing_cert, private_key: $billing_key},
      reporting: {certificate: $reporting_cert, private_key: $reporting_key}
    },
    roles_anywhere: {
      trust_anchor_arn: .identity.TrustAnchorArn,
      profile_arn: .identity.ProfileArn,
      role_arns: {billing: .identity.WorkloadbillingRoleArn, reporting: .identity.WorkloadreportingRoleArn}
    },
    cognito: {
      user_pool_id: .identity.UserPoolId,
      client_id: .identity.ClientId,
      identity_pool_id: .identity.IdentityPoolId,
      login_provider: .identity.LoginProvider
    },
    log_groups: {vpc_lattice: .network.AccessLogGroup, proxy: .proxy.ProxyLogGroup, waf: .proxy.WafLogGroup}
  }' "${WORK}/stacks.json" > "${WORK}/outputs.json" || die "could not read the CloudFormation outputs."
  RENEW_CERT="cd cloudformation && make renew-certificates"
}
case "${IAC}" in
  terraform) load_terraform ;;
  cloudformation) load_cloudformation ;;
esac
out() { jq -r "$1" "${WORK}/outputs.json"; }
[ -n "$(out '.endpoints.orders // empty')" ] || die "no ${IAC} outputs: deploy the pattern first (the pattern README has the steps)."

ORDERS_URL=$(out .endpoints.orders)
PAYMENTS_URL=$(out .endpoints.payments)
MQTT_HOST=$(out '.endpoints.mqtt | split(":")[0]')
MQTT_PORT=$(out '.endpoints.mqtt | split(":")[1]')
TRUST_ANCHOR_ARN=$(out .roles_anywhere.trust_anchor_arn)
REGION=$(cut -d: -f4 <<< "${TRUST_ANCHOR_ARN}")
PROFILE_ARN=$(out .roles_anywhere.profile_arn)
BILLING_ROLE_ARN=$(out .roles_anywhere.role_arns.billing)
REPORTING_ROLE_ARN=$(out .roles_anywhere.role_arns.reporting)
USER_POOL_ID=$(out .cognito.user_pool_id)
USER_POOL_CLIENT_ID=$(out .cognito.client_id)
IDENTITY_POOL_ID=$(out .cognito.identity_pool_id)
LOGIN_PROVIDER=$(out .cognito.login_provider)
LATTICE_LOG_GROUP=$(out '.log_groups.vpc_lattice // empty')
INGRESS_VPC_ID=$(out '.vpc_ids.ingress // empty')

# Each workload's test certificate and key, readable only by you
CERT_DIR="${WORK}/certs"
(
  umask 077
  mkdir "${CERT_DIR}"
  for w in billing reporting; do
    out ".workload_certificates.${w}.certificate" > "${CERT_DIR}/${w}.crt"
    out ".workload_certificates.${w}.private_key" > "${CERT_DIR}/${w}.key"
  done
)

# A client certificate in PEM needs a curl built with OpenSSL: the Secure Transport build (macOS /usr/bin/curl) only takes
# PKCS#12 files or keychain identities. --aws-sigv4 with an unsigned payload needs 7.87 or later.
if [ -z "${CURL:-}" ]; then
  for candidate in /opt/homebrew/opt/curl/bin/curl /usr/local/opt/curl/bin/curl curl; do
    if command -v "${candidate}" > /dev/null && ! "${candidate}" --version | head -1 | grep -q SecureTransport; then
      CURL=${candidate}
      break
    fi
  done
  [ -n "${CURL:-}" ] || die "no curl built with OpenSSL found (macOS: brew install curl), or set CURL to one."
fi
CURL_VERSION=$("${CURL}" --version | awk 'NR==1 {print $2}')
[ "$(awk -F. '{print $1 * 10000 + $2 * 100 + $3}' <<< "${CURL_VERSION}")" -ge 78700 ] || die "${CURL} is ${CURL_VERSION}; 7.87 or later is needed."

ACCOUNT=$(cut -d: -f5 <<< "${BILLING_ROLE_ARN}")
CALLER_ACCOUNT=$(aws sts get-caller-identity --region "${REGION}" --query Account --output text 2> /dev/null) || die "the AWS CLI has no valid credentials; it needs them for the deployment account ${ACCOUNT} (test users, access logs)."
[ "${CALLER_ACCOUNT}" = "${ACCOUNT}" ] || die "your AWS CLI credentials are for account ${CALLER_ACCOUNT}, but the pattern is deployed in ${ACCOUNT}."

SUFFIX=$(python3 -c 'import secrets; print(secrets.token_hex(3))')
PASSWORD="Aa1!$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')"
START_MS=$(python3 -c 'import time; print(int(time.time() * 1000))')
PASSED=0
FAILED=0
FAILED_IDS=()

# ---------- IDENTITIES ----------
spiffe_id() { openssl x509 -in "${CERT_DIR}/$1.crt" -noout -text | grep -o 'URI:spiffe://[^, ]*' | head -1 | sed 's/^URI://'; }
role_arn() { [ "$1" = billing ] && echo "${BILLING_ROLE_ARN}" || echo "${REPORTING_ROLE_ARN}"; }
jwt_claim() {
  python3 -c 'import base64,json,sys; p=sys.argv[1].split(".")[1]; p+="="*(-len(p)%4); print(json.loads(base64.urlsafe_b64decode(p))[sys.argv[2]])' "$1" "$2"
}
# Runs a command with the credentials in $WORK/<identity>.creds instead of the AWS CLI's own
with_creds() {
  local c="${WORK}/$1.creds"
  shift
  env -u AWS_PROFILE -u AWS_DEFAULT_PROFILE AWS_ACCESS_KEY_ID="$(jq -r .AccessKeyId "${c}")" \
    AWS_SECRET_ACCESS_KEY="$(jq -r .SecretAccessKey "${c}")" AWS_SESSION_TOKEN="$(jq -r .SessionToken "${c}")" "$@"
}

# IAM Roles Anywhere exchanges the workload's certificate for credentials of its role
workload_creds() {
  local w=$1
  [ -s "${WORK}/${w}.creds" ] && return 0
  openssl x509 -in "${CERT_DIR}/${w}.crt" -noout -checkend 0 > /dev/null ||
    die "the ${w} certificate has expired (they're valid 24 hours). Recreate it: ${RENEW_CERT//<workload>/${w}}"
  aws_signing_helper credential-process --certificate "${CERT_DIR}/${w}.crt" --private-key "${CERT_DIR}/${w}.key" --region "${REGION}" \
    --trust-anchor-arn "${TRUST_ANCHOR_ARN}" --profile-arn "${PROFILE_ARN}" --role-arn "$(role_arn "${w}")" > "${WORK}/${w}.creds" ||
    die "IAM Roles Anywhere refused the ${w} certificate."
  printf '  %-10s certificate SAN  %s\n' "${w}" "$(spiffe_id "${w}")"
  printf '  %-10s IAM principal    %s\n' "" "$(with_creds "${w}" aws sts get-caller-identity --region "${REGION}" --query Arn --output text)"
}

# A Cognito test user signs in, and the identity pool exchanges its ID token for credentials of the users role
user_creds() {
  local u=$1 username="$1-${SUFFIX}" auth logins identity
  [ -s "${WORK}/${u}.creds" ] && return 0
  aws cognito-idp admin-create-user --region "${REGION}" --user-pool-id "${USER_POOL_ID}" --username "${username}" --message-action SUPPRESS > /dev/null ||
    die "could not create the test user ${username}."
  CREATED_USERS+=("${username}")
  aws cognito-idp admin-set-user-password --region "${REGION}" --user-pool-id "${USER_POOL_ID}" --username "${username}" --password "${PASSWORD}" --permanent
  auth=$(aws cognito-idp initiate-auth --region "${REGION}" --client-id "${USER_POOL_CLIENT_ID}" --auth-flow USER_PASSWORD_AUTH \
    --auth-parameters "USERNAME=${username},PASSWORD=${PASSWORD}" --query AuthenticationResult --output json) || die "${username} could not sign in."
  jq -r .AccessToken <<< "${auth}" > "${WORK}/${u}.token"
  logins="${LOGIN_PROVIDER}=$(jq -r .IdToken <<< "${auth}")"
  identity=$(aws cognito-identity get-id --no-sign-request --region "${REGION}" --identity-pool-id "${IDENTITY_POOL_ID}" \
    --logins "${logins}" --query IdentityId --output text) || die "the identity pool refused ${username}."
  aws cognito-identity get-credentials-for-identity --no-sign-request --region "${REGION}" --identity-id "${identity}" --logins "${logins}" \
    --query Credentials --output json | jq '{AccessKeyId, SecretAccessKey: .SecretKey, SessionToken}' > "${WORK}/${u}.creds" ||
    die "the identity pool gave ${username} no credentials."
  printf '  %-10s Cognito user     %s (sub %s)\n' "${u}" "${username}" "$(jwt_claim "$(token "${u}")" sub)"
  printf '  %-10s IAM principal    %s\n' "" "$(with_creds "${u}" aws sts get-caller-identity --region "${REGION}" --query Arn --output text)"
}
token() { cat "${WORK}/$1.token" 2> /dev/null; }
# The identities whose credentials a test signs with
needs() {
  case "$1" in
    W1 | W2 | W3 | A7) echo billing ;;
    W4 | W5) echo reporting ;;
    U? | A4 | A5 | A6 | A9) echo alice ;;
    A8) echo alice bob ;;
  esac
}

# ---------- REQUESTS ----------
# Quotes an argument for display, the way you would type it in a shell
shell_quote() {
  if [[ "$1" =~ ^[A-Za-z0-9_./:=@,+%-]+$ ]]; then printf '%s' "$1"; else printf "'%s'" "${1//\'/\'\\\'\'}"; fi
}
# Prints a command, with the secrets in it already replaced by placeholders
show_command() {
  local out="" arg
  for arg in "$@"; do out+="$(shell_quote "${arg}") "; done
  line run "${DIM}\$ ${out% }${RESET}"
}
# Whether an IPv4 address is public (on the internet) or private
address_scope() { python3 -c 'import ipaddress,sys; print("public" if ipaddress.ip_address(sys.argv[1]).is_global else "private")' "$1" 2> /dev/null; }

# new_test <id> <title> <what the client sends> <why the result is what it is>; then add the identity with send_*
# ARGS is what curl gets; SHOWN is the same command for display, with placeholders instead of the secrets
new_test() {
  ID=$1 TITLE=$2 SENDS=$3 WHY=$4
  ARGS=() SHOWN=()
  if selected "${ID}"; then SELECTED=1; else SELECTED=0; fi
}
send_cert() {
  [ "${SELECTED}" = 1 ] || return 0
  ARGS+=(--cert "${CERT_DIR}/$1.crt" --key "${CERT_DIR}/$1.key")
  SHOWN+=(--cert "$1.crt" --key "$1.key")
}
send_signature() {
  [ "${SELECTED}" = 1 ] || return 0
  local c="${WORK}/$1.creds"
  ARGS+=(--aws-sigv4 "aws:amz:${REGION}:vpc-lattice-svcs" --user "$(jq -r .AccessKeyId "${c}"):$(jq -r .SecretAccessKey "${c}")"
    -H "x-amz-security-token: $(jq -r .SessionToken "${c}")" -H 'x-amz-content-sha256: UNSIGNED-PAYLOAD')
  SHOWN+=(--aws-sigv4 "aws:amz:${REGION}:vpc-lattice-svcs" --user "<$1 access key ID>:<$1 secret access key>"
    -H "x-amz-security-token: <$1 session token>" -H 'x-amz-content-sha256: UNSIGNED-PAYLOAD')
}
# send_token <token> [whose token, for display]
send_token() {
  [ "${SELECTED}" = 1 ] || return 0
  ARGS+=(-H "x-user-token: $1")
  if [ -n "${2:-}" ]; then SHOWN+=(-H "x-user-token: <$2 access token>"); else SHOWN+=(-H "x-user-token: $1"); fi
}

result() {
  if [ "$1" = pass ]; then
    PASSED=$((PASSED + 1))
    printf '    %s%s✔ PASS%s   %s\n' "${BOLD}" "${GREEN}" "${RESET}" "$2"
  else
    FAILED=$((FAILED + 1))
    FAILED_IDS+=("${ID}")
    printf '    %s%s✘ FAIL%s   %s\n' "${BOLD}" "${RED}" "${RESET}" "$2"
  fi
}

layer_name() {
  case "$1" in
    service) echo "${YELLOW}the service${RESET}" ;;
    proxy) echo "${MAGENTA}the proxy${RESET}" ;;
    lattice) echo "${BLUE}VPC Lattice${RESET}" ;;
    network) echo "${RED}no answer${RESET}" ;;
    *) echo "${RED}an unidentified layer${RESET}" ;;
  esac
}

# check <expected status (a case pattern)> <expected layer: service, proxy or lattice> <url> [curl arguments]
check() {
  [ "${SELECTED}" = 1 ] || return 0
  local want=$1 layer=$2 url=$3 code got body="${WORK}/body" headers="${WORK}/headers" message trace=()
  shift 3
  [ "${VERBOSE}" = 1 ] && trace=(-v)
  test_header "${ID}" "${TITLE}"
  line sends "${SENDS}"
  show_command curl ${SHOWN[@]+"${SHOWN[@]}"} "$@" "${url}"
  : > "${body}"
  local out remote
  out=$("${CURL}" -sS -o "${body}" -D "${headers}" -w '%{http_code} %{remote_ip}' --max-time 20 ${trace[@]+"${trace[@]}"} ${ARGS[@]+"${ARGS[@]}"} "$@" "${url}" 2> "${WORK}/curl.err")
  code=${out%% *} remote=${out#* }
  code=${code:-000}
  [ -n "${remote}" ] && [ "${remote}" != "${out}" ] && line public "connected to ${remote}:443 ($(address_scope "${remote}") address: $(layer_name proxy))"

  # The proxy's own rejections are RBAC (403) and JWT (401); VPC Lattice answers with an AWS error; the services answer JSON
  if [ "${code}" = 000 ]; then
    got=network message=$(grep -m1 '^curl: ' "${WORK}/curl.err")
  elif grep -q 'RBAC: access denied' "${body}"; then
    got=proxy message="RBAC: access denied"
  elif [ "${code}" = 401 ] && grep -qi jwt "${body}"; then
    got=proxy message=$(head -c 160 "${body}")
  elif jq -e .request.requestContext "${body}" > /dev/null 2>&1; then
    got=service message=$(jq -r '.service // "the service"' "${body}")
  elif grep -Eq 'Exception|Signature|not authorized' "${body}"; then
    got=lattice message=$(tr -s '\n' ' ' < "${body}" | head -c 200)
  else
    got=unknown message=$(tr -s '\n' ' ' < "${body}" | head -c 200)
  fi
  local shown=${want}
  [ "${want}" = '40[03]' ] && shown="400 or 403"
  line expect "${shown} from $(layer_name "${layer}")"

  local ok=fail
  # shellcheck disable=SC2254
  case "${code}" in ${want}) [ "${got}" = "${layer}" ] && ok=pass ;; esac
  if [ "${got}" = service ]; then
    result "${ok}" "$(em "${code}") from ${YELLOW}${message}${RESET}"
    local vpc
    vpc=$(jq -r '.request.requestContext.identity.sourceVpcArn // empty | split("/")[-1]' "${body}")
    [ -n "${vpc}" ] && line private "entered $(layer_name lattice) from ${vpc}$([ "${vpc}" = "${INGRESS_VPC_ID:-}" ] && echo ' (the ingress VPC: private)')$(jq -r '.request.headers["x-forwarded-for"] // empty | "   X-Forwarded-For: \(.)"' "${body}")"
    line proxy "x-caller-type: $(em "$(jq -r '.request.headers["x-caller-type"]' "${body}")")   x-caller-id: $(em "$(jq -r '.request.headers["x-caller-id"]' "${body}")")"
    line lattice "authorized $(em "$(jq -r '.request.requestContext.identity.principal // "no principal"' "${body}")")"
    line result "$(jq -r '[(.orders // empty | "\(length) orders owned by \(.[0].owner)"), (.order // empty | "order \(.order_id) owned by \(.owner)"),
      (.payment // empty | "payment \(.status), charged to \(.charged_to)"), (.account // empty | "account of \(.charged_to)"),
      (.error // empty)] | join("; ")' "${body}")"
  else
    result "${ok}" "$(em "${code}") from $(layer_name "${got}"): ${message}"
  fi
  line why "${DIM}${ITALIC}${WHY}${RESET}"
  [ "${VERBOSE}" = 1 ] && show_exchange "${got}" "$@"
}

# Hides the credentials in header lines ("name: value"): the session token, a user token and the SigV4 access key and signature
redact_headers() {
  python3 -c '
import re, sys
for line in sys.stdin:
    name, sep, value = line.rstrip("\r\n").partition(": ")
    key = name.lower()
    if key == "x-amz-security-token" or (key == "x-user-token" and re.fullmatch(r"[\w-]+\.[\w-]+\.[\w-]+", value)):
        value = "<redacted>"
    elif key == "authorization":
        value = re.sub(r"Signature=[0-9a-f]+", "Signature=<redacted>", re.sub(r"Credential=[^/]+", "Credential=<access key ID>", value))
    print(name + sep + value)'
}
# Indents header lines, with the identity headers the proxy sets (x-caller-*) in its color
color_headers() {
  awk -v p="${MAGENTA}" -v z="${RESET}" 'tolower($0) ~ /^x-caller-/ { print "      " p $0 z; next } { print "      " $0 }'
}
# show_exchange <layer that answered> [curl arguments]: the request the client sent, the request the service received, and the
# response
show_exchange() {
  local got=$1 data="" previous=""
  shift
  for arg in "$@"; do
    case "${previous}" in -d | --data | --data-raw | --json) data=${arg} ;; esac
    previous=${arg}
  done
  note "    --- request sent by the client, to the proxy ---"
  sed -n 's/^> //p' "${WORK}/curl.err" | tr -d '\r' | sed '/^$/d' | redact_headers | color_headers
  [ -n "${data}" ] && printf '\n      %s\n' "${data}"
  note "    --- request received by the service, after the proxy and VPC Lattice ---"
  if [ "${got}" = service ]; then
    jq -r '.request | "\(.method) \(.path)", (.headers | to_entries[] | "\(.key): \(.value)")' "${WORK}/body" | color_headers
    jq -r '.request.body | select(. != "") | "\n\(.)"' "${WORK}/body" | sed 's/^./      &/'
    # VPC Lattice consumes the signature headers and passes on what it verified instead, in the Lambda event's requestContext
    printf '\n      %s%s%s\n' "${DIM}" "requestContext, set by VPC Lattice after it checked the signature:" "${RESET}"
    jq -r '.request.requestContext | (.identity // {} | to_entries[] | "identity.\(.key): \(.value)"),
      (del(.identity) | to_entries[] | "\(.key): \(.value)")' "${WORK}/body" | awk -v l="${BLUE}" -v z="${RESET}" '{ print "      " l $0 z }'
    # The header names on each side, to show what changed on the way
    sed -n 's/^> \([^:]*\): .*/\1/p' "${WORK}/curl.err" | tr '[:upper:]' '[:lower:]' | sort -u > "${WORK}/sent"
    jq -r '.request.headers | keys[]' "${WORK}/body" | sort -u > "${WORK}/received"
    printf '\n'
    line added "$(comm -13 "${WORK}/sent" "${WORK}/received" | paste -sd, - | sed 's/,/, /g')"
    line removed "$(comm -23 "${WORK}/sent" "${WORK}/received" | paste -sd, - | sed 's/,/, /g')"
  else
    printf '      (none: %s answered)\n' "$(layer_name "${got}")"
  fi
  note "    --- response ---"
  tr -d '\r' < "${WORK}/headers" | sed '/^$/d' | color_headers
  echo
  if [ "${got}" = service ]; then jq 'del(.request)' "${WORK}/body"; else cat "${WORK}/body"; fi | sed 's/^/      /'
}

# ---------- PREFLIGHT ----------
section "Endpoints: public DNS"
note "  From here, every name resolves to the proxy's public addresses: the services and the broker have no public endpoint."
note "  Inside the ingress VPC, the proxy resolves the same names privately: the services to 169.254.171.x, the broker to 129.224.x.x."
for host in "${ORDERS_URL#https://}" "${PAYMENTS_URL#https://}" "${MQTT_HOST}"; do
  addresses=$(python3 -c 'import socket,sys; print(" ".join(sorted({a[4][0] for a in socket.getaddrinfo(sys.argv[1], None, socket.AF_INET)})))' "${host}" 2> /dev/null)
  if [ -z "${addresses}" ]; then
    printf '  %-40s -> does not resolve\n' "${host}"
  else
    scopes=$(for a in ${addresses}; do address_scope "${a}"; done | sort -u | paste -sd/ -)
    printf '  %-40s -> %s (%s)\n' "${host}" "${addresses}" "${scopes}"
  fi
done
probe=$("${CURL}" -s -o /dev/null -w '%{http_code}' --max-time 10 "${ORDERS_URL}/")
[ "${probe:-000}" != 000 ] || die "the proxy didn't answer on ${ORDERS_URL}. Check that client_cidr_blocks allows your address and that the deployment finished."

section "Identities"
note "  Each workload exchanges its certificate for its own role (IAM Roles Anywhere). Each user signs in and gets the users role (identity pool)."
NEEDED=" $(for t in ${ALL_TESTS}; do selected "${t}" && needs "${t}"; done | tr '\n' ' ') "
for w in billing reporting; do
  case "${NEEDED}" in *" ${w} "*) workload_creds "${w}" ;; esac
done
for u in alice bob; do
  case "${NEEDED}" in *" ${u} "*) user_creds "${u}" ;; esac
done

# ---------- STEPS ----------
if wants workloads; then
  section "Workloads: mTLS with a SPIFFE certificate, and SigV4 with the workload's role"
  note "  The proxy checks the certificate and sets x-caller-id to its SPIFFE ID. VPC Lattice checks the signature and the service's auth policy."

  new_test W1 "billing lists its orders" "billing certificate + SigV4 as billing" "Both checks pass: the certificate at the proxy, the signer and its SPIFFE ID tag at VPC Lattice."
  send_cert billing
  send_signature billing
  check 200 service "${ORDERS_URL}/"

  new_test W2 "billing places an order" "billing certificate + SigV4 as billing, POST" "The order is owned by x-caller-id, which the auth policy tied to the signer."
  send_cert billing
  send_signature billing
  check 201 service "${ORDERS_URL}/" -H 'Content-Type: application/json' -d '{"item": "sensor-kit", "quantity": 2}'

  new_test W3 "billing makes a payment" "billing certificate + SigV4 as billing, POST" "payments charges the role that signed the request, never a header."
  send_cert billing
  send_signature billing
  check 201 service "${PAYMENTS_URL}/" -H 'Content-Type: application/json' -d '{"amount": 120, "currency": "EUR"}'

  new_test W4 "reporting lists its orders" "reporting certificate + SigV4 as reporting" "orders' auth policy allows every workload role."
  send_cert reporting
  send_signature reporting
  check 200 service "${ORDERS_URL}/"

  new_test W5 "reporting calls payments" "reporting certificate + SigV4 as reporting" "The proxy authenticated reporting; payments' auth policy allows only billing's role, so VPC Lattice denies it."
  send_cert reporting
  send_signature reporting
  check 403 lattice "${PAYMENTS_URL}/"
fi

if wants users; then
  section "Users: Cognito access token, and SigV4 with the identity pool credentials"
  note "  The proxy validates the token and sets x-caller-id to its sub. VPC Lattice checks the signature and the sub principal tag."

  new_test U1 "alice lists her orders" "alice's token + SigV4 as alice (users role)" "Every user signs as the same users role; the session's sub tag is what tells them apart."
  send_token "$(token alice)" alice
  send_signature alice
  check 200 service "${ORDERS_URL}/"

  new_test U2 "alice places an order" "alice's token + SigV4 as alice, POST" "The order is owned by alice's sub."
  send_token "$(token alice)" alice
  send_signature alice
  check 201 service "${ORDERS_URL}/" -H 'Content-Type: application/json' -d '{"item": "sensor-kit", "quantity": 1}'

  new_test U3 "alice calls payments" "alice's token + SigV4 as alice" "payments' auth policy doesn't list the users role."
  send_token "$(token alice)" alice
  send_signature alice
  check 403 lattice "${PAYMENTS_URL}/"
fi

if wants attacks; then
  section "Attacks: what each layer stops"
  note "  The proxy stops anything without proof of identity. VPC Lattice stops valid pieces that don't belong together."

  new_test A1 "anonymous request" "nothing" "The proxy needs a verified certificate or token before anything reaches VPC Lattice."
  check 403 proxy "${ORDERS_URL}/"

  new_test A2 "spoofed identity headers" "x-caller-type: workload, x-caller-id: billing's SPIFFE ID" "Identity headers from the client authenticate nobody; the proxy replaces them."
  check 403 proxy "${PAYMENTS_URL}/" -H 'x-caller-type: workload' -H "x-caller-id: $(spiffe_id billing)"

  new_test A3 "certificate without a signature" "billing certificate only" "Without SigV4, VPC Lattice would have no principal to authorize, so the proxy requires one."
  send_cert billing
  check 403 proxy "${ORDERS_URL}/"

  new_test A4 "stolen token without a signature" "alice's token only" "A token alone isn't enough: it must come with credentials for the same user."
  send_token "$(token alice)" alice
  check 403 proxy "${ORDERS_URL}/"

  new_test A5 "certificate and token together" "billing certificate + alice's token + SigV4 as alice" "One request carries one identity, so the proxy never has to choose."
  send_cert billing
  send_token "$(token alice)" alice
  send_signature alice
  check 403 proxy "${ORDERS_URL}/"

  new_test A6 "forged token" "x-user-token: not-a-token + SigV4 as alice" "The proxy validates the token's signature, issuer and expiry against the user pool."
  send_token not-a-token
  send_signature alice
  check 401 proxy "${ORDERS_URL}/"

  new_test A7 "stolen workload credentials, other certificate" "reporting certificate + SigV4 as billing" "x-caller-id is reporting's SPIFFE ID, but the signer's session is tagged with billing's."
  send_cert reporting
  send_signature billing
  check 403 lattice "${ORDERS_URL}/"

  new_test A8 "stolen user credentials, other token" "alice's token + SigV4 as bob" "x-caller-id is alice's sub, but the signer's session is tagged with bob's."
  send_token "$(token alice)" alice
  send_signature bob
  check 403 lattice "${ORDERS_URL}/"

  new_test A9 "signed forged identity header" "alice's token + SigV4 as alice, covering x-caller-id: billing's SPIFFE ID" "The proxy rewrites x-caller-id, so the client's signature over the forged value no longer matches."
  send_token "$(token alice)" alice
  send_signature alice
  check '40[03]' lattice "${ORDERS_URL}/" -H "x-caller-id: $(spiffe_id billing)"
fi

if wants mqtt; then
  section "MQTT: mTLS at the proxy, then TCP through a VPC Lattice resource configuration"
  note "  The proxy allows only the SPIFFE IDs with mqtt_access (billing). Past the proxy it's plain TCP: no SigV4 and no auth policy."
  if ! command -v mosquitto_pub > /dev/null || ! command -v mosquitto_sub > /dev/null; then
    skip "the Mosquitto clients are not installed (macOS: brew install mosquitto)"
  else
    "${CURL}" -sSo "${WORK}/AmazonRootCA1.pem" https://www.amazontrust.com/repository/AmazonRootCA1.pem || die "could not download the Amazon root CA."
    mqtt_target=(-h "${MQTT_HOST}" -p "${MQTT_PORT}" --cafile "${WORK}/AmazonRootCA1.pem")

    # mqtt_check <id> <title> <publisher certificate, or none> <delivered|refused> <why>: a billing subscriber listens while the publisher publishes
    mqtt_check() {
      local id=$1 title=$2 publisher=$3 want=$4 why=$5 topic="sensors/test-${SUFFIX}" message="21.5-${RANDOM}" sub rc got
      local -a client
      selected "${id}" || return 0
      ID=${id}
      test_header "${id}" "${title}"
      if [ "${publisher}" = none ]; then line sends "no client certificate"; else line sends "${publisher} certificate, publishing to ${topic}"; fi
      show_command mosquitto_sub -h "${MQTT_HOST}" -p "${MQTT_PORT}" --cafile AmazonRootCA1.pem --cert billing.crt --key billing.key -t "${topic}" -C 1
      if [ "${publisher}" = none ]; then
        show_command mosquitto_pub -h "${MQTT_HOST}" -p "${MQTT_PORT}" --cafile AmazonRootCA1.pem -t "${topic}" -m "${message}" -q 1
      else
        show_command mosquitto_pub -h "${MQTT_HOST}" -p "${MQTT_PORT}" --cafile AmazonRootCA1.pem --cert "${publisher}.crt" --key "${publisher}.key" -t "${topic}" -m "${message}" -q 1
      fi
      line expect "message ${want}"
      mosquitto_sub "${mqtt_target[@]}" --cert "${CERT_DIR}/billing.crt" --key "${CERT_DIR}/billing.key" -t "${topic}" -C 1 -W 12 \
        > "${WORK}/mqtt.out" 2> "${WORK}/mqtt-sub.err" &
      sub=$!
      sleep 3
      [ "${publisher}" = none ] || client=(--cert "${CERT_DIR}/${publisher}.crt" --key "${CERT_DIR}/${publisher}.key")
      mosquitto_pub "${mqtt_target[@]}" ${client[@]+"${client[@]}"} -t "${topic}" -m "${message}" -q 1 2> "${WORK}/mqtt-pub.err"
      rc=$?
      wait "${sub}" 2> /dev/null
      if grep -qx "${message}" "${WORK}/mqtt.out"; then got=delivered; else got=refused; fi
      if [ "${got}" = "${want}" ] && { [ "${want}" = delivered ] || [ "${rc}" != 0 ]; }; then
        if [ "${got}" = delivered ]; then
          result pass "the billing subscriber received ${message}"
        else
          result pass "publisher refused: $(head -1 "${WORK}/mqtt-pub.err"); the subscriber received nothing"
        fi
      else
        result fail "message ${got} (publisher exit ${rc}: $(head -1 "${WORK}/mqtt-pub.err"); subscriber: $(head -1 "${WORK}/mqtt-sub.err"))"
      fi
      line why "${DIM}${ITALIC}${why}${RESET}"
    }

    mqtt_check M1 "billing publishes a reading" billing delivered "billing's SPIFFE ID has mqtt_access; the broker sees a connection from the resource gateway."
    mqtt_check M2 "reporting publishes a reading" reporting refused "reporting's certificate is valid, but its SPIFFE ID has no mqtt_access: the proxy closes the connection."
    mqtt_check M3 "a device without a certificate" none refused "The MQTT listener requires a client certificate: the TLS handshake fails."
  fi
fi

if wants logs; then
  section "VPC Lattice access logs"
  note "  Only requests the proxy let through reach VPC Lattice: A1 to A6 never appear. Each entry names the principal VPC Lattice authorized."
  note "  FROM is the proxy's private address in the ingress VPC: the proxy reaches VPC Lattice privately, not over the internet."
  if [ -z "${LATTICE_LOG_GROUP:-}" ]; then
    skip "the deployment has no log_groups output (redeploy the pattern to add it)"
  else
    # Only the logs step: show the last 15 minutes
    [ ${#STEPS[@]} -eq 1 ] && START_MS=$((START_MS - 900000))
    fetch_logs() {
      aws logs filter-log-events --region "${REGION}" --log-group-name "${LATTICE_LOG_GROUP}" --start-time "${START_MS}" \
        --query 'events[].message' --output json > "${WORK}/logs.json" 2> /dev/null && jq length "${WORK}/logs.json"
    }
    printf '    waiting for delivery'
    previous=-1
    for _ in $(seq 18); do
      count=$(fetch_logs) || count=0
      [ "${count}" -gt 0 ] && [ "${count}" = "${previous}" ] && break
      previous=${count}
      printf '.'
      sleep 10
    done
    printf ' %s entries\n\n' "${count}"
    names=$( {
      aws vpc-lattice list-services --region "${REGION}" --query 'items[].{id: id, name: name}' --output json
      aws vpc-lattice list-resource-configurations --region "${REGION}" --query 'items[].{id: id, name: name}' --output json
    } | jq -s 'add | map({(.id): .name}) | add // {}')
    jq -r --argjson names "${names}" '
      .[] | fromjson | (.authDeniedReason // "-" | if . == "null" then "-" else . end) as $denied |
      if .serviceArn then
        [(.startTime | split("T")[1] | rtrimstr("Z")), .requestMethod, ($names[.serviceArn | split("/")[1]] // .serviceArn),
          (.responseCode | tostring), "\(.sourceIpPort // "-") (\(.sourceVpcId // "-"))", (.callerPrincipal // "-" | sub(".*:assumed-role/"; "")), $denied]
      else
        [(.eventTimestamp | split("T")[1] | split(".")[0]), "TCP", ($names[.resourceConfigurationArn | split("/")[1]] // .resourceConfigurationArn),
          "-", "\(.sourceIpPort // "-") -> \(.resourceIpPort // "-")", "-", "-"]
      end | @tsv' "${WORK}/logs.json" | sort | (printf 'TIME\tMETHOD\tTARGET\tCODE\tFROM\tPRINCIPAL (role/session)\tAUTH DENIED REASON\n'; cat) | column -t -s $'\t' |
      awk -v b="${BOLD}" -v g="${GREEN}" -v r="${RED}" -v z="${RESET}" \
        'NR == 1 { print "    " b $0 z; next } $4 ~ /^2/ { print "    " g $0 z; next } $4 ~ /^[45]/ { print "    " r $0 z; next } { print "    " $0 }'
    if [ "${VERBOSE}" = 1 ]; then
      note "    --- full entries ---"
      jq -r '.[] | fromjson' "${WORK}/logs.json" | sed 's/^/    /'
    fi
  fi
fi

section "Summary"
if [ "${FAILED}" -eq 0 ]; then
  if [ "${PASSED}" -eq 1 ]; then
    printf '  %s%s✔ The test passed%s\n' "${BOLD}" "${GREEN}" "${RESET}"
  else
    printf '  %s%s✔ All %d tests passed%s\n' "${BOLD}" "${GREEN}" "${PASSED}" "${RESET}"
  fi
else
  printf '  %s%s✘ %d of %d tests failed:%s %s\n' "${BOLD}" "${RED}" "${FAILED}" "$((PASSED + FAILED))" "${RESET}" "${FAILED_IDS[*]}"
fi
[ "${FAILED}" -eq 0 ]
