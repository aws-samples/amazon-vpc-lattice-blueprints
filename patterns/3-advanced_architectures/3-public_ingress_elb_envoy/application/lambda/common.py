# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Helpers shared by the orders and payments functions: request identity, JSON body, and a response that echoes the request."""
import base64
import json
import re
from datetime import datetime, timezone

def header(headers, name):
    # VPC Lattice (event structure V2) sends each header as a list of values
    value = headers.get(name)
    return value[0] if isinstance(value, list) and value else value

# The service echoes the request back without the credentials in it: the session token, a user's access token (a JWT) and
# the SigV4 access key ID and signature
def redact(name, value):
    if name == 'x-amz-security-token' or (name == 'x-user-token' and re.fullmatch(r'[\w-]+\.[\w-]+\.[\w-]+', value)):
        return '<redacted>'
    if name == 'authorization':
        return re.sub(r'Signature=[0-9a-f]+', 'Signature=<redacted>', re.sub(r'Credential=[^/]+', 'Credential=<access key ID>', value))
    return value

def headers_of(event):
    return {k.lower(): v for k, v in (event.get('headers') or {}).items()}

def received(event):
    # The request as it reached the service, after the proxy and VPC Lattice. VPC Lattice checks the SigV4 signature and
    # removes the signature headers; what it passes on instead is the request context: the identity it authenticated
    # (principal, session, and the certificate fields for IAM Roles Anywhere credentials) and the VPC the request came from.
    raw = event.get('body') or ''
    if event.get('isBase64Encoded'):
        raw = base64.b64decode(raw).decode(errors='replace')
    return {
        'method': event.get('method'),
        'path': event.get('path'),
        'headers': {k: redact(k, ', '.join(v) if isinstance(v, list) else v) for k, v in sorted(headers_of(event).items())},
        'body': raw,
        'requestContext': event.get('requestContext') or {},
    }

def caller_id(event):
    # The caller the proxy authenticated: a workload's SPIFFE ID or a user's sub
    return header(headers_of(event), 'x-caller-id')

def principal(event):
    # The IAM principal VPC Lattice authenticated from the signature
    return ((event.get('requestContext') or {}).get('identity') or {}).get('principal') or ''

def body(event):
    raw = event.get('body') or ''
    if event.get('isBase64Encoded'):
        raw = base64.b64decode(raw).decode()
    return json.loads(raw) if raw else {}

def respond(event, status, payload):
    # The answer, followed by the request as the service received it
    return {
        'statusCode': status,
        'headers': {'Content-Type': 'application/json'},
        'body': json.dumps({**payload, 'request': received(event)}, indent=2) + '\n',
    }

def now():
    return datetime.now(timezone.utc).isoformat(timespec='seconds')
