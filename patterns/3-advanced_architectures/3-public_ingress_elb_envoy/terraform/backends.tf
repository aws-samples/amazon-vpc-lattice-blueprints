/* Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
 SPDX-License-Identifier: MIT-0 */

# --- patterns/3-advanced_architectures/3-public_ingress_elb_envoy/terraform/backends.tf ---

# ========== VPC LATTICE SERVICES (HTTPS) ==========

# ---------- LAMBDA FUNCTIONS (orders, payments) ----------
# Code in ../application/lambda: each function answers with its own business data, the identity it received and the request as
# it arrived
data "archive_file" "orders" {
  type        = "zip"
  output_path = "${path.module}/.build/orders.zip"

  source {
    filename = "orders.py"
    content  = file("${path.module}/../application/lambda/orders.py")
  }

  source {
    filename = "common.py"
    content  = file("${path.module}/../application/lambda/common.py")
  }
}

resource "aws_lambda_function" "orders" {
  function_name    = "provider-function-orders-${var.identifier}"
  description      = "Orders service behind VPC Lattice"
  filename         = data.archive_file.orders.output_path
  source_code_hash = data.archive_file.orders.output_base64sha256

  role    = aws_iam_role.lambda_role.arn
  runtime = "python3.14"
  handler = "orders.lambda_handler"
}

data "archive_file" "payments" {
  type        = "zip"
  output_path = "${path.module}/.build/payments.zip"

  source {
    filename = "payments.py"
    content  = file("${path.module}/../application/lambda/payments.py")
  }

  source {
    filename = "common.py"
    content  = file("${path.module}/../application/lambda/common.py")
  }
}

resource "aws_lambda_function" "payments" {
  function_name    = "provider-function-payments-${var.identifier}"
  description      = "Payments service behind VPC Lattice"
  filename         = data.archive_file.payments.output_path
  source_code_hash = data.archive_file.payments.output_base64sha256

  role    = aws_iam_role.lambda_role.arn
  runtime = "python3.14"
  handler = "payments.lambda_handler"
}

# ---------- VPC LATTICE SERVICES ----------
# Two services with custom domain names under var.domain_name and the shared wildcard certificate:
# - orders: workloads (their own roles) and users (the identity pool role).
# - payments: workloads only.
module "vpclattice_services" {
  source  = "aws-ia/amazon-vpc-lattice-module/aws"
  version = "= 1.1.0"

  service_network = {
    identifier = module.service_network.service_network.id
  }

  services = {
    orders = {
      name               = "service-orders-${var.identifier}"
      auth_type          = "AWS_IAM"
      custom_domain_name = "orders.${var.domain_name}"
      certificate_arn    = var.certificate_arn

      listeners = {
        https = {
          name     = "https-listener"
          protocol = "HTTPS"
          port     = 443
          default_action_forward = {
            target_groups = {
              orders = { weight = 100 }
            }
          }
        }
      }
    }

    payments = {
      name               = "service-payments-${var.identifier}"
      auth_type          = "AWS_IAM"
      custom_domain_name = "payments.${var.domain_name}"
      certificate_arn    = var.certificate_arn

      listeners = {
        https = {
          name     = "https-listener"
          protocol = "HTTPS"
          port     = 443
          default_action_forward = {
            target_groups = {
              payments = { weight = 100 }
            }
          }
        }
      }
    }
  }

  target_groups = {
    orders = {
      name = "target-group-orders-${var.identifier}"
      type = "LAMBDA"
      targets = {
        function = { id = aws_lambda_function.orders.arn }
      }
    }

    payments = {
      name = "target-group-payments-${var.identifier}"
      type = "LAMBDA"
      targets = {
        function = { id = aws_lambda_function.payments.arn }
      }
    }
  }
}

# ---------- VPC LATTICE SERVICE AUTH POLICIES ----------
# Two kinds of principals (authentication.tf):
# - Workload roles (IAM Roles Anywhere): the workload signs the request itself.
#   The condition ties the request to the certificate the proxy authenticated: x-caller-id (set by the proxy from that certificate) must be the SPIFFE ID of the certificate the credentials came from.
# - The users role (Amazon Cognito identity pool): the user signs the request itself.
#   The condition ties the request to the access token the proxy validated: x-caller-id (set by the proxy from that token) must be the sub the identity pool tagged the session with.
# The proxy signs nothing and no statement allows its role.

# orders: both workloads, and the users.
data "aws_iam_policy_document" "orders_auth" {
  statement {
    sid       = "AllowWorkloadRoles"
    effect    = "Allow"
    actions   = ["vpc-lattice-svcs:Invoke"]
    resources = ["${module.vpclattice_services.services["orders"].attributes.arn}/*"]

    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.workload_billing.arn, aws_iam_role.workload_reporting.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "vpc-lattice-svcs:RequestHeader/x-caller-id"
      values   = ["$${aws:PrincipalTag/x509SAN/URI}"]
    }
  }

  statement {
    sid       = "AllowUsers"
    effect    = "Allow"
    actions   = ["vpc-lattice-svcs:Invoke"]
    resources = ["${module.vpclattice_services.services["orders"].attributes.arn}/*"]

    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.users.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "vpc-lattice-svcs:RequestHeader/x-caller-id"
      values   = ["$${aws:PrincipalTag/sub}"]
    }
  }
}

resource "aws_vpclattice_auth_policy" "orders" {
  depends_on = [time_sleep.role_propagation]

  resource_identifier = module.vpclattice_services.services["orders"].attributes.arn
  policy              = data.aws_iam_policy_document.orders_auth.json
}

# payments: billing only.
data "aws_iam_policy_document" "payments_auth" {
  statement {
    sid       = "AllowWorkloadRoles"
    effect    = "Allow"
    actions   = ["vpc-lattice-svcs:Invoke"]
    resources = ["${module.vpclattice_services.services["payments"].attributes.arn}/*"]

    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.workload_billing.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "vpc-lattice-svcs:RequestHeader/x-caller-id"
      values   = ["$${aws:PrincipalTag/x509SAN/URI}"]
    }
  }
}

resource "aws_vpclattice_auth_policy" "payments" {
  depends_on = [time_sleep.role_propagation]

  resource_identifier = module.vpclattice_services.services["payments"].attributes.arn
  policy              = data.aws_iam_policy_document.payments_auth.json
}

# ========== MQTT BROKER (TCP) ==========

# ---------- BROKER VPC ----------
module "broker_vpc" {
  source  = "aws-ia/vpc/aws"
  version = "= 4.9.0"

  name       = "broker-vpc-${var.identifier}"
  cidr_block = "10.0.0.0/16"
  az_count   = 2

  subnets = {
    workload        = { netmask = 24 }
    endpoints       = { netmask = 28 }
    resourcegateway = { netmask = 24 }
  }
}

# Interface endpoints: ecr.api (registry login), ecr.dkr (image pull), and ssm and ssmmessages (SSM Agent and Session Manager).
# The S3 gateway endpoint serves the image layers and the Amazon Linux repositories.
module "broker_vpc_endpoints" {
  source = "../../../tf_modules/vpc_endpoints"

  identifier                 = "broker-${var.identifier}"
  vpc                        = module.broker_vpc
  interface_vpc_endpoints    = ["ecr.api", "ecr.dkr", "ssm", "ssmmessages"]
  private_dns                = true
  create_s3_gateway          = true
  workload_security_group_id = aws_security_group.broker_sg.id
}

# ---------- VPC RESOURCE (MQTT BROKER) ----------
resource "aws_vpclattice_resource_gateway" "resource_gateway" {
  name               = "resource-gateway-${var.identifier}"
  vpc_id             = module.broker_vpc.vpc_attributes.id
  subnet_ids         = values({ for k, v in module.broker_vpc.private_subnet_attributes_by_az : split("/", k)[1] => v.id if split("/", k)[0] == "resourcegateway" })
  ip_address_type    = "IPV4"
  security_group_ids = [aws_security_group.broker_resource_gateway_sg.id]
}

# Verifies domain_name, which covers mqtt.<domain_name> and any other resource configuration under it. The TXT record goes
# under the verified domain: _<token>.<domain_name>.
resource "aws_vpclattice_domain_verification" "domain" {
  domain_name = var.domain_name
}

resource "aws_route53_record" "domain_verification" {
  zone_id = var.public_hosted_zone_id
  name    = "${aws_vpclattice_domain_verification.domain.txt_record_name}.${var.domain_name}"
  type    = "TXT"
  ttl     = 300
  records = [aws_vpclattice_domain_verification.domain.txt_record_value]
}

resource "aws_vpclattice_resource_configuration" "mqtt" {
  name = "resource-config-mqtt-${var.identifier}"
  type = "SINGLE"

  resource_gateway_identifier = aws_vpclattice_resource_gateway.resource_gateway.id
  protocol                    = "TCP"
  port_ranges                 = ["8883"]
  custom_domain_name          = "mqtt.${var.domain_name}"
  domain_verification_id      = aws_vpclattice_domain_verification.domain.id

  resource_configuration_definition {
    dns_resource {
      domain_name     = aws_lb.broker.dns_name
      ip_address_type = "IPV4"
    }
  }

  depends_on = [aws_route53_record.domain_verification]
}

resource "aws_vpclattice_service_network_resource_association" "mqtt" {
  resource_configuration_identifier = aws_vpclattice_resource_configuration.mqtt.id
  service_network_identifier        = module.service_network.service_network.id
}

# ---------- SECURITY GROUPS ----------
resource "aws_security_group" "broker_resource_gateway_sg" {
  name        = "broker-vpc-resource-gateway-security-group-${var.identifier}"
  description = "Resource Gateway Security Group"
  vpc_id      = module.broker_vpc.vpc_attributes.id
}

resource "aws_vpc_security_group_egress_rule" "resource_gateway_to_nlb" {
  security_group_id = aws_security_group.broker_resource_gateway_sg.id

  from_port                    = 8883
  to_port                      = 8883
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.broker_nlb_sg.id
}

resource "aws_security_group" "broker_nlb_sg" {
  name        = "broker-vpc-nlb-security-group-${var.identifier}"
  description = "MQTT broker load balancer - MQTT over TLS from the resource gateway only"
  vpc_id      = module.broker_vpc.vpc_attributes.id
}

resource "aws_vpc_security_group_ingress_rule" "nlb_from_resource_gateway" {
  security_group_id = aws_security_group.broker_nlb_sg.id

  from_port                    = 8883
  to_port                      = 8883
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.broker_resource_gateway_sg.id
}

# MQTT and the health checks to the broker
resource "aws_vpc_security_group_egress_rule" "nlb_to_broker" {
  security_group_id = aws_security_group.broker_nlb_sg.id

  from_port                    = 1883
  to_port                      = 1883
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.broker_sg.id
}

resource "aws_security_group" "broker_sg" {
  name        = "broker-vpc-mqtt-broker-security-group-${var.identifier}"
  description = "MQTT broker - MQTT from the load balancer only"
  vpc_id      = module.broker_vpc.vpc_attributes.id
}

resource "aws_vpc_security_group_ingress_rule" "broker_from_nlb" {
  security_group_id = aws_security_group.broker_sg.id

  from_port                    = 1883
  to_port                      = 1883
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.broker_nlb_sg.id
}

# HTTPS to the interface endpoints (inside the VPC) and to Amazon S3 through the gateway endpoint
resource "aws_vpc_security_group_egress_rule" "broker_endpoints" {
  security_group_id = aws_security_group.broker_sg.id

  from_port   = 443
  to_port     = 443
  ip_protocol = "tcp"
  cidr_ipv4   = module.broker_vpc.vpc_attributes.cidr_block
}

data "aws_ec2_managed_prefix_list" "s3" {
  name = "com.amazonaws.${var.aws_region}.s3"
}

resource "aws_vpc_security_group_egress_rule" "broker_s3" {
  security_group_id = aws_security_group.broker_sg.id

  from_port      = 443
  to_port        = 443
  ip_protocol    = "tcp"
  prefix_list_id = data.aws_ec2_managed_prefix_list.s3.id
}

# ---------- BROKER IMAGE (ECR PULL THROUGH CACHE) ----------
# Eclipse Mosquitto image in Amazon ECR Public, pinned by tag and digest (Mosquitto 2.1 or later)
locals {
  broker_image = "public.ecr.aws/docker/library/eclipse-mosquitto:2.1.4-alpine@sha256:fa12172a051310efe5bcb7a6a11b77bd5faacb82cbacd7742aa758bf024fd8e4"
}

# Amazon ECR Public has no VPC endpoint, so the broker pulls the image from a pull through cache rule in the private registry.
# The repository is created here rather than on first pull, so terraform destroy removes the cached image too.
resource "aws_ecr_pull_through_cache_rule" "ecr_public" {
  ecr_repository_prefix = "${var.identifier}-ecr-public"
  upstream_registry_url = "public.ecr.aws"
}

resource "aws_ecr_repository" "broker" {
  #checkov:skip=CKV_AWS_51:Tag immutability would stop the pull through cache from refreshing the tag; the broker pulls by digest.
  #checkov:skip=CKV_AWS_136:Holds a public upstream image; AES256 encryption is enough and avoids a customer managed key.
  # <prefix>/<ECR Public repository>, without the tag and digest
  name                 = "${aws_ecr_pull_through_cache_rule.ecr_public.ecr_repository_prefix}/${split(":", split("@", trimprefix(local.broker_image, "public.ecr.aws/"))[0])[0]}"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }
}

# ---------- MQTT BROKER INSTANCE ----------
# Mosquitto on one EC2 instance, behind an internal NLB.
# MQTT over TLS ends at the load balancer, and continues as MQTT to the instance inside the broker VPC.
# The proxy checks the certificate against the Amazon root CAs.
data "aws_ssm_parameter" "al2023_arm64" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

resource "aws_instance" "broker" {
  ami                  = data.aws_ssm_parameter.al2023_arm64.insecure_value
  instance_type        = var.broker_instance_type
  subnet_id            = values({ for k, v in module.broker_vpc.private_subnet_attributes_by_az : split("/", k)[1] => v.id if split("/", k)[0] == "workload" })[0]
  iam_instance_profile = aws_iam_instance_profile.broker.name
  ebs_optimized        = true
  monitoring           = true

  vpc_security_group_ids = [aws_security_group.broker_sg.id]

  user_data_replace_on_change = true
  user_data = templatefile("${path.module}/../application/broker/user_data.sh.tpl", {
    region   = var.aws_region
    registry = split("/", aws_ecr_repository.broker.repository_url)[0]
    # The same image, from the cache: public.ecr.aws/<path> becomes <registry>/<prefix>/<path>
    image = replace(local.broker_image, "public.ecr.aws", "${split("/", aws_ecr_repository.broker.repository_url)[0]}/${aws_ecr_pull_through_cache_rule.ecr_public.ecr_repository_prefix}")
  })

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    encrypted   = true
    volume_type = "gp3"
  }

  tags = {
    Name = "mqtt-broker-${var.identifier}"
  }

  # User data pulls the image at first boot: the endpoints, the role permissions and the egress rules must exist first
  depends_on = [
    module.broker_vpc_endpoints,
    aws_ecr_repository.broker,
    aws_iam_role_policy.broker_image,
    aws_iam_role_policy_attachment.broker_ssm,
    aws_vpc_security_group_egress_rule.broker_endpoints,
    aws_vpc_security_group_egress_rule.broker_s3,
  ]
}

# 
resource "aws_lb" "broker" {
  # checkov:skip=CKV_AWS_91:Demo load balancer; the resource configuration's access log records every connection from the proxy
  # checkov:skip=CKV_AWS_150:Demo load balancer, deleted with the pattern
  name               = "nlb-mqtt-${var.identifier}"
  internal           = true
  load_balancer_type = "network"
  subnets            = values({ for k, v in module.broker_vpc.private_subnet_attributes_by_az : split("/", k)[1] => v.id if split("/", k)[0] == "workload" })
  security_groups    = [aws_security_group.broker_nlb_sg.id]

  # One broker instance, in one Availability Zone; the resource gateway connects from both
  enable_cross_zone_load_balancing = true
}

# ---------- NETWORK LOAD BALANCER ----------
resource "aws_lb_listener" "broker" {
  load_balancer_arn = aws_lb.broker.arn
  port              = 8883
  protocol          = "TLS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.broker.arn
  }
}

resource "aws_lb_target_group" "broker" {
  name        = "tg-mqtt-${var.identifier}"
  port        = 1883
  protocol    = "TCP"
  target_type = "instance"
  vpc_id      = module.broker_vpc.vpc_attributes.id

  # The broker sees the load balancer as the source, so its security group can reference the load balancer's
  preserve_client_ip = false

  health_check {
    protocol = "TCP"
  }
}

resource "aws_lb_target_group_attachment" "broker" {
  target_group_arn = aws_lb_target_group.broker.arn
  target_id        = aws_instance.broker.id
}
