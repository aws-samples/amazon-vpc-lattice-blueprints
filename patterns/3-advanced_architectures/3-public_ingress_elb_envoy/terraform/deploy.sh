#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Deploys the pattern. The ELB for Envoy proxy is created with the AWS CLI, because its Cloud Control resource fails to update the proxy configuration:
# 1. terraform apply: everything but the proxy.
# 2. Create the proxy with the bootstrap configuration, write its ARN to proxy.auto.tfvars, then terraform apply again: the certificate
#    association and the public wildcard record.
# 3. Load the configuration with the TLS listeners.
# Run it again after a change: it creates nothing twice, and loads the Envoy configuration only if it changed.
# Arguments are passed to terraform apply (for example -var-file=...).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

WORK_DIR=$(mktemp -d)
trap 'rm -rf "${WORK_DIR}"' EXIT

# Prints a field of the proxy_deployment output (JSON for objects)
field() {
  python3 -c "import json,sys;v=json.load(open(sys.argv[1]))$1;print(v if isinstance(v,str) else json.dumps(v))" "${WORK_DIR}/deployment.json"
}

# Runs "$2" every 10 seconds, at most 60 times, until it prints one of the space-separated values in "$1"; fails on any other value
wait_for() {
  local expected="$1" command="$2" value attempt
  for attempt in $(seq 60); do
    value=$(eval "${command}") || value="api-error-retry-in-progress"
    case " ${expected} " in *" ${value} "*) return 0 ;; esac
    case "${value}" in *in-progress* | not-validated*) sleep 10 ;; *)
      echo "Unexpected state: ${value}" >&2
      return 1
      ;;
    esac
  done
  echo "Timed out waiting for: ${expected}" >&2
  return 1
}

# A proxy_arn in proxy.auto.tfvars that no longer exists would fail the plan: drop it
if [ -f proxy.auto.tfvars ]; then
  OLD_ARN=$(sed -n 's/^proxy_arn = "\(.*\)"$/\1/p' proxy.auto.tfvars)
  OLD_STATUS=$(aws elb-proxy get-proxy --region "$(echo "${OLD_ARN}" | cut -d: -f4)" --proxy-identifier "${OLD_ARN}" --query status.code --output text 2> /dev/null || echo missing)
  case "${OLD_STATUS}" in missing | deleted | delete-in-progress) rm -f proxy.auto.tfvars ;; esac
fi

echo "Step 1: Everything but the proxy"
terraform init
terraform apply -auto-approve "$@"

terraform output -json proxy_deployment > "${WORK_DIR}/deployment.json"
REGION=$(field "['region']")
NAME=$(field "['create_proxy']['name']")

elbp() {
  aws elb-proxy "$@" --region "${REGION}" --cli-binary-format base64
}

read -r ARN STATUS <<< "$(elbp list-proxies --query "items[?name=='${NAME}' && status.code!='deleted'].[arn, status.code]" --output json | python3 -c "import json,sys;a=json.load(sys.stdin);print(*(a[0] if a else ['', '']))")"
if [ "${STATUS}" = "delete-in-progress" ]; then
  echo "Waiting for the deletion of ${ARN}"
  elbp wait proxy-deleted --proxy-identifier "${ARN}"
  ARN=""
fi
if [ -z "${ARN}" ]; then
  echo "Step 2: Proxy ${NAME}, with the bootstrap configuration"
  field "['create_proxy']" > "${WORK_DIR}/create-proxy.json"
  ARN=$(elbp create-proxy --cli-input-json "file://${WORK_DIR}/create-proxy.json" --query arn --output text)
else
  echo "Step 2: Proxy ${ARN} already exists"
fi
wait_for "active" "elbp get-proxy --proxy-identifier '${ARN}' --query status.code --output text"
if [ "$(cat proxy.auto.tfvars 2> /dev/null)" != "proxy_arn = \"${ARN}\"" ]; then
  echo "proxy_arn = \"${ARN}\"" > proxy.auto.tfvars
  terraform apply -auto-approve "$@"
fi

echo "Step 3: Configuration with the TLS listeners"
wait_for "active" "elbp list-certificate-associations --proxy-identifier '${ARN}' --query \"items[?certificateArn=='$(field "['certificate_arn']")'].status.code | [0]\" --output text"
CONFIGURATION=$(field "['envoy_configuration']")
LOCAL_HASH=$(python3 -c "import base64,hashlib,sys;print(hashlib.sha256(base64.b64decode(sys.argv[1])).hexdigest())" "${CONFIGURATION}")
LIVE_HASH=$(elbp get-proxy --proxy-identifier "${ARN}" --query configurationMetadata.configFileHash --output text)
if [ "${LOCAL_HASH}" = "${LIVE_HASH}" ]; then
  echo "The proxy already runs this configuration"
else
  python3 -c "import json,sys;print(json.dumps({'proxyIdentifier':sys.argv[1],'configurationFile':{'configurationBytes':sys.argv[2]}}))" "${ARN}" "${CONFIGURATION}" > "${WORK_DIR}/update.json"
  UPDATE_ID=$(elbp update-proxy-configuration --cli-input-json "file://${WORK_DIR}/update.json" --query updateId --output text)
  if ! wait_for "valid/complete" "elbp get-proxy-update --proxy-identifier '${ARN}' --update-identifier '${UPDATE_ID}' --query 'join(\`/\`, [state.validationStatus, state.propagationStatus])' --output text"; then
    elbp get-proxy-update --proxy-identifier "${ARN}" --update-identifier "${UPDATE_ID}" --query state.reasons --output text >&2
    exit 1
  fi
fi

echo "Deployment completed."
