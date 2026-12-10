/* Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
 SPDX-License-Identifier: MIT-0 */

# --- patterns/3-advanced_architectures/3-public_ingress_elb_envoy/terraform/providers.tf ---

terraform {
  required_version = ">= 1.3.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.75.0"
    }
    awscc = {
      source  = "hashicorp/awscc"
      version = ">= 1.112.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = ">= 2.8.1"
    }
    http = {
      source  = "hashicorp/http"
      version = ">= 3.6.3"
    }
    tls = {
      source  = "hashicorp/tls"
      version = ">= 4.4.2"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.14.2"
    }
  }
}

# Provider definitions
provider "aws" {
  region = var.aws_region
}

provider "awscc" {
  region = var.aws_region
}
