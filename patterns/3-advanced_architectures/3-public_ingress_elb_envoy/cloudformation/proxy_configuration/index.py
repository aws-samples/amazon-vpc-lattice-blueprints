# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Custom resource that loads the Envoy configuration into the ELB for Envoy proxy (proxy.yaml).

The proxy is created with a bootstrap configuration: a listener can only name the ACM certificate once the certificate
association is active, and the association needs the proxy first. This function runs after both. It waits for the
association, loads the configuration from Amazon S3 and waits until the proxy has validated and propagated it.

Create and Update load the configuration only if it differs from the one the proxy runs, so a rollback loads the
previous configuration again. Delete does nothing: the stack deletes the proxy.
"""

import hashlib
import json
import time
import urllib.request

import boto3

POLL_SECONDS = 10

s3 = boto3.client("s3")
elb_proxy = boto3.client("elb-proxy")


def handler(event, context):
    properties = event["ResourceProperties"]
    physical_id = event.get("PhysicalResourceId") or f"{properties['ProxyArn']}/configuration"
    status, reason = "SUCCESS", "Nothing to do"
    try:
        if event["RequestType"] in ("Create", "Update"):
            reason = configure(properties, deadline=time.time() + context.get_remaining_time_in_millis() / 1000 - 30)
    except Exception as error:  # Any failure goes back to CloudFormation, which rolls the stack back
        status, reason = "FAILED", str(error)
    print(json.dumps({"RequestType": event["RequestType"], "Status": status, "Reason": reason}))
    respond(event, status, reason, physical_id)


def configure(properties, deadline):
    proxy, certificate = properties["ProxyArn"], properties["CertificateArn"]
    configuration = s3.get_object(Bucket=properties["ConfigurationBucket"], Key=properties["ConfigurationKey"])["Body"].read()

    wait(deadline, "the certificate association", lambda: association_active(proxy, certificate))

    live_hash = elb_proxy.get_proxy(proxyIdentifier=proxy).get("configurationMetadata", {}).get("configFileHash")
    if live_hash == hashlib.sha256(configuration).hexdigest():
        return "The proxy already runs this configuration"

    update_id = elb_proxy.update_proxy_configuration(
        proxyIdentifier=proxy, configurationFile={"configurationBytes": configuration}
    )["updateId"]
    wait(deadline, f"proxy update {update_id}", lambda: update_complete(proxy, update_id))
    return f"Configuration loaded (update {update_id})"


def association_active(proxy, certificate):
    kwargs = {"proxyIdentifier": proxy}
    while True:
        page = elb_proxy.list_certificate_associations(**kwargs)
        for item in page.get("items", []):
            if item["certificateArn"] == certificate:
                code = item["status"]["code"]
                if code == "active":
                    return True
                if code != "associate-in-progress":
                    raise RuntimeError(f"Certificate association is {code}: {item['status'].get('reasons')}")
                return False
        if not page.get("nextToken"):
            return False
        kwargs["nextToken"] = page["nextToken"]


def update_complete(proxy, update_id):
    state = elb_proxy.get_proxy_update(proxyIdentifier=proxy, updateIdentifier=update_id)["state"]
    validation, propagation = state["validationStatus"], state["propagationStatus"]
    if validation == "valid" and propagation == "complete":
        return True
    if validation == "invalid" or propagation in ("skipped", "failed", "cancelled"):
        raise RuntimeError(f"Proxy update {update_id} is {validation}/{propagation}: {'; '.join(state.get('reasons', []))}")
    return False


def wait(deadline, what, done):
    while time.time() < deadline:
        if done():
            return
        time.sleep(POLL_SECONDS)
    raise TimeoutError(f"Timed out waiting for {what}")


def respond(event, status, reason, physical_id):
    body = json.dumps({
        "Status": status,
        "Reason": reason[:3500],
        "PhysicalResourceId": physical_id,
        "StackId": event["StackId"],
        "RequestId": event["RequestId"],
        "LogicalResourceId": event["LogicalResourceId"],
    }).encode()
    request = urllib.request.Request(event["ResponseURL"], data=body, method="PUT", headers={"Content-Type": ""})
    with urllib.request.urlopen(request, timeout=30):  # nosec B310: the pre-signed URL CloudFormation sent
        pass
