# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Custom resource that returns the TXT record of a VPC Lattice domain verification (broker.yaml).

AWS::VpcLattice::DomainVerification returns TxtMethodConfig as one object, and Fn::GetAtt can't read its name and
value. This function reads them with GetDomainVerification, as TxtRecordName and TxtRecordValue. Delete does nothing:
the stack deletes the domain verification.
"""

import json
import urllib.request

import boto3

lattice = boto3.client("vpc-lattice")


def handler(event, context):
    properties = event["ResourceProperties"]
    physical_id = event.get("PhysicalResourceId") or f"{properties['DomainVerificationId']}/txt-record"
    status, reason, data = "SUCCESS", "Nothing to do", {}
    try:
        if event["RequestType"] in ("Create", "Update"):
            txt = lattice.get_domain_verification(domainVerificationIdentifier=properties["DomainVerificationId"])["txtMethodConfig"]
            data = {"TxtRecordName": txt["name"], "TxtRecordValue": txt["value"]}
            reason = f"TXT record {txt['name']}"
    except Exception as error:  # Any failure goes back to CloudFormation, which rolls the stack back
        status, reason = "FAILED", str(error)
    print(json.dumps({"RequestType": event["RequestType"], "Status": status, "Reason": reason}))
    respond(event, status, reason, physical_id, data)


def respond(event, status, reason, physical_id, data):
    body = json.dumps({
        "Status": status,
        "Reason": reason[:3500],
        "PhysicalResourceId": physical_id,
        "StackId": event["StackId"],
        "RequestId": event["RequestId"],
        "LogicalResourceId": event["LogicalResourceId"],
        "Data": data,
    }).encode()
    request = urllib.request.Request(event["ResponseURL"], data=body, method="PUT", headers={"Content-Type": ""})
    with urllib.request.urlopen(request, timeout=30):  # nosec B310: the pre-signed URL CloudFormation sent
        pass
