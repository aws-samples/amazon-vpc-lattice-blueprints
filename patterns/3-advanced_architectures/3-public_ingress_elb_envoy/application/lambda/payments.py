# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""payments: the payment is charged to the IAM role that signed the request, never to a header.

That role is the workload's own: it signs with IAM Roles Anywhere credentials for its SPIFFE certificate, and the payments
auth policy allows only that role, with x-caller-id matching the certificate's SPIFFE ID.
Nothing is stored: a new payment is returned, not saved.
"""
import uuid

from common import body, now, principal, respond


APPROVAL_LIMIT = 500


def lambda_handler(event, context):
    signer = principal(event)
    # arn:aws:sts::<account>:assumed-role/<role>/<session> -> <role>
    account = signer.split('/')[1] if ':assumed-role/' in signer else signer

    if event.get('method') == 'POST':
        try:
            request = body(event)
            amount, currency = float(request['amount']), str(request.get('currency', 'EUR')).upper()
        except (ValueError, KeyError, TypeError):
            return respond(event, 400, {'error': 'Send JSON with "amount" and, optionally, "currency"'})
        status = 'AUTHORIZED' if amount <= APPROVAL_LIMIT else 'REVIEW_REQUIRED'
        payment = {'payment_id': 'pay-' + uuid.uuid4().hex[:12], 'amount': amount, 'currency': currency,
                   'charged_to': account, 'status': status, 'created_at': now()}
        return respond(event, 201 if status == 'AUTHORIZED' else 202, {'service': 'payments', 'payment': payment})

    if event.get('method') == 'GET':
        summary = {'charged_to': account, 'approval_limit': APPROVAL_LIMIT, 'currency': 'EUR'}
        return respond(event, 200, {'service': 'payments', 'account': summary})

    return respond(event, 405, {'error': 'Use GET for the account summary or POST to make a payment'})
