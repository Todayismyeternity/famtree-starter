"""Sanitized, read-only diagnostics. Never authorizes a deletion or mutates a ledger."""
from __future__ import annotations

import asyncio
import hashlib
import json
import re
from typing import Any

import httpx

CODES = {'terminal_usage_unverified', 'recording_completion_unverified', 'recording_settlement_reconciliation_required', 'active_provider_operations', 'outstanding_financial_reservations', 'recording_not_found'}


def studio_request_id(response: httpx.Response) -> str | None:
    value = response.headers.get('X-Request-ID')
    return value if value and re.fullmatch(r'(?:[a-fA-F0-9]{32}|[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12})', value) else None


def fingerprint(key: str) -> str:
    return hashlib.sha256(key.encode()).hexdigest()[:16]


def safe_code(value: Any) -> str | None:
    return value if isinstance(value, str) and value in CODES else None


def sanitized_rejection(body: Any) -> dict:
    data = body if isinstance(body, dict) else {}
    detail = data.get('detail') if isinstance(data.get('detail'), dict) else {}
    diagnostic = detail.get('diagnostic', data.get('diagnostic'))
    diagnostic = diagnostic if isinstance(diagnostic, dict) else {}
    code = blocked = receipt = None
    for row in (data, detail, diagnostic):
        code = code or safe_code(row.get('code')) or safe_code(row.get('reason'))
        blocked = blocked or safe_code(row.get('blocked'))
        if receipt is None and type(row.get('receipt_present')) is bool:
            receipt = row['receipt_present']
    for value in (data.get('detail'), detail.get('message'), diagnostic.get('message')):
        if isinstance(value, str) and len(value) <= 512:
            code = code or safe_code(value)
            match = re.fullmatch(r'blocked=([a-z_]+) receipt_present=(True|False|true|false)', value)
            if match and safe_code(match[1]):
                blocked = blocked or match[1]
                if receipt is None:
                    receipt = match[2].lower() == 'true'
    return {'code': code or blocked or 'unrecognized_studio_rejection', 'blocked': blocked, 'receipt_present': receipt}


def response_rejection(response: httpx.Response) -> dict:
    try:
        return sanitized_rejection(response.json() if len(response.content) <= 32768 else None)
    except (ValueError, TypeError):
        return sanitized_rejection(None)


def allowed(value: Any, choices: tuple) -> Any:
    return value if isinstance(value, str) and value in choices else None


async def bounded_read(client: httpx.AsyncClient, method: str, url: str, **kwargs) -> tuple[int, Any]:
    async with client.stream(method, url, **kwargs) as response:
        if response.status_code != 200:
            return response.status_code, None
        data = bytearray()
        async for part in response.aiter_bytes():
            data.extend(part)
            if len(data) > 524288:
                raise ValueError('oversized diagnostic response')
        return response.status_code, json.loads(data)


async def inspect_rejected_deletion(root: str, token: str, key: str, transport=None) -> dict:
    # The same owner's token used by the app Views; never the server secret.
    headers = {'Authorization': f'Bearer {token}', 'Accept': 'application/json'}
    async with httpx.AsyncClient(timeout=5, transport=transport, follow_redirects=False, headers=headers) as client:
        async def identity():
            try:
                status, data = await bounded_read(client, 'POST', root + '/views/sermon_transcript_detail/query', json={'limit': 1, 'offset': 0, 'filters': [{'field': 'channel_key', 'operator': 'eq', 'value': key}]})
                if status != 200:
                    return {'http_status': status, 'state': 'unavailable'}
                envelope = data.get('data', data) if isinstance(data, dict) else None
                rows = envelope if isinstance(envelope, list) else next((envelope[k] for k in ('rows', 'records', 'items', 'results') if k in envelope), None) if isinstance(envelope, dict) else None
                if not isinstance(rows, list) or len(rows) > 1:
                    return {'http_status': 200, 'state': 'ambiguous_or_invalid'}
                if not rows:
                    return {'http_status': 200, 'state': 'not_found'}
                row = rows[0]
                fields = next((row[k] for k in ('fields', 'values', 'record', 'data') if row.get(k) is not None), row) if isinstance(row, dict) else None
                if not isinstance(fields, dict) or fields.get('channel_key') != key:
                    return {'http_status': 200, 'state': 'key_mismatch'}
                ref = row.get('record_ref', fields.get('record_ref'))
                return {'http_status': 200, 'state': 'matched', 'record_ref_fingerprint': fingerprint(ref) if isinstance(ref, str) and re.fullmatch(r'[a-fA-F0-9-]{36}', ref) else None, 'archive_state': allowed(fields.get('archive_status', fields.get('archive_state')), ('saved', 'empty', 'complete', 'completed', 'saving', 'pending', 'failed')), 'workflow_status': allowed(fields.get('status', fields.get('channel_status')), ('ready', 'live', 'paused', 'ended', 'closed', 'interrupted', 'draft', 'active')), 'record_ref_present': isinstance(row.get('record_ref', fields.get('record_ref')), str)}
            except Exception:
                return {'state': 'unavailable'}

        async def usage():
            offset, matches = 0, []
            try:
                for _ in range(4):
                    status, data = await bounded_read(client, 'GET', root + '/usage-events', params={'limit': 25, 'offset': offset})
                    if status != 200:
                        return {'http_status': status, 'state': 'unavailable'}
                    items = data.get('items') if isinstance(data, dict) else None
                    limit = data.get('limit') if isinstance(data, dict) else None
                    if not isinstance(items, list) or data.get('count') != len(items) or data.get('offset') != offset or type(limit) is not int or not 1 <= limit <= 25 or len(items) > limit:
                        return {'http_status': 200, 'state': 'invalid_page'}
                    for event in items:
                        if not isinstance(event, dict) or event.get('channel_key') != key:
                            continue
                        generation, measurement = event.get('generation'), event.get('usage')
                        complete = measurement.get('usage_complete') if isinstance(measurement, dict) else None
                        matches.append({'generation': generation if type(generation) is int and 0 < generation <= 9007199254740991 else None, 'event_id_matches': event['event_id'] == f'sermo:{key}:{generation}:final' if isinstance(event.get('event_id'), str) and type(generation) is int else None, 'outcome': allowed(event.get('outcome'), ('closed', 'interrupted')), 'completeness': allowed(event.get('completeness'), ('final', 'partial')), 'usage_complete': complete if type(complete) is bool else None})
                    if len(items) < limit:
                        return {'http_status': 200, 'state': 'matched' if matches else 'not_found', 'scan_complete': True, 'events': matches}
                    offset += len(items)
                return {'http_status': 200, 'state': 'matched' if matches else 'scan_limited', 'scan_complete': False, 'events': matches}
            except Exception:
                return {'state': 'unavailable'}

        async def inspect():
            record, events = await asyncio.gather(identity(), usage())
            return {'record': record, 'usage': events}
        try:
            return await asyncio.wait_for(inspect(), timeout=8)
        except asyncio.TimeoutError:
            return {'record': {'state': 'unavailable'}, 'usage': {'state': 'unavailable'}}
