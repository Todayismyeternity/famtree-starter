"""Studio external runtime client; no pricing logic or browser credentials."""
from __future__ import annotations

import json
import logging
from decimal import Decimal
from urllib.parse import quote

import httpx


logger = logging.getLogger('uvicorn.error')


class SettlementError(RuntimeError):
    def __init__(self, message: str, status: int = 0):
        super().__init__(message)
        self.status = status


class StudioSettlementClient:
    def __init__(self, base_url: str, installation_key: str, server_key: str, *, transport=None):
        if not base_url.startswith('https://'):
            raise ValueError('Credit settlement requires HTTPS in SERMON_STUDIO_API_URL')
        if not installation_key:
            raise ValueError('Credit settlement requires SERMON_STUDIO_INSTALLATION_KEY')
        if not server_key:
            raise ValueError('Credit settlement requires SERMON_STUDIO_SERVER_KEY')
        self.root = f'{base_url.rstrip("/")}/api/v1/app-runtime/{quote(installation_key, safe="")}'
        self.server_key = server_key
        self.transport = transport

    async def _query(self, view: str, headers: dict, body: dict) -> dict | None:
        async with httpx.AsyncClient(timeout=12, transport=self.transport) as client:
            response = await client.post(self.root + '/views/' + view + '/query', headers=headers, json=body)
        if response.status_code != 200:
            raise SettlementError('Studio View query rejected', response.status_code)
        # Preserve JSON decimal literals before a binary float can round them.
        try:
            data = response.json(parse_float=Decimal)
        except (ValueError, TypeError) as exc:
            raise SettlementError('Invalid Studio View JSON') from exc
        rows = data.get('items') if isinstance(data, dict) else None
        if view == 'sermo_account_credit_balance':
            logger.info('[sermo-credit-read] stage=studio_view http=%s items_type=%s items_count=%s count_type=%s',
                        response.status_code, type(rows).__name__, len(rows) if isinstance(rows, list) else None,
                        type(data.get('count')).__name__ if isinstance(data, dict) else 'missing')
        if not isinstance(rows, list) or type(data.get('count')) is not int or data['count'] != len(rows) or len(rows) > 1:
            raise SettlementError('Expected at most one owner-scoped Studio record')
        if rows and not isinstance(rows[0], dict):
            raise SettlementError('Invalid Studio View record')
        if view == 'sermo_account_credit_balance' and rows:
            fields = ('currency', 'available_credits', 'total_credits_added', 'total_credits_consumed',
                      'total_credits_adjusted', 'total_transcription_seconds', 'total_billable_audio_seconds',
                      'total_sessions', 'revision', 'last_settled_at', 'last_settlement_key')
            logger.info('[sermo-credit-read] stage=studio_row field_types=%s',
                        {key: type(rows[0][key]).__name__ if key in rows[0] else 'missing' for key in fields})
            # Inspect only counter projections, not the full record or credentials.
            for key in ('total_sessions', 'revision'):
                raw = rows[0].get(key)
                preview = ascii(raw[:128]) if isinstance(raw, str) else ascii(raw) if type(raw) in (int, bool, Decimal, type(None)) else '<non-scalar>'
                logger.info('[sermo-credit-read] stage=counter_projection field=%s present=%s value=%s length=%s',
                            key, key in rows[0], preview[:512], len(raw) if isinstance(raw, str) else None)
        return rows[0] if rows else None

    async def find_balance(self, token: str) -> dict | None:
        if not token:
            raise SettlementError('Speaker authentication required')
        return await self._query('sermo_account_credit_balance', {'Authorization': f'Bearer {token}'},
                                {'limit': 2, 'offset': 0, 'filters': []})

    async def balance(self, token: str) -> dict:
        row = await self.find_balance(token)
        if row is None:
            raise SettlementError('No credit balance provisioned')
        return row

    async def server_balance(self, parent_ref: str) -> dict:
        if not parent_ref:
            raise SettlementError('Saved parent recording required')
        row = await self._query('sermo_account_credit_balance', {'X-IntegriByte-Server-Key': self.server_key},
                                {'limit': 1, 'offset': 0, 'owner_record_ref': parent_ref, 'filters': []})
        if row is None:
            raise SettlementError('No credit balance provisioned')
        return row

    async def server_session(self, parent_ref: str, session_key: str) -> dict | None:
        if not parent_ref or not session_key:
            raise SettlementError('Saved parent recording and session key required')
        row = await self._query('sermo_account_usage_history', {'X-IntegriByte-Server-Key': self.server_key},
                                {'limit': 1, 'offset': 0, 'owner_record_ref': parent_ref,
                                 'filters': [{'field': 'session_key', 'operator': 'eq', 'value': session_key}]})
        if row is not None and row.get('session_key') != session_key:
            raise SettlementError('Studio session filter mismatch')
        return row

    async def add_test_credits(self, token: str, body: dict) -> dict:
        if not token:
            raise SettlementError('Speaker authentication required')
        return await self._write_action('sermo_add_test_credits', body, {'Authorization': f'Bearer {token}'})

    async def settle(self, body: dict) -> dict:
        return await self._write_action('sermo_settle_usage', body)

    async def _write_action(self, action: str, body: dict, extra_headers: dict | None = None) -> dict:
        encoded = json.dumps(body, ensure_ascii=False, separators=(',', ':'), allow_nan=False).encode('utf-8')
        if len(encoded) > 131072:
            raise SettlementError('Settlement exceeds Studio payload limit', 413)
        async with httpx.AsyncClient(timeout=15, transport=self.transport) as client:
            response = await client.post(self.root + '/actions/' + action + '/execute',
                headers={'X-IntegriByte-Server-Key': self.server_key, 'Content-Type': 'application/json', **(extra_headers or {})}, content=encoded)
        if response.status_code != 200:
            raise SettlementError('Studio settlement rejected', response.status_code)
        receipt = response.json()
        if receipt.get('operation_key') != body['operation_key'] or receipt.get('status') not in ('stored', 'duplicate'):
            raise SettlementError('Unrecognized settlement acknowledgement')
        revisions = receipt.get('record_revisions')
        expected = {key: value['revision'] for key, value in body['records'].items()}
        if revisions != expected:
            raise SettlementError('Unexpected settlement record revisions')
        return receipt
