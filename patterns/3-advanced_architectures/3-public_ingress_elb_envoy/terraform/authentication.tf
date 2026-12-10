/* Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
 SPDX-License-Identifier: MIT-0 */

# --- patterns/3-advanced_architectures/3-public_ingress_elb_envoy/terraform/authentication.tf ---

locals {
  # SPIFFE trust domain of the workloads that call the proxy with a client certificate
  spiffe_trust_domain = "example.org"

  # Test workloads. Each gets a client certificate with the SPIFFE ID spiffe://<spiffe_trust_domain>/<path>, and its own IAM role (IAM Roles Anywhere, below).
  # The services each workload can invoke are in the auth policies.
  workloads = {
    billing = {
      path        = "ns/prod/sa/billing"
      mqtt_access = true
    }
    reporting = {
      path        = "ns/prod/sa/reporting"
      mqtt_access = false
    }
  }

  # SPIFFE ID of each workload, and the SPIFFE IDs with MQTT access
  spiffe_ids      = { for name, w in local.workloads : name => "spiffe://${local.spiffe_trust_domain}/${w.path}" }
  mqtt_spiffe_ids = [for name, w in local.workloads : local.spiffe_ids[name] if w.mqtt_access]
}

# ---------- TEST CERTIFICATE AUTHORITY (SPIFFE) ----------
# A local CA that issues X.509 SVIDs to the test workloads. Its keys are in the Terraform state: test use only.
# In production the bundle comes from your SPIFFE issuer (for example SPIRE), and the workloads get their SVIDs from it.
resource "tls_private_key" "spiffe_ca" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_self_signed_cert" "spiffe_ca" {
  private_key_pem       = tls_private_key.spiffe_ca.private_key_pem
  is_ca_certificate     = true
  validity_period_hours = 720
  allowed_uses          = ["cert_signing", "crl_signing"]

  subject {
    common_name  = "SPIFFE test CA ${local.spiffe_trust_domain}"
    organization = var.identifier
  }
}

# Workload "billing": orders, payments and MQTT
resource "tls_private_key" "billing" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_cert_request" "billing" {
  private_key_pem = tls_private_key.billing.private_key_pem
  uris            = [local.spiffe_ids["billing"]]
}

resource "tls_locally_signed_cert" "billing" {
  cert_request_pem      = tls_cert_request.billing.cert_request_pem
  ca_private_key_pem    = tls_private_key.spiffe_ca.private_key_pem
  ca_cert_pem           = tls_self_signed_cert.spiffe_ca.cert_pem
  validity_period_hours = 24
  allowed_uses          = ["digital_signature", "client_auth"]
}

# Workload "reporting": orders only. The payments auth policy and the MQTT listener reject it.
resource "tls_private_key" "reporting" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_cert_request" "reporting" {
  private_key_pem = tls_private_key.reporting.private_key_pem
  uris            = [local.spiffe_ids["reporting"]]
}

resource "tls_locally_signed_cert" "reporting" {
  cert_request_pem      = tls_cert_request.reporting.cert_request_pem
  ca_private_key_pem    = tls_private_key.spiffe_ca.private_key_pem
  ca_cert_pem           = tls_self_signed_cert.spiffe_ca.cert_pem
  validity_period_hours = 24
  allowed_uses          = ["digital_signature", "client_auth"]
}

# ---------- WORKLOAD AWS CREDENTIALS (IAM ROLES ANYWHERE) ----------
# Workloads exchange their SPIFFE certificate for temporary credentials of their own IAM role (below), and sign their requests to VPC Lattice themselves.
# The trust anchor is the same CA the proxy trusts for mutual TLS.
resource "aws_rolesanywhere_trust_anchor" "spiffe" {
  name    = "spiffe-${var.identifier}"
  enabled = true

  source {
    source_type = "CERTIFICATE_BUNDLE"
    source_data {
      x509_certificate_data = tls_self_signed_cert.spiffe_ca.cert_pem
    }
  }
}

resource "aws_rolesanywhere_profile" "workloads" {
  name      = "workloads-${var.identifier}"
  enabled   = true
  role_arns = [aws_iam_role.workload_billing.arn, aws_iam_role.workload_reporting.arn]
}

# Each workload gets credentials for its own role from its SPIFFE certificate.
# The trust policy accepts only certificates from the trust anchor whose URI SAN is that workload's SPIFFE ID.
# Each role can invoke any VPC Lattice service; the service network and the services' auth policies grant the access.

# billing: orders and payments
data "aws_iam_policy_document" "workload_billing_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"]

    principals {
      type        = "Service"
      identifiers = ["rolesanywhere.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_rolesanywhere_trust_anchor.spiffe.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:PrincipalTag/x509SAN/URI"
      values   = [local.spiffe_ids["billing"]]
    }
  }
}

resource "aws_iam_role" "workload_billing" {
  name               = "workload-billing-${var.identifier}"
  description        = "IAM Roles Anywhere role of ${local.spiffe_ids["billing"]}"
  assume_role_policy = data.aws_iam_policy_document.workload_billing_assume_role.json
}

data "aws_iam_policy_document" "workload_billing_invoke" {
  statement {
    effect    = "Allow"
    actions   = ["vpc-lattice-svcs:Invoke"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "workload_billing_invoke" {
  name   = "invoke-vpc-lattice"
  role   = aws_iam_role.workload_billing.id
  policy = data.aws_iam_policy_document.workload_billing_invoke.json
}

# reporting: orders only
data "aws_iam_policy_document" "workload_reporting_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession", "sts:SetSourceIdentity"]

    principals {
      type        = "Service"
      identifiers = ["rolesanywhere.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_rolesanywhere_trust_anchor.spiffe.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:PrincipalTag/x509SAN/URI"
      values   = [local.spiffe_ids["reporting"]]
    }
  }
}

resource "aws_iam_role" "workload_reporting" {
  name               = "workload-reporting-${var.identifier}"
  description        = "IAM Roles Anywhere role of ${local.spiffe_ids["reporting"]}"
  assume_role_policy = data.aws_iam_policy_document.workload_reporting_assume_role.json
}

data "aws_iam_policy_document" "workload_reporting_invoke" {
  statement {
    effect    = "Allow"
    actions   = ["vpc-lattice-svcs:Invoke"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "workload_reporting_invoke" {
  name   = "invoke-vpc-lattice"
  role   = aws_iam_role.workload_reporting.id
  policy = data.aws_iam_policy_document.workload_reporting_invoke.json
}

# ---------- USER IDENTITY (AMAZON COGNITO) ----------
# Users sign in to this pool. They send its access token in x-user-token, which the proxy validates with the pool's JWKS,
# and exchange its ID token for AWS credentials of their own (identity pool, below) to sign the request.
resource "aws_cognito_user_pool" "users" {
  name = "user-pool-${var.identifier}"

  admin_create_user_config {
    allow_admin_create_user_only = true
  }

  password_policy {
    minimum_length    = 12
    require_lowercase = true
    require_uppercase = true
    require_numbers   = true
    require_symbols   = true
  }
}

resource "aws_cognito_user_pool_client" "cli" {
  name            = "cli-client-${var.identifier}"
  user_pool_id    = aws_cognito_user_pool.users.id
  generate_secret = false

  explicit_auth_flows = ["ALLOW_USER_PASSWORD_AUTH", "ALLOW_REFRESH_TOKEN_AUTH"]
}

# ---------- USER AWS CREDENTIALS (AMAZON COGNITO IDENTITY POOL) ----------
# Users exchange their ID token for temporary credentials of the users role (below), and sign their requests to VPC Lattice themselves.
# Authenticated identities only, enhanced (simplified) flow only, and a server-side check that the token has not been revoked.
resource "aws_cognito_identity_pool" "users" {
  identity_pool_name               = "users-${var.identifier}"
  allow_unauthenticated_identities = false
  allow_classic_flow               = false

  cognito_identity_providers {
    client_id               = aws_cognito_user_pool_client.cli.id
    provider_name           = aws_cognito_user_pool.users.endpoint
    server_side_token_check = true
  }
}

# Attributes for access control: the session carries the user's sub claim as the principal tag sub.
# The auth policy compares it with x-caller-id, which the proxy takes from the access token.
resource "aws_cognito_identity_pool_provider_principal_tag" "users" {
  identity_pool_id       = aws_cognito_identity_pool.users.id
  identity_provider_name = aws_cognito_user_pool.users.endpoint
  use_defaults           = false
  principal_tags = {
    sub = "sub"
  }
}

resource "aws_cognito_identity_pool_roles_attachment" "users" {
  identity_pool_id = aws_cognito_identity_pool.users.id
  roles = {
    authenticated = aws_iam_role.users.arn
  }
}

# Every signed-in user gets credentials for this role, in a session tagged with the user's sub.
# Only this identity pool's authenticated identities can assume it.
data "aws_iam_policy_document" "users_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity", "sts:TagSession"]

    principals {
      type        = "Federated"
      identifiers = ["cognito-identity.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "cognito-identity.amazonaws.com:aud"
      values   = [aws_cognito_identity_pool.users.id]
    }

    condition {
      test     = "ForAnyValue:StringLike"
      variable = "cognito-identity.amazonaws.com:amr"
      values   = ["authenticated"]
    }
  }
}

resource "aws_iam_role" "users" {
  name               = "users-${var.identifier}"
  description        = "Amazon Cognito identity pool role of the signed-in users"
  assume_role_policy = data.aws_iam_policy_document.users_assume_role.json
}

data "aws_iam_policy_document" "users_invoke" {
  statement {
    effect    = "Allow"
    actions   = ["vpc-lattice-svcs:Invoke"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "users_invoke" {
  name   = "invoke-vpc-lattice"
  role   = aws_iam_role.users.id
  policy = data.aws_iam_policy_document.users_invoke.json
}
