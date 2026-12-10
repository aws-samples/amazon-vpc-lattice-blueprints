# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""orders: the order belongs to the caller the proxy identified (a workload's SPIFFE ID or a user's sub).

Every caller signs its own request: a workload with its IAM Roles Anywhere role, a user with the identity pool role. The
auth policy ties x-caller-id to the signer's session (the certificate's SPIFFE ID, or the user's sub), so x-caller-id is
the owner.
Nothing is stored: a new order is returned, not saved.
"""
import uuid

from common import body, caller_id, now, respond


def lambda_handler(event, context):
    owner = caller_id(event)

    if event.get('method') == 'POST':
        try:
            request = body(event)
            item, quantity = str(request['item']), int(request.get('quantity', 1))
        except (ValueError, KeyError, TypeError):
            return respond(event, 400, {'error': 'Send JSON with "item" and, optionally, "quantity"'})
        order = {'order_id': str(uuid.uuid4()), 'item': item, 'quantity': quantity, 'owner': owner,
                 'status': 'PLACED', 'created_at': now()}
        return respond(event, 201, {'service': 'orders', 'order': order})

    if event.get('method') == 'GET':
        orders = [
            {'order_id': 'ord-1001', 'item': 'sensor-kit', 'quantity': 2, 'owner': owner, 'status': 'SHIPPED'},
            {'order_id': 'ord-1002', 'item': 'gateway', 'quantity': 1, 'owner': owner, 'status': 'PROCESSING'},
        ]
        return respond(event, 200, {'service': 'orders', 'orders': orders})

    return respond(event, 405, {'error': 'Use GET to list orders or POST to place one'})
