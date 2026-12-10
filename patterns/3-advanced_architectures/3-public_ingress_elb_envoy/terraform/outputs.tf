/* Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
 SPDX-License-Identifier: MIT-0 */

# --- patterns/3-advanced_architectures/3-public_ingress_elb_envoy/terraform/outputs.tf ---

output "endpoints" {
  description = "Public endpoints to target during testing."
  value = {
    orders   = "https://orders.${var.domain_name}"
    payments = "https://payments.${var.domain_name}"
    mqtt     = "mqtt.${var.domain_name}:8883"
  }
}

output "vpc_ids" {
  description = "IDs of the ingress VPC (where the proxy runs) and the broker VPC, which the test script uses to show the private path."
  value = {
    ingress = module.ingress_vpc.vpc_attributes.id
    broker  = module.broker_vpc.vpc_attributes.id
  }
}

output "workload_certificates" {
  description = "Test client certificate and private key of each workload (X.509 SVIDs, valid 24 hours)."
  sensitive   = true
  value = {
    billing = {
      certificate = tls_locally_signed_cert.billing.cert_pem
      private_key = tls_private_key.billing.private_key_pem
    }
    reporting = {
      certificate = tls_locally_signed_cert.reporting.cert_pem
      private_key = tls_private_key.reporting.private_key_pem
    }
  }
}

output "roles_anywhere" {
  description = "IAM Roles Anywhere trust anchor, profile and workload roles: inputs of the credential helper (aws_signing_helper)."
  value = {
    trust_anchor_arn = aws_rolesanywhere_trust_anchor.spiffe.arn
    profile_arn      = aws_rolesanywhere_profile.workloads.arn
    role_arns = {
      billing   = aws_iam_role.workload_billing.arn
      reporting = aws_iam_role.workload_reporting.arn
    }
  }
}

output "cognito" {
  description = "Amazon Cognito user pool, app client and identity pool for the user path."
  value = {
    user_pool_id     = aws_cognito_user_pool.users.id
    client_id        = aws_cognito_user_pool_client.cli.id
    identity_pool_id = aws_cognito_identity_pool.users.id
    login_provider   = aws_cognito_user_pool.users.endpoint
  }
}

output "log_groups" {
  description = "CloudWatch log groups: VPC Lattice access logs (service network), Envoy application logs and AWS WAF logs."
  value = {
    vpc_lattice = aws_cloudwatch_log_group.vpclattice_access_logs.name
    proxy       = aws_cloudwatch_log_group.proxy.name
    waf         = aws_cloudwatch_log_group.waf.name
  }
}

# Read by deploy.sh. Sensitive only to keep the rendered Envoy configuration out of the apply output; it holds no secrets.
output "proxy_deployment" {
  description = "Inputs of deploy.sh, which creates the ELB for Envoy proxy and loads its configuration with the AWS CLI."
  sensitive   = true
  value = {
    region          = var.aws_region
    certificate_arn = var.certificate_arn
    # Input of aws elb-proxy create-proxy. The proxy starts with application/envoy/bootstrap.yaml, because a listener can only name the ACM certificate once it is associated.
    # The web ACL can only be set at creation.
    create_proxy = {
      name         = "envoy-proxy-${var.identifier}"
      type         = "envoy"
      proxyVersion = "1.40"
      roleArn      = aws_iam_role.proxy.arn
      configuration = {
        configurationFile = { configurationBytes = filebase64("${path.module}/../application/envoy/bootstrap.yaml") }
      }
      networkConfiguration = {
        ipConfiguration = {
          ipAddressingConfiguration = { ipv4Addressability = "internet-facing", ipv6Addressability = "off" }
        }
        vpcConfiguration = {
          subnets        = [for s in values(module.ingress_vpc.public_subnet_attributes_by_az) : { subnetId = s.id }]
          securityGroups = [{ securityGroupId = aws_security_group.proxy_sg.id }]
        }
      }
      attributes = [
        { key = "waf.web_acl_arn", value = aws_wafv2_web_acl.proxy.arn },
        { key = "waf.fail_open.enabled", value = "false" },
      ]
    }
    # Configuration with the TLS listeners, loaded once the certificate is associated
    envoy_configuration = base64encode(local.envoy_configuration)
  }
}
