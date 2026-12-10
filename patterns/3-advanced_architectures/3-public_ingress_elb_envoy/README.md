# Amazon VPC Lattice - Public Ingress with ELB for Envoy

This pattern extends a VPC Lattice service network to applications and users outside AWS using public endpoints. An internet-facing **[ELB for Envoy](https://docs.aws.amazon.com/elasticloadbalancing/latest/elbproxy/what-is.html)** proxy is their single entry point, and behind it the service network works as it does inside AWS: it connects the entry point to a number of services and VPC resources across VPCs and accounts. The connectivity at scale VPC Lattice gives you inside AWS becomes available to external clients, while the services and resources stay private.

On top of that connectivity, ELB for Envoy makes the proxy the authentication edge of the service network: Envoy filters verify each caller's certificate or token, and an AWS WAF web ACL inspects the requests they let through. The edge adds verification without replacing the IAM model, so the Zero Trust controls of VPC Lattice still apply to every HTTPS request. Each HTTPS caller signs its own requests end to end with its own IAM credentials:

1. Workloads exchange their certificate for credentials of their own IAM role with [IAM Roles Anywhere](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/introduction.html),
2. Users exchange their Amazon Cognito ID token for credentials tagged with their own user ID with an [Amazon Cognito identity pool](https://docs.aws.amazon.com/cognito/latest/developerguide/cognito-identity.html).

VPC Lattice auth policies authorize the real caller, keeping a protection layer where the proxy never signs (so it can't act as one). Devices consuming TCP applications are authenticated at the proxy and never hold AWS credentials.

## Architecture

![Public Ingress with ELB for Envoy](../../../images/pattern3_architecture3.png)

| Component | Details |
|-----------|---------|
| **ELB for Envoy proxy** | Internet-facing (IPv4) in the ingress VPC's public subnets, running [`application/envoy/`](./application/envoy/) with HTTPS (443) and MQTT over TLS (8883) listeners |
| **AWS WAF web ACL** | AWS managed common and known bad inputs rule sets, and a limit of 1,000 requests per IP address in 5 minutes. See [AWS WAF inside the proxy](#6-aws-waf-inside-the-proxy) |
| **Ingress VPC** (`10.0.0.0/16`) | Public subnets and an internet gateway. Associated with the service network (private DNS for verified domains only) |
| **Service network** | `AWS_IAM`. Its auth policy accepts only this account's principals, calling from the ingress VPC |
| **orders and payments** | VPC Lattice services on `orders.<domain_name>` and `payments.<domain_name>`, each with an HTTPS listener and a Lambda function as target. |
| **Broker VPC** (`10.0.0.0/16`) | Private subnets only, in two Availability Zones, for the broker |
| **MQTT broker** | [Eclipse Mosquitto](https://mosquitto.org/) 2.1 in a container on a Graviton instance, on 1883 behind an internal Network Load Balancer that terminates MQTT over TLS (8883). Shared through a VPC Lattice resource configuration |
| **IAM Roles Anywhere** | A trust anchor for a SPIFFE test CA, a profile, and one role per workload that trusts only its SPIFFE ID |
| **Amazon Cognito** | A user pool (administrator-created users only) with an app client, and an identity pool that gives each user the users role, in a session tagged with the user's `sub` |

## Use case

The pattern deploys three targets behind the service network: two VPC Lattice services, `orders` and `payments`, and a Mosquitto MQTT broker shared as a VPC resource. They expect three kinds of consumers, each with its own way to authenticate. The pattern creates what the consumers authenticate with:

- **Workloads** (`billing` and `reporting`) authenticate with an X.509 client certificate that carries a [SPIFFE](https://spiffe.io/docs/latest/spiffe-about/spiffe-concepts/) ID, issued by a test certificate authority.
- **Users** authenticate with an Amazon Cognito access token (a JWT) from a user pool, and sign requests with identity pool credentials for the same user.
- **Devices** connect with MQTT over TLS and the same SPIFFE certificates. In the tests, `billing` plays the device.

Each target shows a different authorization model:

| Caller | orders (workloads and users) | payments (allowed workloads only) | MQTT broker (allowed devices only) |
|--------|------------------------------|-----------------------------------|------------------------------------|
| **billing** (workload) | Allowed, signed with its own role | Allowed, signed with its own role | Allowed |
| **reporting** (workload) | Allowed, signed with its own role | `403` from VPC Lattice | Connection closed by the proxy |
| **User** (Cognito) | Allowed, signed with its own identity pool credentials | `403` from VPC Lattice | TLS handshake fails (no certificate) |
| **Anyone else** | `401` or `403` from the proxy | `401` or `403` from the proxy | TLS handshake fails |

HTTPS requests reach the services by their custom domain names (`orders.<domain_name>`, `payments.<domain_name>`), signed with SigV4. MQTT connections reach the broker at `mqtt.<domain_name>`, re-encrypted by the proxy, with no SigV4 (see [TCP: identity stops at the proxy](#tcp-identity-stops-at-the-proxy)). The proxy needs no per-service configuration: it resolves each name in the ingress VPC (see [Route and `dynamic_forward_proxy`: find the service](#5-route-and-dynamic_forward_proxy-find-the-service)).

## Implementation

| IaC Tool | Location |
|----------|----------|
| **Terraform** | [`./terraform/`](./terraform/) |
| **CloudFormation** | [`./cloudformation/`](./cloudformation/) |

> **Note**: Both implementations create the proxy with a bootstrap configuration and load the Envoy configuration after the certificate association, because a TLS listener can only name the certificate once it is associated, and the association needs the proxy first.

## Cleanup

Tear the pattern down when you are finished. While deployed it runs the ELB for Envoy proxy, two VPC Lattice services and a resource gateway (hourly and per GB), an EC2 instance, four interface VPC endpoints in each Availability Zone, an AWS WAF web ACL (per ACL, rule and request) and CloudWatch Logs ingestion.

| IaC Tool | From | Command |
|----------|------|---------|
| **Terraform** | [`./terraform/`](./terraform/) | `./destroy.sh` |
| **CloudFormation** | [`./cloudformation/`](./cloudformation/) | `make undeploy` |

## Authentication and authorization

VPC Lattice auth policies authorize IAM principals; they can't read an X.509 certificate or a JWT. So each caller exchanges the credential it shows the proxy for its own AWS credentials, and signs its own requests with SigV4. The proxy checks the certificate or token, sets the caller identity in `x-caller-id` and forwards the request with the signature unchanged. VPC Lattice then checks the signature again, and that `x-caller-id` matches a principal tag of the signer's session, so the credential the proxy checked and the one that signed must belong to the same caller. The proxy holds no caller credentials and no auth policy lists its role.

> **Note**: The test CA and the workload keys are generated at deployment: Terraform stores them in its state, and the CloudFormation Makefile in `cloudformation/.build/`. In production, the trust bundle and the SVIDs come from your SPIFFE issuer, such as [SPIRE](https://spiffe.io/docs/latest/spire-about/), with short-lived certificates.

### HTTPS: workloads and users

```mermaid
sequenceDiagram
  participant C as Client
  participant X as IAM Roles Anywhere or Cognito identity pool
  participant E as ELB for Envoy
  participant L as VPC Lattice
  participant S as Service
  alt Workload
    C->>X: CreateSession with the SPIFFE certificate
    X->>C: Credentials of the workload's role, tagged with its SPIFFE ID
    C->>E: HTTPS with the certificate, signed
    E->>E: Check the certificate, set x-caller-id
  else User
    C->>X: GetCredentialsForIdentity with the ID token
    X->>C: Credentials of the users role, tagged with the user's sub
    C->>E: HTTPS with the access token, signed
    E->>E: Validate the token, set x-caller-id
  end
  E->>L: Forwarded, the signature unchanged
  L->>L: Auth policy: the signer, and x-caller-id against its principal tag
  L->>S: Request with the identity headers
```

| | Workloads (`billing`, `reporting`) | Users (Amazon Cognito) |
|---|---|---|
| **Shows the proxy** | An X.509 SVID: a client certificate whose URI SAN is its SPIFFE ID, for example `spiffe://example.org/ns/prod/sa/billing` | A Cognito access token in `x-user-token` |
| **Proxy checks** | The certificate chains to the trust domain's CA, so the proxy needs no list of workloads, and the request is signed | The access token is valid (signature, issuer and expiry) and was issued to the pattern's app client, and the request is signed with no client certificate |
| **`x-caller-id`** | The SPIFFE ID (`x-caller-type: workload`) | The token's `sub`, the user's ID in the pool (`x-caller-type: user`) |
| **AWS credentials from** | IAM Roles Anywhere: the [credential helper](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/credential-helper.html) calls `CreateSession`, signed with the certificate's key | The identity pool: `GetId`, then `GetCredentialsForIdentity`, with the ID token from the same sign-in |
| **Principal VPC Lattice sees** | The workload's own role (`workload-<name>-<identifier>`), tagged `x509SAN/URI` | The users role (`users-<identifier>`), one session per user, tagged `sub` ([attributes for access control](https://docs.aws.amazon.com/cognito/latest/developerguide/attributes-for-access-control.html)) |
| **Authorized in VPC Lattice** | The workload's role, when `x-caller-id` = `${aws:PrincipalTag/x509SAN/URI}`. Session name: the certificate serial number | The users role, when `x-caller-id` = `${aws:PrincipalTag/sub}`. Session name: `CognitoIdentityCredentials` for every user, so only `x-caller-id` names the user |
| **Adding a caller** | An IAM role that trusts its SPIFFE ID and allows `vpc-lattice-svcs:Invoke`, and an auth policy entry. Nothing on the proxy | A user in the pool. Nothing else |
| **Per-caller access** | One role per workload, so each service's policy lists who may call it | One role for every user: use the `sub` tag in the policy or the service's own checks, or map Cognito groups to roles with [role-based access control](https://docs.aws.amazon.com/cognito/latest/developerguide/role-based-access-control.html) |

Both paths follow the same rules at the proxy:

- **The client certificate is optional** on the HTTPS listener, because users connect without one. If a client sends one, it must chain to the trust bundle or the handshake fails. A request can't present both identities.
- **Identity comes only from a verified certificate or token.** The proxy's [Lua filter](https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/lua_filter) (a short script Envoy runs on each request) removes the `x-caller-id` and `x-caller-type` headers the client sent before setting its own. These headers aren't in the signature, so adding them doesn't break it; a client must not sign `x-caller-*`, `x-forwarded-*`, `x-envoy-*` or `x-request-id`, which the proxy sets or changes.
- **`x-user-token` reaches the service**, because the user signed it (`forward: true`). Neither the access token nor the signature can get new credentials: the identity pool only accepts the ID token, which the proxy never sees.
- **AWS WAF sees only what Envoy authenticated** (see [AWS WAF inside the proxy](#6-aws-waf-inside-the-proxy)).

Zero Trust treats the network as already compromised, so every hop should verify the request on its own. On this path:

- **Client to proxy:** the caller's credential, on every request, by Envoy behind the security group, then AWS WAF.
- **Proxy to VPC Lattice:** the caller's own signature and the `x-caller-id` binding, by the service network and service auth policies. A compromised proxy can't act as a workload or a user. It can still read and change what it forwards: VPC Lattice [doesn't support payload signing](https://docs.aws.amazon.com/vpc-lattice/latest/ug/sigv4-authenticated-requests.html), so the body isn't covered by the signature, and it could drop requests or replay one within the signature's validity.
- **VPC Lattice to service:**. The service receives the identity headers, and can check `x-caller-id` itself.

#### Mapping a SPIFFE ID to an IAM role

IAM Roles Anywhere has no table that maps certificates to roles. The workload names the role in its credential helper call (`--role-arn`), with the trust anchor and a profile that lists the roles it can issue sessions for. IAM Roles Anywhere checks that the certificate chains to the trust anchor and turns its fields into principal tags: the [first URI SAN](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/trust-model.html) becomes `x509SAN/URI`. AWS STS then evaluates the role's trust policy against those tags. In our pattern, each workload role accepts only its own SPIFFE ID, from this trust anchor only:

```json
{
  "Effect": "Allow",
  "Principal": { "Service": "rolesanywhere.amazonaws.com" },
  "Action": ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"],
  "Condition": {
    "ArnEquals": { "aws:SourceArn": "<trust anchor ARN>" },
    "StringEquals": { "aws:PrincipalTag/x509SAN/URI": "spiffe://example.org/ns/prod/sa/billing" }
  }
}
```

- **Another workload's role:** if reporting's certificate asks for billing's role, the condition fails and IAM Roles Anywhere issues no credentials.
- **One role for a group of workloads:** use `StringLike` with a wildcard (`spiffe://example.org/ns/prod/*`). Each session still carries its own SPIFFE ID as a tag, which the auth policies compare with `x-caller-id`.
- **Always keep `aws:SourceArn`:** without it, a certificate from another trust anchor in the account with the same SPIFFE ID could assume the role.
- **Which fields become tags** is set by the profile's [attribute mapping](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/attribute-mapping.html). The pattern keeps the default, which includes the URI SAN.

#### Mapping a Cognito user to an IAM role

The identity pool maps every signed-in user to the users role: the user can't ask for another one. It turns the `sub` claim of the ID token into the principal tag `sub` ([attributes for access control](https://docs.aws.amazon.com/cognito/latest/developerguide/attributes-for-access-control.html)), and that tag, not the role, tells users apart. In our pattern, the users role accepts only authenticated identities of this identity pool:

```json
{
  "Effect": "Allow",
  "Principal": { "Federated": "cognito-identity.amazonaws.com" },
  "Action": ["sts:AssumeRoleWithWebIdentity", "sts:TagSession"],
  "Condition": {
    "StringEquals": { "cognito-identity.amazonaws.com:aud": "<identity pool ID>" },
    "ForAnyValue:StringLike": { "cognito-identity.amazonaws.com:amr": "authenticated" }
  }
}
```

- **Always keep `aud`:** without it, an identity in any identity pool could get credentials for the role.
- **Different access per group of users:** map Cognito groups to roles with [role-based access control](https://docs.aws.amazon.com/cognito/latest/developerguide/role-based-access-control.html). Each session still carries the user's `sub` tag.

### TCP: identity stops at the proxy

Any TCP application can sit behind the proxy as a VPC resource: a database, a message broker, an MQTT broker as in this pattern, or your own protocol. Envoy forwards the connection with `tcp_proxy`, so the only identity it can check is the one in the TLS handshake. A JWT can't travel in a raw TCP stream, so a TCP listener serves workloads and devices with certificates, not users. The proxy requires the client certificate and checks it twice: in the handshake (it must chain to the trust domain's CA) and in the network `rbac` filter (an exact list of allowed SPIFFE IDs). AWS WAF doesn't inspect TCP listeners.

```mermaid
sequenceDiagram
  participant D as Workload or device
  participant E as ELB for Envoy
  participant L as VPC Lattice
  participant N as NLB (internal)
  participant B as MQTT broker
  D->>E: TLS 8883 with the SPIFFE certificate
  E->>E: Check the certificate, then the allowed SPIFFE IDs
  E->>L: New TLS connection to the broker's domain name
  L->>L: Associations and security groups only, no auth policy
  L->>N: Through the resource gateway, TLS 8883
  N->>B: MQTT 1883
  Note over L,B: No IAM principal: the broker sees the resource gateway, not the device
```

Past the proxy, nothing checks the identity. A VPC resource has no auth policy and no SigV4: VPC Lattice decides access with the network alone, through the service network's associations and the security groups of the resource gateway and of the endpoint ([VPC resources](https://docs.aws.amazon.com/vpc-lattice/latest/ug/vpc-resources.html)), and logs the connection under its resource configuration with no IAM principal. The application sees a connection from the resource gateway, with nothing that names the client. That leaves two gaps:

- **A compromised or misconfigured proxy reaches the application with no further check**, unlike the HTTPS path, where VPC Lattice still verifies the caller's own signature.
- **The application can't tell clients apart**, so every allowed client gets the same access.

To close them, **keep mutual TLS at the proxy and have the application authenticate each client on its own**, with its own authorization: a database user per workload with its own grants (or [IAM database authentication](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.IAMDBAuth.html) for Amazon RDS), or broker credentials from AWS Secrets Manager with per-topic or per-queue rules. Passing TLS through to the application instead would let it read the SPIFFE ID from the certificate without a second secret, but the proxy could no longer check the certificate at the edge, which moves the check rather than adding one.

In this pattern, the MQTT listener (8883) accepts any SPIFFE ID of the trust domain in the handshake, and `rbac` allows only the workloads with `mqtt_access`. The broker accepts anonymous clients, behind its security group (only its load balancer) and the load balancer's (only the resource gateway), and VPC Lattice logs the connection under `resource-config-mqtt-<identifier>`. Any allowed device can publish and subscribe on any topic.

### Securing the proxy

The proxy is the most sensitive component in this design: it can't sign as a caller, but it decides who reaches VPC Lattice and the broker, and it sees every request.

- **Keep its role narrow.** In this pattern it can only publish its logs: no auth policy lists it, and it can't assume any other role.
- **Layer the controls**, so that one mistake isn't a breach: security group, TLS, `rbac`, AWS WAF, and then the service network and service auth policies, each of which denies by default.
- **Keep the evidence.** Envoy logs every request, AWS WAF every request Envoy authenticated, and VPC Lattice every request it received, so you can trace a call from the client to the principal that reached the service.
- **Treat the Envoy configuration as code with a security review**: a wrong route or `rbac` policy changes who can reach what.

## Testing

[`test.sh`](./test.sh) tests the deployed pattern from end to end and explains each result: what the client sent, which layer answered (the proxy, VPC Lattice or the service), the identity the proxy passed on and the principal VPC Lattice authorized. It sets up the identities itself: IAM Roles Anywhere credentials for each workload, and two Amazon Cognito test users (`alice-<random>` and `bob-<random>`) that it deletes on exit. You name the IaC you deployed with, and the script reads that deployment's outputs; it writes the workload certificates to a temporary directory it deletes on exit.

Read the script to see how each step works if you want to build this into your own clients, or run the steps one at a time with `-v` to see each request and response in full (see [Run the tests](#run-the-tests)).

### Prerequisites

Run the tests from a host on the internet that `client_cidr_blocks` (`CLIENT_CIDR_BLOCKS` in CloudFormation) allows, with these tools:

| Tool | Used for | Install |
|------|----------|---------|
| Terraform | Reading the deployment outputs (Terraform deployments only) | [Install Terraform](https://developer.hashicorp.com/terraform/install) |
| AWS CLI | Reading the stack outputs (CloudFormation deployments), creating and deleting the test users, getting user credentials, reading the access logs | [Install the AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) |
| `curl` 7.87 or later, built with OpenSSL | HTTPS requests with a PEM client certificate, and `--aws-sigv4` with an unsigned payload | [Download curl](https://curl.se/download.html) |
| IAM Roles Anywhere credential helper (`aws_signing_helper`) | Exchanging each workload's certificate for credentials of its role | [Get the credential helper](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/credential-helper.html), then put it in your `PATH` |
| `jq` | Parsing outputs and responses | [Download jq](https://jqlang.org/download/) |
| OpenSSL | Reading the certificates | [OpenSSL binaries](https://github.com/openssl/openssl/wiki/Binaries) |
| Python 3 | Decoding tokens, generating test passwords | [Download Python](https://www.python.org/downloads/) |
| Mosquitto clients 2.0 or later (`mosquitto_pub`, `mosquitto_sub`) | The MQTT step only; without them, the script skips it | [Download Mosquitto](https://mosquitto.org/download/) |

The scripts need `bash`: on Windows, run them in [Windows Subsystem for Linux](https://learn.microsoft.com/en-us/windows/wsl/install). On macOS, the system `curl` uses Secure Transport, which can't load a PEM private key: install one built with OpenSSL (for example from Homebrew), which the script finds, or set `CURL` to its path.

The AWS CLI needs credentials for the deployment account, with permission to manage users in the pattern's user pool (`cognito-idp:AdminCreateUser`, `AdminSetUserPassword`, `AdminDeleteUser`), read the VPC Lattice access log group (`logs:FilterLogEvents`) and list VPC Lattice services and resource configurations. The script checks every tool and the account before it sends a request.

### Run the tests

From the pattern directory, run:

```bash
./test.sh <iac> [-v] [step ...] [test ...]
```

| Argument | What it means |
|----------|---------------|
| `<iac>` (required) | The IaC you deployed with, `terraform` or `cloudformation`. The script reads that deployment's outputs |
| `step` | A group of tests: `workloads` (`W1` to `W5`), `users` (`U1` to `U3`), `attacks` (`A1` to `A9`), `mqtt` (`M1` to `M3`) or `logs` (the VPC Lattice access logs of the run). With no step or test, every step runs |
| `test` | A single test ID, such as `W1`. It runs alone, and the script sets up only the identities it needs |
| `-v` | Prints each request and response in full |

The arguments can come in any order and in any combination. For CloudFormation, set `REGION` and `STACK_PREFIX` if you changed them for `make deploy`, or `STACK_PREFIX=vpclattice-<IDENTIFIER>` if you only changed `IDENTIFIER`. The examples use `terraform`:

```bash
./test.sh terraform
./test.sh terraform workloads users
./test.sh terraform -v attacks
./test.sh terraform -v W1 A9
```

It starts by resolving each endpoint in public DNS: every name resolves to the proxy's public addresses, because the services and the broker have no public endpoint. Then, for each test (for example `W1`), it prints:

- `run`: the command it sends, with placeholders instead of the credentials and tokens, so you can see exactly what the client presents.
- `public`: the address the client connected to, which is the proxy's public address.
- `private`: for a request that reached a service, the VPC it entered VPC Lattice from (the ingress VPC, reported by VPC Lattice to the service) and `X-Forwarded-For`. The proxy reaches VPC Lattice from its private address, not over the internet.
- The result (`PASS` or `FAIL`), the layer that answered, the identity the proxy passed on, the principal VPC Lattice authorized, and why.

`-v` adds, for each HTTPS test, the request the client sent (headers and body), the request the service received after the proxy and VPC Lattice, with the headers added and removed on the way, and the response (headers and body). The services echo the request they receive for this, including the `requestContext` VPC Lattice adds: the signature headers (`authorization`, `x-amz-date`, `x-amz-security-token`) stop at VPC Lattice, which passes on what it verified instead (the principal, its session name and organization, and the source VPC). Credentials are hidden on both sides: the session token, the user's access token and the SigV4 access key ID and signature. For the logs step, `-v` adds the full access log entries. The script ends with a summary, and exits non-zero if a test failed.

#### Step 1: Workloads calling orders and payments

```bash
./test.sh terraform workloads
./test.sh terraform -v W5
```

The second command runs one test of the step, with verbose output; each step below works the same way, with the IDs in its table.

| ID | Request | Expected |
|----|---------|----------|
| W1 | billing lists its orders | `200` from orders |
| W2 | billing places an order | `201` from orders |
| W3 | billing makes a payment | `201` from payments |
| W4 | reporting lists its orders | `200` from orders |
| W5 | reporting calls payments | `403` from VPC Lattice |

**Expected Result**: billing reaches both services, and each answer shows `x-caller-id: spiffe://example.org/ns/prod/sa/billing` and `x-caller-type: workload`. The principal VPC Lattice authorized is billing's own role, `assumed-role/workload-billing-<identifier>/<certificate serial number>`. The orders are owned by the SPIFFE ID, and the payment is `AUTHORIZED` (above 500 it's `REVIEW_REQUIRED`) and charged to `workload-billing-<identifier>`. reporting reaches orders with its own role and gets `403` from VPC Lattice on payments, because the payments auth policy lists only billing's role.

#### Step 2: Users calling orders

```bash
./test.sh terraform users
./test.sh terraform -v U3
```

| ID | Request | Expected |
|----|---------|----------|
| U1 | alice lists her orders | `200` from orders |
| U2 | alice places an order | `201` from orders |
| U3 | alice calls payments | `403` from VPC Lattice |

**Expected Result**: orders answers with `x-caller-type: user` and alice's `sub` as `x-caller-id`, which also owns the orders. The principal VPC Lattice authorized is the users role, `assumed-role/users-<identifier>/CognitoIdentityCredentials`. payments returns `403` from VPC Lattice, because its auth policy doesn't list the users role.

#### Step 3: Requests the proxy or VPC Lattice rejects

```bash
./test.sh terraform attacks
./test.sh terraform -v A7
```

| ID | Request | Expected |
|----|---------|----------|
| A1 | Anonymous request | `403` from the proxy |
| A2 | Spoofed `x-caller-type` and `x-caller-id` headers, no credentials | `403` from the proxy |
| A3 | billing's certificate, no signature | `403` from the proxy |
| A4 | alice's token, no signature | `403` from the proxy |
| A5 | billing's certificate and alice's token, signed as alice | `403` from the proxy |
| A6 | A forged token, signed as alice | `401` from the proxy |
| A7 | reporting's certificate, signed with billing's credentials | `403` from VPC Lattice |
| A8 | alice's token, signed with bob's credentials | `403` from VPC Lattice |
| A9 | alice's token, signed as alice over a forged `x-caller-id` | `400` or `403` from VPC Lattice |

**Expected Result**: the proxy rejects A1 to A6 with `RBAC: access denied` (`403`), or `401` for the forged token: spoofed identity headers don't count as authentication, a certificate or a token without a signature isn't enough, and a request can't carry both a certificate and a token. A7 and A8 mix credentials, as an attacker with stolen credentials would, and VPC Lattice denies them because `x-caller-id` doesn't match the principal tag of the signer's session. In A9, the proxy replaces the `x-caller-id` the client signed, so the signature no longer matches.

#### Step 4: A device publishing to the MQTT broker

```bash
./test.sh terraform mqtt
./test.sh terraform -v M1
```

| ID | Request | Expected |
|----|---------|----------|
| M1 | billing subscribes and publishes a reading | Delivered |
| M2 | reporting publishes a reading | Connection closed by the proxy |
| M3 | A device without a certificate | TLS handshake fails |

**Expected Result**: billing's reading reaches its own subscriber through the broker. reporting's certificate is valid, but it has no `mqtt_access`, so the proxy closes the connection; without a certificate, the TLS handshake fails.

#### Step 5: VPC Lattice access logs

```bash
./test.sh terraform logs
```

After the other steps, the script waits for the access log entries of the run (up to three minutes) and prints one line per entry: time, method, target, response code, the principal VPC Lattice authorized (role and session name) and the reason for a denial. Run alone, it shows the last 15 minutes.

**Expected Result**: every request that reached VPC Lattice appears, with the workload's role or the users role as the principal; A1 to A6 never appear, because the proxy stopped them. The MQTT connections appear under the resource configuration `resource-config-mqtt-<identifier>`, with no principal.

## The Envoy configuration

The proxy runs [`application/envoy/envoy.yaml.tpl`](./application/envoy/envoy.yaml.tpl) and the Lua filter in [`caller_identity.lua`](./application/envoy/caller_identity.lua). Both IaC tools fill in the same template: it has only plain `${...}` placeholders, which Terraform fills in with `templatefile()` and the CloudFormation Makefile with `envsubst`. The snippets below are trimmed from it. The certificates and the Lua script go in as JSON strings, and the allowed MQTT devices as a JSON list of `rbac` principals (`${mqtt_principals}`), because JSON is valid YAML and needs no indentation. For readability, the snippets show that list written out.

> **Note**: This configuration is one way to implement the pattern, not the only one. Adapt the listeners, filters and routes to your own identity providers and applications with the [Envoy documentation](https://www.envoyproxy.io/docs/envoy/latest/). Whatever you change, keep the rules in [Authentication and authorization](#authentication-and-authorization): identity comes only from a verified certificate or token, the client's `x-caller-id` and `x-caller-type` headers are removed, and the caller's signature is forwarded unchanged.

### An HTTPS request, step by step

```mermaid
flowchart LR
  C([Client]) --> T[TLS handshake]
  T --> J[jwt_authn]
  J --> R[rbac]
  R --> U[lua]
  U --> D[dynamic_forward_proxy]
  D --> W[AWS WAF]
  W --> RT[router]
  RT --> L([VPC Lattice service])
  T -. untrusted certificate .-> X1[Handshake fails]
  J -. invalid token .-> X2[401]
  R -. no single identity or unsigned .-> X3[403]
  W -. blocked by the web ACL .-> X4[403]
```

#### 1. TLS handshake

The HTTPS listener terminates TLS with the ACM certificate, and asks for a client certificate without requiring one:

```yaml
- name: https
  address: { socket_address: { address: 0.0.0.0, port_value: 443 } }
  filter_chains:
  - transport_socket:
      name: envoy.transport_sockets.tls
      typed_config:
        "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext
        require_client_certificate: false
        common_tls_context:
          alpn_protocols: ["h2", "http/1.1"]
          tls_certificate_sds_secret_configs:
          - name: "${certificate_arn}"
          validation_context:
            trusted_ca:
              inline_string: ${spiffe_bundle}
```

- `tls_certificate_sds_secret_configs` names the associated ACM certificate by its ARN; ELB for Envoy supplies the certificate and key at runtime, so the configuration holds no private key ([Terminate TLS with an ACM certificate](https://docs.aws.amazon.com/elasticloadbalancing/latest/elbproxy/tls-acm-certificate.html)).
- `require_client_certificate: false` lets users connect without a certificate, and `trusted_ca` is the SPIFFE trust bundle that a certificate, when sent, must chain to.
- There is no `match_typed_subject_alt_names`: with it, ELB for Envoy rejects a handshake without a client certificate, which would lock users out. The `rbac` filter checks the SPIFFE ID instead.

#### 2. `jwt_authn`: validate the user's token

`jwt_authn` reads the token from `x-user-token` only, because `Authorization` holds the signature. What happens next depends on the caller:

- **A user** sends a token. If it's valid, `jwt_authn` writes its claims to the request metadata for the next filters; if not, the request gets `401`.
- **A workload** sends no token. `allow_missing` lets the request through with no claims in the metadata, and `rbac` then checks the certificate instead.
- **A workload that also sends a token** passes `jwt_authn` if the token is valid, but `rbac` rejects it: neither policy accepts a request with both a client certificate and a user token.

```yaml
- name: envoy.filters.http.jwt_authn
  typed_config:
    "@type": type.googleapis.com/envoy.extensions.filters.http.jwt_authn.v3.JwtAuthentication
    providers:
      cognito:
        issuer: "${cognito_issuer}"
        remote_jwks:
          http_uri: { uri: "${cognito_issuer}/.well-known/jwks.json", cluster: cognito_jwks, timeout: 5s }
          cache_duration: 600s
        from_headers: [{ name: x-user-token }]
        forward: true
        payload_in_metadata: cognito
    rules:
    - match: { prefix: "/" }
      requires:
        requires_any:
          requirements:
          - provider_name: cognito
          - allow_missing: {}
```

#### 3. `rbac`: require exactly one identity

`rbac` is where the request must be authenticated. Both policies require a signed request. The workloads policy matches the certificate's URI SAN on a request without a user token; the users policy matches the token claims that `jwt_authn` wrote, on a connection without a client certificate. A request can't present both identities:

```yaml
- name: envoy.filters.http.rbac
  typed_config:
    "@type": type.googleapis.com/envoy.extensions.filters.http.rbac.v3.RBAC
    rules:
      action: ALLOW
      policies:
        workloads:
          permissions:
          - and_rules:
              rules:
              - header: { name: authorization, string_match: { prefix: "AWS4-HMAC-SHA256 " } }
              - not_rule: { header: { name: x-user-token, present_match: true } }
          principals:
          - authenticated: { principal_name: { prefix: "spiffe://${trust_domain}/" } }
        users:
          permissions:
          - header: { name: authorization, string_match: { prefix: "AWS4-HMAC-SHA256 " } }
          principals:
          - and_ids:
              ids:
              # authenticated: {} alone matches any TLS connection; a non-empty SAN or subject means a client certificate
              - not_id: { authenticated: { principal_name: { safe_regex: { regex: ".+" } } } }
              - sourced_metadata:
                  metadata_matcher:
                    filter: envoy.filters.http.jwt_authn
                    path: [{ key: cognito }, { key: client_id }]
                    value: { string_match: { exact: "${cognito_client_id}" } }
              - sourced_metadata:
                  metadata_matcher:
                    filter: envoy.filters.http.jwt_authn
                    path: [{ key: cognito }, { key: token_use }]
                    value: { string_match: { exact: access } }
```

#### 4. `lua`: set the caller identity

The [Lua filter](https://www.envoyproxy.io/docs/envoy/latest/configuration/http/http_filters/lua_filter) ([`caller_identity.lua`](./application/envoy/caller_identity.lua)) removes the identity headers the client sent before it sets them, so a client can't claim another identity (if the client signed those headers, the rewrite breaks the signature and VPC Lattice rejects the request). After `rbac`, a request with token claims is a user's and any other is a workload's, so the identity is the token's `sub` or the certificate's single URI SAN:

```lua
function envoy_on_request(handle)
  local headers = handle:headers()
  headers:remove("x-caller-id")
  headers:remove("x-caller-type")

  local jwt = handle:streamInfo():dynamicMetadata():get("envoy.filters.http.jwt_authn")
  if jwt ~= nil and jwt["cognito"] ~= nil and jwt["cognito"]["sub"] ~= nil then
    -- user: the sub claim
  else
    -- workload: the SPIFFE ID from the certificate's single URI SAN
  end
  -- add x-caller-id and x-caller-type
end
```

#### 5. Route and `dynamic_forward_proxy`: find the service

One virtual host serves every name under `domain_name`, with one route, so the proxy needs no per-service configuration. Every request is already signed by its caller, so there is no signing filter:

```yaml
- name: services
  domains: ["*.${domain_name}"]
  routes:
  - match: { prefix: "/" }
    route: { cluster: lattice_services, timeout: 30s }
```

The `dynamic_forward_proxy` filter resolves the `Host` header in the ingress VPC, where each service name resolves to a `169.254.171.x` VPC Lattice address.

#### 6. AWS WAF inside the proxy

AWS WAF isn't a separate hop in front of the proxy: ELB for Envoy runs the inspection inside the proxy's Envoy data plane ([How AWS WAF inspection works](https://docs.aws.amazon.com/elasticloadbalancing/latest/elbproxy/waf.html)). With a web ACL associated, ELB for Envoy adds an AWS WAF filter just before the `router` of every HTTP connection manager, a cluster for the AWS WAF data plane, and a TLS inspector with JA3 and JA4 fingerprinting at the front of every listener. The filter sends the request headers and the first 64 KB of the body to AWS WAF, and enforces its allow or block decision.

That position decides what the web ACL sees and what it's for:

- **It inspects authenticated requests only.** A request `jwt_authn` or `rbac` rejects never reaches AWS WAF, so it doesn't appear in the AWS WAF logs or count toward the rate limit. Unauthenticated floods are absorbed by Envoy's own checks and the security group (`client_cidr_blocks`), not by the web ACL.
- **It sees the request as the proxy forwards it**, after the `lua` filter: the `x-caller-*` headers are the proxy's, so a web ACL rule can match on the authenticated identity, and the `Authorization` header carries the caller's SigV4 signature.
- **It's the content check.** Envoy decides who the caller is and VPC Lattice what the caller may do; AWS WAF looks for malicious payloads (the managed rule sets) and abuse by an authenticated client (the rate limit).

The web ACL is your own resource, and the proxy only references it. The pattern associates it at creation with the `waf.web_acl_arn` attribute; you can change or remove it later with the AWS WAF `associate-web-acl` and `disassociate-web-acl` commands. Deleting the proxy leaves the web ACL in place, and AWS WAF refuses to delete a web ACL while a proxy uses it. The pattern keeps `waf.fail_open.enabled` at its default, `false`: if AWS WAF is unavailable, the proxy blocks requests rather than forwarding them uninspected.

#### 7. `router`: forward to VPC Lattice

The router sends the request to the `lattice_services` cluster, which connects to the address the `Host` header resolved to:

```yaml
- name: lattice_services
  lb_policy: CLUSTER_PROVIDED
  cluster_type:
    name: envoy.clusters.dynamic_forward_proxy
    typed_config:
      "@type": type.googleapis.com/envoy.extensions.clusters.dynamic_forward_proxy.v3.ClusterConfig
      dns_cache_config: { name: lattice_services, dns_lookup_family: V4_ONLY, max_hosts: 256 }
  typed_extension_protocol_options:
    envoy.extensions.upstreams.http.v3.HttpProtocolOptions:
      "@type": type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions
      upstream_http_protocol_options: { auto_sni: true, auto_san_validation: true }
      explicit_http_config: { http_protocol_options: {} }
  transport_socket:
    name: envoy.transport_sockets.tls
    typed_config:
      "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext
      common_tls_context:
        validation_context:
          trusted_ca: { inline_string: ${amazon_root_cas} }
```

`auto_sni` and `auto_san_validation` send the host name as SNI and require the service certificate to be valid for it, and `trusted_ca` holds the Amazon root CAs that issue it. VPC Lattice then checks the caller's signature and the auth policies (see [Authentication and authorization](#authentication-and-authorization)).

### A TCP connection, step by step

Envoy never parses the application protocol on a TCP listener, so these steps are the same for any TCP application behind a VPC resource: only the port, the allowed SPIFFE IDs and the upstream cluster change. The pattern's TCP listener carries MQTT, so the example is a device connecting to the broker.

```mermaid
flowchart LR
  C([Device]) --> T[Mutual TLS handshake]
  T --> R[Network rbac]
  R --> P[tcp_proxy]
  P --> B([MQTT broker])
  T -. no certificate or outside the trust domain .-> X1[Handshake fails]
  R -. SPIFFE ID not allowed .-> X2[Connection closed]
```

#### 1. Mutual TLS handshake, then network `rbac`

```yaml
- name: mqtt
  address: { socket_address: { address: 0.0.0.0, port_value: 8883 } }
  filter_chains:
  - transport_socket:
      name: envoy.transport_sockets.tls
      typed_config:
        "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext
        require_client_certificate: true
        common_tls_context:
          tls_certificate_sds_secret_configs: [{ name: "${certificate_arn}" }]
          validation_context:
            trusted_ca: { inline_string: ${spiffe_bundle} }
            match_typed_subject_alt_names:
            - san_type: URI
              matcher: { prefix: "spiffe://${trust_domain}/" }
    filters:
    - name: envoy.filters.network.rbac
      typed_config:
        "@type": type.googleapis.com/envoy.extensions.filters.network.rbac.v3.RBAC
        stat_prefix: mqtt
        rules:
          action: ALLOW
          policies:
            mqtt_clients:
              permissions: [{ any: true }]
              principals:
              - authenticated: { principal_name: { exact: "spiffe://example.org/ns/prod/sa/billing" } }
    - name: envoy.filters.network.tcp_proxy
      typed_config:
        "@type": type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy
        stat_prefix: mqtt
        cluster: mqtt_broker
        idle_timeout: 3600s
```

- Mutual TLS is required, and the SAN matcher limits it to the trust domain at the handshake.
- The network `rbac` filter allows only the SPIFFE IDs of workloads with `mqtt_access`; any other device has its connection closed.

#### 2. `tcp_proxy`: forward to the broker

`tcp_proxy` forwards the MQTT bytes without parsing them, with a one-hour idle timeout for long-lived device sessions. AWS WAF doesn't inspect them; the TLS inspector still records JA3 and JA4 fingerprints, but nothing evaluates them. The `mqtt_broker` cluster connects to `mqtt.<domain_name>` on 8883, which resolves to the VPC resource address (`129.224.0.x`) in the ingress VPC. Upstream TLS sets that name as SNI and accepts only a certificate valid for it and issued by the Amazon root CAs: the broker's Network Load Balancer presents your ACM certificate and passes MQTT to the broker on 1883.

```yaml
- name: mqtt_broker
  type: STRICT_DNS
  load_assignment:
    cluster_name: mqtt_broker
    endpoints:
    - lb_endpoints:
      - endpoint: { address: { socket_address: { address: "${mqtt_domain_name}", port_value: 8883 } } }
  transport_socket:
    name: envoy.transport_sockets.tls
    typed_config:
      "@type": type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext
      sni: ${mqtt_domain_name}
      common_tls_context:
        validation_context:
          trusted_ca: { inline_string: ${amazon_root_cas} }
          match_typed_subject_alt_names:
          - san_type: DNS
            matcher: { exact: "${mqtt_domain_name}" }
```

## Going further

This pattern keeps the identity and configuration pieces as small as possible. For production, consider:

- **Issuing SPIFFE identities with SPIRE** (or AWS Private CA) instead of the test CA, with short-lived certificates rotated by the workload. JWT-SVIDs are an option for workloads that can't present a client certificate.
- **Browser and mobile users**: the tokens and credentials here come from the CLI. A web or mobile application would sign in with the authorization code flow (Cognito managed login), and get and refresh identity pool credentials and sign with an AWS SDK or AWS Amplify.
- **Another identity provider**: an identity pool also accepts OIDC and SAML providers, with the same claim-to-tag mapping. Without an identity pool, register the provider as an [IAM OIDC identity provider](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_providers_create_oidc.html) and exchange its ID token with AWS STS `AssumeRoleWithWebIdentity`. STS takes session tags only from the token's `https://aws.amazon.com/tags` claim ([passing session tags](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_session-tags.html#id_session-tags_adding-assume-role-idp)), so the provider must add that claim with the user's ID, and the auth policy condition compares `x-caller-id` with that tag.
- **Dynamic configuration**: the configuration is static and redeployed with the IaC. A larger fleet would use an xDS control plane.
- **Rate limiting per identity** with Envoy's local rate limit filter keyed on `x-caller-id`, on top of the WAF limit per IP address.
- **Per-device broker permissions**: a broker credential per device and per-topic access rules, as described in [TCP: identity stops at the proxy](#tcp-identity-stops-at-the-proxy). Alternatively, keep identity at the proxy and give each device class its own port and topic prefix.
- **Multi-account**: put the services and the broker's resource configuration in other accounts and share them with AWS RAM, as in the [multi-account patterns](../../2-multi_account/). The ingress VPC only needs the service network association.
- **Restrictive auth policies**: see the [Auth Policies & SigV4 toolkit](../../4-auth_policies/).
