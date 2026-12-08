"""Owner-scoped recording metadata. Independent of audio metering and billing."""
from __future__ import annotations

import asyncio
import logging
import os
import re
from datetime import datetime
from urllib.parse import quote, urlsplit
from typing import Any

import httpx

logger = logging.getLogger('uvicorn.error')
FIELDS = ('recording_started_at', 'recording_ended_at', 'recording_duration_seconds')
UTC = re.compile(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|\+00:00)$')


def validate_values(raw: Any) -> dict:
    if not isinstance(raw, dict) or set(raw) != set(FIELDS):
        raise ValueError('Invalid lifecycle fields')
    timestamps = [raw[k] for k in FIELDS[:2]]
    if any(not isinstance(value, str) or not UTC.fullmatch(value) for value in timestamps):
        raise ValueError('Invalid UTC timestamp')
    start, end = [datetime.fromisoformat(value.replace('Z', '+00:00')) for value in timestamps]
    duration = raw[FIELDS[2]]
    if type(duration) is not int or not 0 <= duration <= 2147483647 or end < start or duration > (end - start).total_seconds():
        raise ValueError('Invalid active recording duration')
    # Normalize once so a retry never changes the original Studio intent.
    return dict(zip(FIELDS, (start.isoformat(), end.isoformat(), duration)))


def build_request(channel_key: str, values: dict) -> dict:
    if not re.fullmatch(r'[A-Za-z0-9_-]{20,64}', channel_key):
        raise ValueError('Invalid channel key')
    return {'schema_version': 1, 'operation_key': f'recording-finish:{channel_key}',
            'selector': {'channel_key': channel_key}, 'expected_values': dict.fromkeys(FIELDS),
            'payload_json': validate_values(values)}


def verified_receipt(raw: Any, request: dict) -> bool:
    if not isinstance(raw, dict) or raw.get('status') not in ('updated', 'duplicate') or raw.get('operation_key') != request['operation_key']:
        return False
    changed, fields = raw.get('changed'), raw.get('updated_fields')
    return (type(changed) is bool and isinstance(fields, list)
            and all(isinstance(k, str) and k in FIELDS for k in fields)
            and fields == sorted(set(fields)) and changed == bool(fields))


async def deliver(adapter, token: str, server_key: str, request: dict) -> dict:
    """Use the existing trusted application key. Studio checks the authoritative owner/action grants."""
    if not adapter.enabled or not token or not server_key:
        return {'state': 'auth_required', 'reason': 'credentials_unavailable'}
    base = urlsplit(adapter.base_url)
    if base.scheme != 'https' or not base.hostname or base.username or base.password or base.path not in ('', '/') or base.query or base.fragment:
        return {'state': 'blocked', 'reason': 'invalid_studio_origin'}
    url = f'{adapter.base_url}/api/v1/app-runtime/{quote(adapter.installation_key, safe="")}/actions/sermo_update_recording/execute'
    try:
        async with httpx.AsyncClient(timeout=5, follow_redirects=False, transport=adapter.transport) as client:
            response = await asyncio.wait_for(client.post(url, headers={'Authorization': f'Bearer {token}',
                'X-IntegriByte-Server-Key': server_key, 'Content-Type': 'application/json'}, json=request), timeout=6)
        status = response.status_code
        result = {'http_status': status}
        if status == 200:
            try:
                receipt = response.json()
                if verified_receipt(receipt, request):
                    return result | {'state': 'committed', 'receipt_status': receipt['status'],
                                     'changed': receipt['changed'], 'updated_fields': receipt['updated_fields']}
            except (ValueError, TypeError):
                pass
            return result | {'state': 'pending', 'reason': 'unverified_receipt'}
        if status == 401:
            return result | {'state': 'auth_required', 'reason': 'authorization_rejected'}
        if status >= 500 or status in (408, 429):
            return result | {'state': 'pending', 'reason': 'uncertain_or_retryable'}
        return result | {'state': 'blocked', 'reason': 'explicit_rejection'}
    except (httpx.HTTPError, asyncio.TimeoutError, ValueError):
        return {'state': 'pending', 'reason': 'transport_uncertain'}


async def persist(state, adapter, channel_key: str, token: str) -> dict:
    entry = state.frontend_lifecycle(channel_key)
    if entry.get('state') not in ('pending', 'auth_required'):
        return state.frontend_lifecycle_status(channel_key)
    try:
        outcome = await deliver(adapter, token, os.getenv('SERMON_STUDIO_SERVER_KEY', '').strip(), entry['request'])
    except Exception:
        # Never fail transcript completion or settlement because of library metadata.
        outcome = {'state': 'pending', 'reason': 'delivery_unavailable'}
    result = state.record_lifecycle_outcome(channel_key, entry['request'], outcome)
    logger.info('[sermo-recording-lifecycle] state=%s http_status=%s reason=%s fields=%s',
                result.get('state'), result.get('http_status'), result.get('reason'), result.get('updated_fields'))
    return result
