#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Destroys the pattern, in the reverse order of deploy.sh:
# 1. terraform destroy of the certificate association and the public wildcard record.
# 2. Delete the proxy named in proxy.auto.tfvars with the AWS CLI (its network interfaces are in the ingress VPC subnets and security group), and the file.
# 3. terraform destroy: everything else.
# Arguments are passed to terraform destroy (for example -var-file=...).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

# The proxy ARN comes from proxy.auto.tfvars, so this works after a failed deploy or destroy too
ARN=$(sed -n 's/^proxy_arn = "\(.*\)"$/\1/p' proxy.auto.tfvars 2> /dev/null || true)
REGION=$(echo "${ARN}" | cut -s -d: -f4)
STATUS=missing
if [ -n "${ARN}" ]; then
  STATUS=$(aws elb-proxy get-proxy --region "${REGION}" --proxy-identifier "${ARN}" --query status.code --output text 2> /dev/null || echo missing)
fi
# Without a live proxy the data source read would fail the plan
case "${STATUS}" in missing | deleted | delete-in-progress) rm -f proxy.auto.tfvars ;; esac

terraform init

echo "Step 1: Certificate association and public wildcard record"
terraform destroy -auto-approve -target=awscc_elasticloadbalancingproxy_certificate_association.certificate_association -target=aws_route53_record.public_wildcard "$@"

case "${STATUS}" in
  missing | deleted) echo "Step 2: No proxy to delete" ;;
  *)
    echo "Step 2: Proxy ${ARN}"
    if [ "${STATUS}" != "delete-in-progress" ]; then
      aws elb-proxy delete-proxy --region "${REGION}" --proxy-identifier "${ARN}" > /dev/null
    fi
    aws elb-proxy wait proxy-deleted --region "${REGION}" --proxy-identifier "${ARN}"
    ;;
esac

rm -f proxy.auto.tfvars

echo "Step 3: Everything else"
terraform destroy -auto-approve "$@"

echo "Destroy completed."
