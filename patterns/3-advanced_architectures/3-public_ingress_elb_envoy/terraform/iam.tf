/* Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
 SPDX-License-Identifier: MIT-0 */

# --- patterns/3-advanced_architectures/3-public_ingress_elb_envoy/terraform/iam.tf ---

# ---------- LAMBDA FUNCTIONS (backends.tf: aws_lambda_function.orders, aws_lambda_function.payments) ----------
# One execution role for both functions: CloudWatch Logs only
resource "aws_iam_role" "lambda_role" {
  name               = "provider-function-role-${var.identifier}"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role_policy.json
}

data "aws_iam_policy_document" "lambda_assume_role_policy" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy_attachment" "lambda_basic_execution" {
  role       = aws_iam_role.lambda_role.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# ---------- MQTT BROKER (backends.tf: aws_instance.broker) ----------
# Instance role: pulls the broker image from the ECR pull through cache, and Session Manager for troubleshooting
data "aws_iam_policy_document" "broker_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "broker" {
  name               = "mqtt-broker-role-${var.identifier}"
  assume_role_policy = data.aws_iam_policy_document.broker_assume_role.json
}

# Session Manager access to the instance, for troubleshooting
resource "aws_iam_role_policy_attachment" "broker_ssm" {
  role       = aws_iam_role.broker.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Pull from the cached repository. BatchImportUpstreamImage lets the first pull fetch the image from ECR Public.
data "aws_iam_policy_document" "broker_image" {
  statement {
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    effect    = "Allow"
    actions   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchImportUpstreamImage"]
    resources = [aws_ecr_repository.broker.arn]
  }
}

resource "aws_iam_role_policy" "broker_image" {
  name   = "pull-broker-image"
  role   = aws_iam_role.broker.id
  policy = data.aws_iam_policy_document.broker_image.json
}

resource "aws_iam_instance_profile" "broker" {
  name = "mqtt-broker-profile-${var.identifier}"
  role = aws_iam_role.broker.name
}

# ---------- PROXY (proxy.tf: ELB for Envoy proxy) ----------
# The proxy uses this role to publish its logs only. It never signs: users and workloads sign their own requests, and no
# auth policy allows this role.
data "aws_iam_policy_document" "proxy_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["elasticloadbalancing.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "proxy" {
  name               = "proxy-role-${var.identifier}"
  assume_role_policy = data.aws_iam_policy_document.proxy_assume_role.json
}

data "aws_iam_policy_document" "proxy_logs" {
  statement {
    effect    = "Allow"
    actions   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
    resources = [aws_cloudwatch_log_group.proxy.arn, "${aws_cloudwatch_log_group.proxy.arn}:log-stream:*"]
  }
}

resource "aws_iam_role_policy" "proxy_logs" {
  name   = "publish-envoy-logs"
  role   = aws_iam_role.proxy.id
  policy = data.aws_iam_policy_document.proxy_logs.json
}
