/* Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
 SPDX-License-Identifier: MIT-0 */

# --- patterns/3-advanced_architectures/3-public_ingress_elb_envoy/terraform/variables.tf ---

variable "identifier" {
  type        = string
  description = "Project identifier. It is part of the proxy name, which ELB for Envoy limits to 32 characters."

  default = "public-ingress"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{0,18}[a-z0-9]$", var.identifier))
    error_message = "Use 2 to 20 lowercase letters, digits or hyphens, not starting or ending with a hyphen."
  }
}

variable "aws_region" {
  type        = string
  description = "AWS Region to use in the example. It must be one where Elastic Load Balancing for Envoy is available."

  default = "eu-west-1"
}

variable "public_hosted_zone_id" {
  type        = string
  description = "ID of an existing Amazon Route 53 public hosted zone in this account that contains `domain_name` (for example, Z0123456789ABCDEFGHIJ). The pattern adds the public wildcard record for `domain_name` and the TXT record that verifies `domain_name` in VPC Lattice to it."

  validation {
    condition     = can(regex("^Z[A-Z0-9]+$", var.public_hosted_zone_id))
    error_message = "public_hosted_zone_id must be a Route 53 hosted zone ID, such as Z0123456789ABCDEFGHIJ (without the /hostedzone/ prefix)."
  }
}

variable "domain_name" {
  type        = string
  description = "Domain in the `public_hosted_zone_id` zone that the pattern serves (for example, edge.example.com). Clients reach orders.<domain_name>, payments.<domain_name> and mqtt.<domain_name>."
}

variable "certificate_arn" {
  type        = string
  description = "ARN of an issued ACM certificate in `aws_region` that covers `*.<domain_name>` (a wildcard certificate). The proxy listeners and the custom domain names of both VPC Lattice services use it."

  validation {
    condition     = can(regex("^arn:aws[a-z-]*:acm:[a-z0-9-]+:[0-9]{12}:certificate/[0-9a-f-]+$", var.certificate_arn))
    error_message = "Use the ARN of an ACM certificate (arn:aws:acm:<region>:<account>:certificate/<id>)."
  }
}

variable "proxy_arn" {
  type        = string
  description = "ARN of the ELB for Envoy proxy. deploy.sh creates the proxy with the AWS CLI and sets this in proxy.auto.tfvars; leave it unset."

  default = null
}

variable "client_cidr_blocks" {
  type        = list(string)
  description = "IPv4 ranges allowed to reach the proxy listeners (HTTPS and MQTT)."

  default = ["0.0.0.0/0"]
}

variable "broker_instance_type" {
  type        = string
  description = "EC2 instance type of the MQTT broker (Arm64, Graviton)."

  default = "t4g.micro"
}
