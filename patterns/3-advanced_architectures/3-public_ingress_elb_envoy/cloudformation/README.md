# Amazon VPC Lattice - Public Ingress with ELB for Envoy (AWS CloudFormation)

CloudFormation implementation of the Public Ingress with ELB for Envoy pattern. For the architecture, the identity paths and the testing steps, see the [pattern README](../README.md).

## Prerequisites

### What you provide

| Prerequisite | Parameter | Requirement |
|--------------|-----------|-------------|
| AWS account | | In a Region where ELB for Envoy is available, with the [permissions](#permissions) below |
| Route 53 public hosted zone | `PUBLIC_HOSTED_ZONE_ID`, `DOMAIN_NAME` | An existing public hosted zone in the same account. `DOMAIN_NAME` is the subdomain the pattern serves, for example `edge.example.com` in the `example.com` zone |
| ACM certificate | `CERTIFICATE_ARN` | An issued certificate, public or imported, in the deployment Region for `*.<DOMAIN_NAME>` (for example `*.edge.example.com`). The pattern doesn't create it: the proxy, both VPC Lattice services, and the NLB use it as is |

### Tools

| Tool | Version | Used for |
|------|---------|----------|
| AWS CLI | With the `elb-proxy` commands (`aws elb-proxy help`) | Deploying the stacks, and creating a Cognito user in the testing steps |
| Make, OpenSSL, `jq` | | Deployment: the Makefile generates the test certificates |
| `envsubst` | Part of GNU gettext (`brew install gettext` on macOS) | Deployment: fills in the broker user data and the Envoy configuration from the same templates in [`../application/`](../application/) that Terraform uses |
| Python 3 with pip | | Deployment: packages the custom resources' functions with their boto3 version |
| curl | 7.87 or later | Testing: `--aws-sigv4` with an unsigned payload |
| [`aws_signing_helper`](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/credential-helper.html) | | Testing: exchanges a workload certificate for AWS credentials |

The Makefile downloads the Amazon Trust Services root certificates from `www.amazontrust.com` at deploy time, so the machine you deploy from needs access to it.

### Permissions

| Service | Resources |
|---------|-----------|
| AWS CloudFormation | Stacks, with `CAPABILITY_NAMED_IAM` and `CAPABILITY_AUTO_EXPAND` |
| Amazon S3 | A bucket for the packaged Lambda code and the Envoy configuration |
| ELB for Envoy | Proxies and certificate associations |
| VPC Lattice | Service networks, services, listeners, target groups, resource gateways, resource configurations, domain verifications, associations, auth policies, access log subscriptions |
| Amazon EC2 | VPCs, subnets, internet gateways, VPC endpoints, security groups, instances |
| Elastic Load Balancing | Network Load Balancers, target groups, listeners |
| Amazon ECR | Pull through cache rules, repositories |
| IAM Roles Anywhere | Trust anchors, profiles |
| Amazon Cognito | User pools, identity pools |
| AWS Lambda, Systems Manager Parameter Store, AWS WAF, Route 53, CloudWatch Logs | The resources the pattern creates in each |
| ACM | Read the certificate you provide |
| IAM | Create roles and policies |

## Deployment

`make deploy` generates the test certificates in `.build/` and deploys six stacks in order, each named `vpclattice-<IDENTIFIER>-<part>`:

1. `common` (the bucket, and the Lambda, broker and proxy roles),
2. `identity` (IAM Roles Anywhere and Cognito),
3. `network` (the service network and the ingress VPC),
4. `backends` (the orders and payments services),
5. `broker` (the MQTT broker and its resource configuration), and
6. `proxy` (AWS WAF, the proxy and the public wildcard record).

Each step is also a target of its own (`deploy-common`, `deploy-proxy`, ...).

In the proxy stack, the proxy starts with a bootstrap configuration (one HTTP listener that answers `503`), the certificate is associated, and then a custom resource loads the configuration with the HTTPS and MQTT listeners. The proxy loads TLS listeners only once the certificate is associated, hence the order.

```bash
# Clone the repository
git clone https://github.com/aws-samples/amazon-vpc-lattice-blueprints.git

# Navigate to the CloudFormation directory
cd patterns/3-advanced_architectures/3-public_ingress_elb_envoy/cloudformation

# Deploy
make deploy DOMAIN_NAME=edge.example.com PUBLIC_HOSTED_ZONE_ID=<hosted zone ID> CERTIFICATE_ARN=<certificate ARN>
```

You can also override `REGION` (default `eu-west-1`), `IDENTIFIER` (default `public-ingress`, which also names the stacks through `STACK_PREFIX`), `CLIENT_CIDR_BLOCKS` (the IPv4 ranges allowed to reach the proxy, comma-separated, default `0.0.0.0/0`) and `BROKER_INSTANCE_TYPE` (default `t4g.micro`).

> **Tip**: Export the variables in your shell (`export DOMAIN_NAME=edge.example.com ...`) so `make deploy`, `make undeploy` and the single-step targets use the same values.

Run `make deploy` again after a change: the stacks update only what changed, and the custom resource loads the Envoy configuration only when it changed. A change to a proxy setting fixed at creation (role, subnets, security group, web ACL) makes CloudFormation replace the proxy, which fails because the new one has the same name: run `make undeploy` first.

> **Note**: The test CA and the workload keys stay in `.build/` on this machine, not in a stack. Keep the directory while the pattern is deployed: the identity stack trusts that CA. The workload certificates are valid for 24 hours; `make renew-certificates` signs new ones with the same CA, with nothing to redeploy. The CA lasts 30 days; after that, delete `.build/` and run `make deploy` to create a new CA and update the trust anchor and the proxy.

## Cleanup

```bash
make undeploy
```

## Observability

The pattern creates five CloudWatch Logs log groups, each with 7-day retention:

- `/aws/vpclattice/<identifier>`: VPC Lattice access logs for the service network, one entry per request or connection. The auth policy decision and the caller IAM role show here.
- `/aws/elb-proxy/envoy-proxy-<identifier>`: Envoy application logs from the proxy.
- `aws-waf-logs-<identifier>`: AWS WAF logs for the HTTPS listener (AWS WAF doesn't inspect the MQTT listener).
- `/aws/lambda/proxy-configuration-<identifier>`: logs of the custom resource that loads the Envoy configuration, with the proxy's reason when it rejects one.
- `/aws/lambda/domain-verification-<identifier>`: logs of the custom resource that reads the TXT record of the VPC Lattice domain verification.

```bash
aws logs tail /aws/vpclattice/<identifier> --follow
```

> **Cost note**: While deployed, this pattern runs an ELB for Envoy proxy, an EC2 instance, four interface VPC endpoints per Availability Zone, a VPC Lattice service network with two services and a resource gateway, an AWS WAF web ACL and CloudWatch Logs ingestion. Tear it down with `make undeploy` when you are done.

## Testing

After `make deploy`, run [`test.sh`](../test.sh) from the pattern directory. The [Testing](../README.md#testing) section of the pattern README explains its options and each test.

```bash
cd ..
./test.sh cloudformation
```
