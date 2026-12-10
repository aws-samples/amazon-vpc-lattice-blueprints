/* Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
 SPDX-License-Identifier: MIT-0 */

# --- patterns/3-advanced_architectures/3-public_ingress_elb_envoy/terraform/data.tf ---

data "aws_caller_identity" "current" {}

# ---------- IAM PROPAGATION WAITS ----------
# A new IAM role takes a few seconds to become visible to other AWS services. VPC Lattice validates every principal
# in an auth policy when the policy is written, so an auth policy created right after its roles fails with
# "ValidationException: Policy principal is not found". Terraform already orders the resources correctly; the problem
# is IAM's eventual consistency, so depends_on alone does not help. The wait delays the auth policies (backends.tf)
# until the roles they name have propagated. The trigger restarts the wait whenever a role is replaced.

# Both auth policies: the users role and the workload roles.
resource "time_sleep" "role_propagation" {
  create_duration = "30s"

  triggers = {
    roles = join(",", [aws_iam_role.users.arn, aws_iam_role.workload_billing.arn, aws_iam_role.workload_reporting.arn])
  }
}
