<!-- BEGIN_TF_DOCS -->
# Amazon VPC Lattice - Public Ingress with ELB for Envoy (Terraform)

Terraform implementation of the Public Ingress with ELB for Envoy pattern. For the architecture, the identity paths and the testing steps, see the [pattern README](../README.md).

> **Note**: Terraform doesn't manage the ELB for Envoy proxy itself: its Cloud Control (`awscc`) resource fails to update the proxy configuration. `deploy.sh` creates the proxy and loads its configuration with the AWS CLI; Terraform manages everything else, including the certificate association and the public wildcard record.

## Prerequisites

### What you provide

| Prerequisite | Input | Requirement |
|--------------|-------|-------------|
| AWS account | | In a Region where ELB for Envoy is available, with the [permissions](#permissions) below |
| Route 53 public hosted zone | `public_hosted_zone_id`, `domain_name` | An existing public hosted zone in the same account. `domain_name` is the subdomain the pattern serves, for example `edge.example.com` in the `example.com` zone |
| ACM certificate | `certificate_arn` | An issued certificate, public or imported, in the deployment Region for `*.<domain_name>` (for example `*.edge.example.com`). The pattern doesn't create it: the proxy, both VPC Lattice services, and the NLB use it as is |

### Tools

| Tool | Version | Used for |
|------|---------|----------|
| Terraform | >= 1.3.0 | Deployment |
| AWS CLI | With the `elb-proxy` commands (`aws elb-proxy help`) | `deploy.sh` and `destroy.sh`, and creating a Cognito user in the testing steps |
| Python 3 | | `deploy.sh`, to read the Terraform output |
| curl | 7.87 or later | Testing: `--aws-sigv4` with an unsigned payload |
| [`aws_signing_helper`](https://docs.aws.amazon.com/rolesanywhere/latest/userguide/credential-helper.html) | | Testing: exchanges a workload certificate for AWS credentials |

Terraform downloads the Amazon Trust Services root certificates from `www.amazontrust.com` at plan time, so the machine you deploy from needs access to it.

### Permissions

| Service | Resources |
|---------|-----------|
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

`./deploy.sh` runs `terraform init` and `terraform apply`, creates the proxy with a bootstrap configuration (one HTTP listener that answers `503`), applies again to associate the certificate and create the public wildcard record, and then loads the configuration with the HTTPS and MQTT listeners. The proxy loads TLS listeners only once the certificate is associated, hence the order. Arguments pass through to `terraform apply`.

```bash
# Clone the repository
git clone https://github.com/aws-samples/amazon-vpc-lattice-blueprints.git

# Navigate to the Terraform directory
cd patterns/3-advanced_architectures/3-public_ingress_elb_envoy/terraform

# Deploy
./deploy.sh -var public_hosted_zone_id=<hosted zone ID> -var domain_name=edge.example.com -var certificate_arn=<certificate ARN>
```

> **Tip**: Put the variables in a `terraform.tfvars` file so the deploy and the destroy use the same values.

Run `./deploy.sh` again after a change: it reuses the proxy and loads the Envoy configuration only if it changed. Proxy settings fixed at creation (role, subnets, security group, web ACL) need `./destroy.sh` first. The script writes the proxy ARN to `proxy.auto.tfvars`; leave that file in place.

> **Note**: The test CA and the workload keys are in the Terraform state. The workload certificates are valid for 24 hours; run `./deploy.sh` again to issue new ones from the same CA, as Terraform replaces a certificate once it has expired. The CA lasts 30 days; after that, the same run also replaces the CA, the trust anchor and the proxy's trust bundle.

## Cleanup

```bash
./destroy.sh
```

## Observability

The pattern creates three CloudWatch Logs log groups, each with 7-day retention:

- `/aws/vpclattice/<identifier>`: VPC Lattice access logs for the service network, one entry per request or connection. The auth policy decision and the caller IAM role show here.
- `/aws/elb-proxy/envoy-proxy-<identifier>`: Envoy application logs from the proxy.
- `aws-waf-logs-<identifier>`: AWS WAF logs for the HTTPS listener (WAF doesn't inspect the MQTT listener).

```bash
aws logs tail /aws/vpclattice/<identifier> --follow
```

> **Cost note**: While deployed, this pattern runs an ELB for Envoy proxy, an EC2 instance, four interface VPC endpoints per Availability Zone, a VPC Lattice service network with two services and a resource gateway, an AWS WAF web ACL and CloudWatch Logs ingestion. Tear it down with `./destroy.sh` when you are done.

## Testing

After `./deploy.sh`, run [`test.sh`](../test.sh) from the pattern directory. The [Testing](../README.md#testing) section of the pattern README explains its options and each test.

```bash
cd ..
./test.sh terraform
```

## Requirements

| Name | Version |
| ---- | ------- |
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.3.0 |
| <a name="requirement_archive"></a> [archive](#requirement\_archive) | >= 2.8.1 |
| <a name="requirement_aws"></a> [aws](#requirement\_aws) | >= 6.75.0 |
| <a name="requirement_awscc"></a> [awscc](#requirement\_awscc) | >= 1.112.0 |
| <a name="requirement_http"></a> [http](#requirement\_http) | >= 3.6.3 |
| <a name="requirement_time"></a> [time](#requirement\_time) | >= 0.14.2 |
| <a name="requirement_tls"></a> [tls](#requirement\_tls) | >= 4.4.2 |

## Providers

| Name | Version |
| ---- | ------- |
| <a name="provider_archive"></a> [archive](#provider\_archive) | >= 2.8.1 |
| <a name="provider_aws"></a> [aws](#provider\_aws) | >= 6.75.0 |
| <a name="provider_awscc"></a> [awscc](#provider\_awscc) | >= 1.112.0 |
| <a name="provider_http"></a> [http](#provider\_http) | >= 3.6.3 |
| <a name="provider_time"></a> [time](#provider\_time) | >= 0.14.2 |
| <a name="provider_tls"></a> [tls](#provider\_tls) | >= 4.4.2 |

## Modules

| Name | Source | Version |
| ---- | ------ | ------- |
| <a name="module_broker_vpc"></a> [broker\_vpc](#module\_broker\_vpc) | aws-ia/vpc/aws | = 4.9.0 |
| <a name="module_broker_vpc_endpoints"></a> [broker\_vpc\_endpoints](#module\_broker\_vpc\_endpoints) | ../../../tf_modules/vpc_endpoints | n/a |
| <a name="module_ingress_vpc"></a> [ingress\_vpc](#module\_ingress\_vpc) | aws-ia/vpc/aws | = 4.9.0 |
| <a name="module_service_network"></a> [service\_network](#module\_service\_network) | aws-ia/amazon-vpc-lattice-module/aws | = 1.1.0 |
| <a name="module_vpclattice_services"></a> [vpclattice\_services](#module\_vpclattice\_services) | aws-ia/amazon-vpc-lattice-module/aws | = 1.1.0 |

## Resources

| Name | Type |
| ---- | ---- |
| [aws_cloudwatch_log_group.proxy](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.vpclattice_access_logs](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_group.waf](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cognito_identity_pool.users](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cognito_identity_pool) | resource |
| [aws_cognito_identity_pool_provider_principal_tag.users](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cognito_identity_pool_provider_principal_tag) | resource |
| [aws_cognito_identity_pool_roles_attachment.users](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cognito_identity_pool_roles_attachment) | resource |
| [aws_cognito_user_pool.users](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cognito_user_pool) | resource |
| [aws_cognito_user_pool_client.cli](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cognito_user_pool_client) | resource |
| [aws_ecr_pull_through_cache_rule.ecr_public](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ecr_pull_through_cache_rule) | resource |
| [aws_ecr_repository.broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ecr_repository) | resource |
| [aws_iam_instance_profile.broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_instance_profile) | resource |
| [aws_iam_role.broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.lambda_role](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.proxy](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.users](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.workload_billing](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.workload_reporting](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role_policy.broker_image](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.proxy_logs](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.users_invoke](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.workload_billing_invoke](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.workload_reporting_invoke](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy_attachment.broker_ssm](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_iam_role_policy_attachment.lambda_basic_execution](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_instance.broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/instance) | resource |
| [aws_lambda_function.orders](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_function.payments](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lb.broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lb) | resource |
| [aws_lb_listener.broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lb_listener) | resource |
| [aws_lb_target_group.broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lb_target_group) | resource |
| [aws_lb_target_group_attachment.broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lb_target_group_attachment) | resource |
| [aws_rolesanywhere_profile.workloads](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/rolesanywhere_profile) | resource |
| [aws_rolesanywhere_trust_anchor.spiffe](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/rolesanywhere_trust_anchor) | resource |
| [aws_route53_record.domain_verification](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route53_record) | resource |
| [aws_route53_record.orders_a](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route53_record) | resource |
| [aws_route53_record.orders_aaaa](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route53_record) | resource |
| [aws_route53_record.payments_a](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route53_record) | resource |
| [aws_route53_record.payments_aaaa](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route53_record) | resource |
| [aws_route53_record.public_wildcard](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route53_record) | resource |
| [aws_route53_zone.ingress_vpc](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/route53_zone) | resource |
| [aws_security_group.broker_nlb_sg](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/security_group) | resource |
| [aws_security_group.broker_resource_gateway_sg](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/security_group) | resource |
| [aws_security_group.broker_sg](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/security_group) | resource |
| [aws_security_group.proxy_sg](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/security_group) | resource |
| [aws_security_group.vpclattice_sg](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/security_group) | resource |
| [aws_vpc_security_group_egress_rule.broker_endpoints](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_egress_rule) | resource |
| [aws_vpc_security_group_egress_rule.broker_s3](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_egress_rule) | resource |
| [aws_vpc_security_group_egress_rule.nlb_to_broker](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_egress_rule) | resource |
| [aws_vpc_security_group_egress_rule.proxy_https](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_egress_rule) | resource |
| [aws_vpc_security_group_egress_rule.proxy_mqtt](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_egress_rule) | resource |
| [aws_vpc_security_group_egress_rule.resource_gateway_to_nlb](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_egress_rule) | resource |
| [aws_vpc_security_group_ingress_rule.broker_from_nlb](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_ingress_rule) | resource |
| [aws_vpc_security_group_ingress_rule.nlb_from_resource_gateway](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_ingress_rule) | resource |
| [aws_vpc_security_group_ingress_rule.proxy_https](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_ingress_rule) | resource |
| [aws_vpc_security_group_ingress_rule.proxy_mqtt](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_ingress_rule) | resource |
| [aws_vpc_security_group_ingress_rule.vpclattice_https_from_proxy](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_ingress_rule) | resource |
| [aws_vpc_security_group_ingress_rule.vpclattice_mqtt_from_proxy](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpc_security_group_ingress_rule) | resource |
| [aws_vpclattice_access_log_subscription.service_network_access_logs](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpclattice_access_log_subscription) | resource |
| [aws_vpclattice_auth_policy.orders](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpclattice_auth_policy) | resource |
| [aws_vpclattice_auth_policy.payments](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpclattice_auth_policy) | resource |
| [aws_vpclattice_domain_verification.domain](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpclattice_domain_verification) | resource |
| [aws_vpclattice_resource_configuration.mqtt](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpclattice_resource_configuration) | resource |
| [aws_vpclattice_resource_gateway.resource_gateway](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpclattice_resource_gateway) | resource |
| [aws_vpclattice_service_network_resource_association.mqtt](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpclattice_service_network_resource_association) | resource |
| [aws_vpclattice_service_network_vpc_association.ingress_vpc](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/vpclattice_service_network_vpc_association) | resource |
| [aws_wafv2_web_acl.proxy](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/wafv2_web_acl) | resource |
| [aws_wafv2_web_acl_logging_configuration.proxy](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/wafv2_web_acl_logging_configuration) | resource |
| [awscc_elasticloadbalancingproxy_certificate_association.certificate_association](https://registry.terraform.io/providers/hashicorp/awscc/latest/docs/resources/elasticloadbalancingproxy_certificate_association) | resource |
| [time_sleep.role_propagation](https://registry.terraform.io/providers/hashicorp/time/latest/docs/resources/sleep) | resource |
| [tls_cert_request.billing](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/cert_request) | resource |
| [tls_cert_request.reporting](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/cert_request) | resource |
| [tls_locally_signed_cert.billing](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/locally_signed_cert) | resource |
| [tls_locally_signed_cert.reporting](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/locally_signed_cert) | resource |
| [tls_private_key.billing](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/private_key) | resource |
| [tls_private_key.reporting](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/private_key) | resource |
| [tls_private_key.spiffe_ca](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/private_key) | resource |
| [tls_self_signed_cert.spiffe_ca](https://registry.terraform.io/providers/hashicorp/tls/latest/docs/resources/self_signed_cert) | resource |
| [archive_file.orders](https://registry.terraform.io/providers/hashicorp/archive/latest/docs/data-sources/file) | data source |
| [archive_file.payments](https://registry.terraform.io/providers/hashicorp/archive/latest/docs/data-sources/file) | data source |
| [aws_caller_identity.current](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/caller_identity) | data source |
| [aws_ec2_managed_prefix_list.s3](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/ec2_managed_prefix_list) | data source |
| [aws_iam_policy_document.broker_assume_role](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.broker_image](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.lambda_assume_role_policy](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.orders_auth](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.payments_auth](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.proxy_assume_role](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.proxy_logs](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.service_network_auth](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.users_assume_role](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.users_invoke](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.workload_billing_assume_role](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.workload_billing_invoke](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.workload_reporting_assume_role](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.workload_reporting_invoke](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_ssm_parameter.al2023_arm64](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/ssm_parameter) | data source |
| [awscc_elasticloadbalancingproxy_proxy.ingress](https://registry.terraform.io/providers/hashicorp/awscc/latest/docs/data-sources/elasticloadbalancingproxy_proxy) | data source |
| [http_http.amazon_root_ca](https://registry.terraform.io/providers/hashicorp/http/latest/docs/data-sources/http) | data source |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| <a name="input_certificate_arn"></a> [certificate\_arn](#input\_certificate\_arn) | ARN of an issued ACM certificate in `aws_region` that covers `*.<domain_name>` (a wildcard certificate). The proxy listeners and the custom domain names of both VPC Lattice services use it. | `string` | n/a | yes |
| <a name="input_domain_name"></a> [domain\_name](#input\_domain\_name) | Domain in the `public_hosted_zone_id` zone that the pattern serves (for example, edge.example.com). Clients reach orders.<domain\_name>, payments.<domain\_name> and mqtt.<domain\_name>. | `string` | n/a | yes |
| <a name="input_public_hosted_zone_id"></a> [public\_hosted\_zone\_id](#input\_public\_hosted\_zone\_id) | ID of an existing Amazon Route 53 public hosted zone in this account that contains `domain_name` (for example, Z0123456789ABCDEFGHIJ). The pattern adds the public wildcard record for `domain_name` and the TXT record that verifies `domain_name` in VPC Lattice to it. | `string` | n/a | yes |
| <a name="input_aws_region"></a> [aws\_region](#input\_aws\_region) | AWS Region to use in the example. It must be one where Elastic Load Balancing for Envoy is available. | `string` | `"eu-west-1"` | no |
| <a name="input_broker_instance_type"></a> [broker\_instance\_type](#input\_broker\_instance\_type) | EC2 instance type of the MQTT broker (Arm64, Graviton). | `string` | `"t4g.micro"` | no |
| <a name="input_client_cidr_blocks"></a> [client\_cidr\_blocks](#input\_client\_cidr\_blocks) | IPv4 ranges allowed to reach the proxy listeners (HTTPS and MQTT). | `list(string)` | <pre>[<br/>  "0.0.0.0/0"<br/>]</pre> | no |
| <a name="input_identifier"></a> [identifier](#input\_identifier) | Project identifier. It is part of the proxy name, which ELB for Envoy limits to 32 characters. | `string` | `"public-ingress"` | no |
| <a name="input_proxy_arn"></a> [proxy\_arn](#input\_proxy\_arn) | ARN of the ELB for Envoy proxy. deploy.sh creates the proxy with the AWS CLI and sets this in proxy.auto.tfvars; leave it unset. | `string` | `null` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| <a name="output_cognito"></a> [cognito](#output\_cognito) | Amazon Cognito user pool, app client and identity pool for the user path. |
| <a name="output_endpoints"></a> [endpoints](#output\_endpoints) | Public endpoints to target during testing. |
| <a name="output_log_groups"></a> [log\_groups](#output\_log\_groups) | CloudWatch log groups: VPC Lattice access logs (service network), Envoy application logs and AWS WAF logs. |
| <a name="output_proxy_deployment"></a> [proxy\_deployment](#output\_proxy\_deployment) | Inputs of deploy.sh, which creates the ELB for Envoy proxy and loads its configuration with the AWS CLI. |
| <a name="output_roles_anywhere"></a> [roles\_anywhere](#output\_roles\_anywhere) | IAM Roles Anywhere trust anchor, profile and workload roles: inputs of the credential helper (aws\_signing\_helper). |
| <a name="output_vpc_ids"></a> [vpc\_ids](#output\_vpc\_ids) | IDs of the ingress VPC (where the proxy runs) and the broker VPC, which the test script uses to show the private path. |
| <a name="output_workload_certificates"></a> [workload\_certificates](#output\_workload\_certificates) | Test client certificate and private key of each workload (X.509 SVIDs, valid 24 hours). |
<!-- END_TF_DOCS -->
