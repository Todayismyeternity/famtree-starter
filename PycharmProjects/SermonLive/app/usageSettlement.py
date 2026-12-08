"""Local durable intent/outbox for microphone session settlement.

No historical automatic backfill. A prepared request is never regenerated after
an ambiguous response. Unconfirmed CAS conflicts block another session until reconciled.
"""
from __future__ import annotations

import asyncio
import json
import logging
import os
from pathlib import Path
from uuid import uuid4
from decimal import Decimal
from copy import deepcopy

from .creditService import build_settlement, number, validate_balance
from .studioSettlementClient import SettlementError
from .usageMeter import timestamp
from .testCreditTopUp import TestCreditTopUp

logger = logging.getLogger('uvicorn.error')


class UsageSettlement:
    def __init__(self, meter, client, model, rate):
        self.meter, self.client, self.model, self.rate = meter, client, model, rate
        self.directory = meter.journal_dir / '_creditSettlement'
        self.lock = asyncio.Lock()
        self.reserved = set()
        self.active = set()
        self.balances = {}
        self.translation_reservations = {}

    def _write(self, entry):
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        path = self.directory / (entry['session_key'] + '.json')
        temp = path.with_name('.' + uuid4().hex + '.tmp')
        try:
            with temp.open('x', encoding='utf-8') as f:
                json.dump(entry, f, ensure_ascii=False, allow_nan=False)
                f.flush()
                os.fsync(f.fileno())
            os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)

    def _entries(self):
        return [json.loads(p.read_text(encoding='utf-8')) for p in self.directory.glob('*.json')]

    async def balance(self, token):
        return validate_balance(await self.client.balance(token))

    async def authorize(self, owner, token, channel_id):
        async with self.lock:
            parent_ref = self.meter.recording_ref(channel_id)
            if not parent_ref:
                raise ValueError('A saved Studio recording is required')
            if owner in self.reserved or any(e['owner_key'] == self.meter.owner_key(owner) and e['state'] != 'stored' for e in self._entries()):
                raise ValueError('A previous recording is active or awaiting credit settlement')
            if TestCreditTopUp(self).pending(owner):
                raise ValueError('An outstanding test credit request must be confirmed first')
            balance = validate_balance(await self.client.server_balance(parent_ref))
            if number(balance['available_credits']) < 30 * self.rate:
                raise ValueError('At least 30 minutes of credits are required to start recording')
            self.reserved.add(owner)
            return balance

    async def begin(self, owner, token, session_id, balance):
        async with self.lock:
            row = self.meter.sessions[session_id]
            if session_id in self.meter.pending:
                raise ValueError('Usage checkpoint unavailable')
            entry = {'session_key': session_id, 'owner_key': row['owner_key'], 'period': row['period'],
                     'parent_record_ref': row['channel_record_ref'], 'installation_scope': self.meter.installation_scope, 'balance': balance, 'state': 'active'}
            self._write(entry)
            self.active.add(session_id)
            self.balances[session_id] = balance

    def release(self, owner, session_id):
        self.reserved.discard(owner)
        self.active.discard(session_id)
        self.balances.pop(session_id, None)
        self.translation_reservations.pop(session_id, None)

    def should_stop(self, session_id, balance, unflushed_bytes, next_bytes, unfinished_turns):
        row = self.meter.sessions[session_id]
        local = Decimal(row['audio_bytes'] + unflushed_bytes + next_bytes) / 48000
        reported = number(row.get('provider_audio_seconds') or '0')
        # A conservative small reserve for outstanding turn rounding; not a hard provider guarantee.
        projected = max(local, reported) + Decimal(2 * max(0, unfinished_turns) + 5)
        translation = number(row.get('translation_cost_usd') or '0')
        reserved = self.translation_reservations.get(session_id, Decimal(0))
        return projected * self.rate / 60 + translation + reserved >= number(balance['available_credits']) + 60 * self.rate

    def translation_allowed(self, session_id):
        if session_id not in self.active:
            return False
        row = self.meter.sessions[session_id]
        # Stop additional translation attempts after missing/unknown provider usage.
        if row.get('translation_usage_missing') or row.get('translation_unknown_outcomes') or row.get('translation_failed_requests') or any(b.get('event_type') == 'translation_request' and b.get('unknown_cost_events') for b in row.get('buckets', [])):
            return False
        return not self.should_stop(session_id, self.balances[session_id], 0, 0, 0)

    def reserve_translation(self, session_id, estimate):
        if session_id not in self.active:
            return None
        prior = self.translation_reservations.get(session_id, Decimal(0))
        self.translation_reservations[session_id] = prior + estimate
        if not self.translation_allowed(session_id):
            self.translation_reservations[session_id] = prior
            return None
        return estimate

    def release_translation(self, session_id, estimate):
        if session_id in self.translation_reservations:
            self.translation_reservations[session_id] -= estimate

    async def finish(self, owner, session_id):
        self.release(owner, session_id)
        # Worker submits from disk; microphone Stop does not wait on the network.

    async def flush(self, only=None):
        async with self.lock:
            for entry in self._entries():
                key = entry['session_key']
                if entry.get('installation_scope') != self.meter.installation_scope or key in self.active or entry['state'] in ('stored', 'conflict', 'blocked') or (only and key != only):
                    continue
                try:
                    if entry['state'] == 'active':
                        if key in self.meter.pending:
                            continue
                        path = self.meter.journal_dir / entry['owner_key'] / entry['period'] / (key + '.json')
                        row = json.loads(path.read_text(encoding='utf-8'))
                        if (row['event_key'] != key or row['owner_key'] != entry['owner_key'] or row['channel_record_ref'] != entry['parent_record_ref']
                                or self.meter.owner_key(f"{row['organization_id']}:{row['public_user_id']}") != entry['owner_key']):
                            raise ValueError('Journal ownership mismatch')
                        recovered = row['status'] != 'finalized'
                        if key in self.meter.sessions and recovered:
                            # Normal process still owns the incomplete session; wait for checkpoint.
                            continue
                        # A pre-start crash with no measured operations has nothing to settle.
                        if not row.get('measurement_count') and not row.get('audio_bytes'):
                            entry['state'] = 'stored'
                            entry['no_usage'] = True
                            self._write(entry)
                            continue
                        # Never compute a new financial snapshot from a stale cached balance.
                        # The saved parent record authorizes reads even after JWT expiry.
                        prior = await self.client.server_session(entry['parent_record_ref'], key)
                        if prior is not None:
                            # An unprepared local intent must not silently overwrite a persisted session.
                            entry['state'] = 'conflict'
                            self._write(entry)
                            logger.warning('[sermo-credit] existing session found before preparation; review required')
                            continue
                        balance = validate_balance(await self.client.server_balance(entry['parent_record_ref']))
                        if recovered:
                            row = deepcopy(row)
                            row.update(usage_complete=False, cost_status='partial')
                        entry['request'] = build_settlement(row, balance, self.model, recovered=recovered)
                        entry['state'] = 'prepared'
                        self._write(entry)  # durable before any network write
                    receipt = await self.client.settle(entry['request'])
                    entry.update(state='stored', receipt=receipt, acknowledged_at=timestamp())
                    self._write(entry)
                    history = entry['request']['records']['sermo_usage_history']
                    logger.info('[sermo-credit] %s credits=%s balance_after=%s', receipt['status'], history['credits_settled'], history['balance_after'])
                except SettlementError as exc:
                    # No automatic rewriting of an ambiguous operation or unverified CAS semantics.
                    if exc.status == 409:
                        entry['state'] = 'conflict'
                        self._write(entry)
                    elif exc.status in (400, 413, 422):
                        entry['state'] = 'blocked'
                        self._write(entry)
                    logger.warning('[sermo-credit] settlement retained status=%s state=%s', exc.status, entry['state'])
                except Exception as exc:
                    logger.warning('[sermo-credit] settlement retained error=%s', type(exc).__name__)

    async def run(self):
        while True:
            try:
                await self.flush()
            except Exception as exc:
                logger.error('[sermo-credit] outbox scan failed: %s', type(exc).__name__)
            await asyncio.sleep(5)
