"""Local development grants, never payments. Studio is the durable balance authority."""
from __future__ import annotations

import hashlib
import json
import os
import re
from decimal import Decimal
from uuid import uuid4

from .creditService import MONEY_FIELDS, number, validate_balance
from .studioSettlementClient import SettlementError
from .usageMeter import decimal_string, timestamp


def topup_amount(value: str) -> Decimal:
    if not isinstance(value, str) or not re.fullmatch(r'[0-9]{1,4}(?:\.[0-9]{1,2})?', value):
        raise ValueError('Enter a positive amount with at most two decimal places')
    amount = number(value)
    if not Decimal('0.01') <= amount <= Decimal('1000'):
        raise ValueError('Test credit amount must be between 0.01 and 1000')
    return amount


def build_topup(balance: dict | None, amount: Decimal, operation: str) -> dict:
    if balance is None:
        old = {**{key: '0.000000000000' for key in MONEY_FIELDS}, 'currency': 'USD',
               'revision': 0, 'total_sessions': 0, 'last_settled_at': None}
    else:
        old = validate_balance(balance)
    new = {**old, 'total_credits_added': decimal_string(number(old['total_credits_added']) + amount),
           'available_credits': decimal_string(number(old['available_credits']) + amount),
           'revision': old['revision'] + 1, 'last_settlement_key': operation}
    validate_balance(new)
    return {'schema_version': 1, 'operation_key': operation,
            'expected_revisions': {'sermo_credit_balance': old['revision']},
            'records': {'sermo_credit_balance': new}}


class TestCreditTopUp:
    def __init__(self, credits):
        self.credits = credits
        self.root = credits.meter.journal_dir / '_testCreditTopUps'

    def _directory(self, owner):
        return self.root / self.credits.meter.owner_key(owner)

    def _write(self, path, entry):
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        temp = path.with_name('.' + uuid4().hex + '.tmp')
        try:
            with temp.open('x', encoding='utf-8') as stream:
                json.dump(entry, stream, allow_nan=False)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)

    def pending(self, owner):
        for path in self._directory(owner).glob('*.json'):
            entry = json.loads(path.read_text(encoding='utf-8'))
            if entry['state'] != 'stored':
                return {'request_id': entry['request_id'], 'amount': format(number(entry['amount']), '.2f')}
        return None

    async def add(self, owner, token, amount_text, request_id):
        amount = topup_amount(amount_text)
        if not re.fullmatch(r'[a-f0-9]{32}', request_id):
            raise ValueError('Invalid credit request identifier')
        if ':' not in owner:
            raise SettlementError('Verified Studio speaker required', 403)
        amount_string = decimal_string(amount)
        async with self.credits.lock:
            path = self._directory(owner) / (request_id + '.json')
            if path.exists():
                entry = json.loads(path.read_text(encoding='utf-8'))
                if entry['amount'] != amount_string:
                    raise SettlementError('Credit request amount cannot change', 409)
                if entry['state'] == 'stored':
                    return {'status': 'duplicate'}
            else:
                if self.pending(owner):
                    raise SettlementError('Retry the outstanding test credit request first', 409)
                if owner in self.credits.reserved or any(e['owner_key'] == self.credits.meter.owner_key(owner) and e['state'] != 'stored' for e in self.credits._entries()):
                    raise SettlementError('Stop recording and settle outstanding usage before adding credits', 409)
                balance = await self.credits.client.find_balance(token)
                operation = 'tc:' + hashlib.sha256((self.credits.meter.owner_key(owner) + ':' + request_id).encode()).hexdigest()
                entry = {'state': 'prepared', 'request_id': request_id, 'amount': amount_string,
                         'request': build_topup(balance, amount, operation)}
                self._write(path, entry)
            receipt = await self.credits.client.add_test_credits(token, entry['request'])
            entry.update(state='stored', receipt=receipt, acknowledged_at=timestamp())
            self._write(path, entry)
            return {'status': receipt['status']}
