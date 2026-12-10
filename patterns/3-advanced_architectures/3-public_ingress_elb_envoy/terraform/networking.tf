/* Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
 SPDX-License-Identifier: MIT-0 */

# --- patterns/3-advanced_architectures/3-public_ingress_elb_envoy/terraform/networking.tf ---

# ---------- VPC LATTICE SERVICE NETWORK ----------
# Authenticated principals of this account, from the ingress VPC. Each service narrows it down.
# Any principal of this account, from the ingress VPC only
data "aws_iam_policy_document" "service_network_auth" {
  statement {
    effect    = "Allow"
    actions   = ["vpc-lattice-svcs:Invoke"]
    resources = ["*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:PrincipalAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "StringEquals"
      variable = "vpc-lattice-svcs:SourceVpc"
      values   = [module.ingress_vpc.vpc_attributes.id]
    }
  }
}

module "service_network" {
  source  = "aws-ia/amazon-vpc-lattice-module/aws"
  version = "= 1.1.0"

  service_network = {
    name        = "service-network-${var.identifier}"
    auth_type   = "AWS_IAM"
    auth_policy = data.aws_iam_policy_document.service_network_auth.json
  }
}

# ---------- VPC LATTICE ACCESS LOGGING ----------
resource "aws_cloudwatch_log_group" "vpclattice_access_logs" {
  name              = "/aws/vpclattice/${var.identifier}"
  retention_in_days = 7
}

# Access log subscription (service network scope - covers the services and the VPC resource)
resource "aws_vpclattice_access_log_subscription" "service_network_access_logs" {
  resource_identifier = module.service_network.service_network.arn
  destination_arn     = aws_cloudwatch_log_group.vpclattice_access_logs.arn
}

# ---------- DNS ----------
# Public DNS: every name under the domain goes to the proxy
resource "aws_route53_record" "public_wildcard" {
  count = var.proxy_arn == null ? 0 : 1

  zone_id = var.public_hosted_zone_id
  name    = "*.${var.domain_name}"
  type    = "CNAME"
  ttl     = 300
  records = [data.awscc_elasticloadbalancingproxy_proxy.ingress[0].dns_name]
}

# Private DNS (ingress VPC only): each service name to its VPC Lattice service.
# The proxy resolves the Host header here, so a new service needs a record, not a proxy change.
resource "aws_route53_zone" "ingress_vpc" {
  name = var.domain_name

  vpc {
    vpc_id = module.ingress_vpc.vpc_attributes.id
  }
}

resource "aws_route53_record" "orders_a" {
  zone_id = aws_route53_zone.ingress_vpc.zone_id
  name    = "orders.${var.domain_name}"
  type    = "A"

  alias {
    name                   = module.vpclattice_services.services["orders"].attributes.dns_entry[0].domain_name
    zone_id                = module.vpclattice_services.services["orders"].attributes.dns_entry[0].hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "orders_aaaa" {
  zone_id = aws_route53_zone.ingress_vpc.zone_id
  name    = "orders.${var.domain_name}"
  type    = "AAAA"

  alias {
    name                   = module.vpclattice_services.services["orders"].attributes.dns_entry[0].domain_name
    zone_id                = module.vpclattice_services.services["orders"].attributes.dns_entry[0].hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "payments_a" {
  zone_id = aws_route53_zone.ingress_vpc.zone_id
  name    = "payments.${var.domain_name}"
  type    = "A"

  alias {
    name                   = module.vpclattice_services.services["payments"].attributes.dns_entry[0].domain_name
    zone_id                = module.vpclattice_services.services["payments"].attributes.dns_entry[0].hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "payments_aaaa" {
  zone_id = aws_route53_zone.ingress_vpc.zone_id
  name    = "payments.${var.domain_name}"
  type    = "AAAA"

  alias {
    name                   = module.vpclattice_services.services["payments"].attributes.dns_entry[0].domain_name
    zone_id                = module.vpclattice_services.services["payments"].attributes.dns_entry[0].hosted_zone_id
    evaluate_target_health = false
  }
}
