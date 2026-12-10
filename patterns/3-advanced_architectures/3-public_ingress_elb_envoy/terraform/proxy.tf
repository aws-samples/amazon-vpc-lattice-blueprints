/* Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
 SPDX-License-Identifier: MIT-0 */

# --- patterns/3-advanced_architectures/3-public_ingress_elb_envoy/terraform/proxy.tf ---

# ---------- INGRESS VPC ----------
module "ingress_vpc" {
  source  = "aws-ia/vpc/aws"
  version = "= 4.9.0"

  name       = "ingress-vpc-${var.identifier}"
  cidr_block = "10.0.0.0/16"
  az_count   = 2

  subnets = {
    public = {
      netmask                   = 24
      nat_gateway_configuration = "none"
    }
  }
}

# Security Group (proxy)
resource "aws_security_group" "proxy_sg" {
  name        = "ingress-vpc-proxy-security-group-${var.identifier}"
  description = "ELB for Envoy proxy - HTTPS and MQTT listeners"
  vpc_id      = module.ingress_vpc.vpc_attributes.id
}

resource "aws_vpc_security_group_ingress_rule" "proxy_https" {
  for_each          = toset(var.client_cidr_blocks)
  security_group_id = aws_security_group.proxy_sg.id

  from_port   = 443
  to_port     = 443
  ip_protocol = "tcp"
  cidr_ipv4   = each.value
}

resource "aws_vpc_security_group_ingress_rule" "proxy_mqtt" {
  for_each          = toset(var.client_cidr_blocks)
  security_group_id = aws_security_group.proxy_sg.id

  from_port   = 8883
  to_port     = 8883
  ip_protocol = "tcp"
  cidr_ipv4   = each.value
}

resource "aws_vpc_security_group_egress_rule" "proxy_https" {
  security_group_id = aws_security_group.proxy_sg.id

  from_port   = 443
  to_port     = 443
  ip_protocol = "tcp"
  cidr_ipv4   = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "proxy_mqtt" {
  security_group_id = aws_security_group.proxy_sg.id

  from_port   = 8883
  to_port     = 8883
  ip_protocol = "tcp"
  cidr_ipv4   = "0.0.0.0/0"
}

# ---------- VPC LATTICE ACCESS (INGRESS VPC) ----------
resource "aws_vpclattice_service_network_vpc_association" "ingress_vpc" {
  vpc_identifier             = module.ingress_vpc.vpc_attributes.id
  service_network_identifier = module.service_network.service_network.id
  security_group_ids         = [aws_security_group.vpclattice_sg.id]
  private_dns_enabled        = true

  dns_options {
    private_dns_preference = "VERIFIED_DOMAINS_ONLY"
  }
}

# Security Group (VPC Lattice VPC association)
resource "aws_security_group" "vpclattice_sg" {
  name        = "ingress-vpc-vpclattice-security-group-${var.identifier}"
  description = "VPC Lattice association - traffic from the proxy only"
  vpc_id      = module.ingress_vpc.vpc_attributes.id
}

resource "aws_vpc_security_group_ingress_rule" "vpclattice_https_from_proxy" {
  security_group_id = aws_security_group.vpclattice_sg.id

  from_port                    = 443
  to_port                      = 443
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.proxy_sg.id
}

resource "aws_vpc_security_group_ingress_rule" "vpclattice_mqtt_from_proxy" {
  security_group_id = aws_security_group.vpclattice_sg.id

  from_port                    = 8883
  to_port                      = 8883
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.proxy_sg.id
}

# ---------- ELB FOR ENVOY PROXY ----------
locals {
  # The template has plain placeholders only, shared with the CloudFormation Makefile: multi-line values go in as JSON
  # strings, and the MQTT principals as a JSON list (JSON is valid YAML)
  envoy_configuration = templatefile("${path.module}/../application/envoy/envoy.yaml.tpl", {
    certificate_arn     = var.certificate_arn
    domain_name         = var.domain_name
    region              = var.aws_region
    trust_domain        = local.spiffe_trust_domain
    spiffe_bundle       = jsonencode("${trimspace(tls_self_signed_cert.spiffe_ca.cert_pem)}\n")
    amazon_root_cas     = jsonencode("${trimspace(join("\n", [for ca in data.http.amazon_root_ca : ca.response_body]))}\n")
    cognito_issuer      = "https://${aws_cognito_user_pool.users.endpoint}"
    cognito_client_id   = aws_cognito_user_pool_client.cli.id
    caller_identity_lua = jsonencode("${trimspace(file("${path.module}/../application/envoy/caller_identity.lua"))}\n")
    mqtt_principals     = jsonencode([for id in local.mqtt_spiffe_ids : { authenticated = { principal_name = { exact = id } } }])
    mqtt_domain_name    = "mqtt.${var.domain_name}"
  })
}

# deploy.sh creates the proxy with the AWS CLI (proxy_deployment output) and writes its ARN to proxy.auto.tfvars.
# Terraform manages its certificate association and public DNS record; until the proxy exists (the first apply of deploy.sh), both have a count of 0.
data "awscc_elasticloadbalancingproxy_proxy" "ingress" {
  count = var.proxy_arn == null ? 0 : 1

  id = var.proxy_arn
}

resource "awscc_elasticloadbalancingproxy_certificate_association" "certificate_association" {
  count = var.proxy_arn == null ? 0 : 1

  proxy_arn       = var.proxy_arn
  certificate_arn = var.certificate_arn
}

# Envoy application logs
resource "aws_cloudwatch_log_group" "proxy" {
  name              = "/aws/elb-proxy/envoy-proxy-${var.identifier}"
  retention_in_days = 7
}

# ---------- AWS WAF ----------
resource "aws_wafv2_web_acl" "proxy" {
  name  = "web-acl-${var.identifier}"
  scope = "REGIONAL"

  default_action {
    allow {}
  }

  rule {
    name     = "aws-common-rule-set"
    priority = 10

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesCommonRuleSet"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "aws-common-rule-set"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "aws-known-bad-inputs"
    priority = 20

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesKnownBadInputsRuleSet"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "aws-known-bad-inputs"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "rate-limit-per-ip"
    priority = 30

    action {
      block {}
    }

    statement {
      rate_based_statement {
        limit              = 1000
        aggregate_key_type = "IP"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "rate-limit-per-ip"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "web-acl-${var.identifier}"
    sampled_requests_enabled   = true
  }
}

resource "aws_wafv2_web_acl_logging_configuration" "proxy" {
  resource_arn            = aws_wafv2_web_acl.proxy.arn
  log_destination_configs = [aws_cloudwatch_log_group.waf.arn]
}

# AWS WAF requires the log group name to start with aws-waf-logs-
resource "aws_cloudwatch_log_group" "waf" {
  name              = "aws-waf-logs-${var.identifier}"
  retention_in_days = 7
}

# ---------- AMAZON TRUST SERVICES ROOT CAS ----------
# Trust anchors for the upstream TLS connections (VPC Lattice services with ACM certificates, Amazon Cognito JWKS)
data "http" "amazon_root_ca" {
  for_each = toset(["1", "2", "3", "4"])

  url = "https://www.amazontrust.com/repository/AmazonRootCA${each.key}.pem"

  lifecycle {
    postcondition {
      condition     = self.status_code == 200 && strcontains(self.response_body, "BEGIN CERTIFICATE")
      error_message = "Could not download Amazon Root CA ${each.key}."
    }
  }
}
