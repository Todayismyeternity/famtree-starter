"""Sanitized recording creation diagnostics. Never log text, tokens or raw references."""
from __future__ import annotations

import json
import logging
from typing import Any
from uuid import UUID

logger = logging.getLogger('uvicorn.error')
DESCRIPTIVE = ('sermon_series', 'sermon_category', 'description', 'church_name', 'location_name')
TIMING = ('recording_started_at', 'recording_ended_at', 'recording_duration_seconds')
CATEGORIES = {'sermon', 'bible_study', 'devotional', 'evangelistic', 'teaching', 'other'}
LANGUAGES = {'en', 'es', 'fr', 'pt', 'de', 'it', 'hi', 'ru', 'zh', 'ko', 'ja', 'vi', 'id'}


def trace_key(key: Any) -> str:
    # Correlation only, never authentication. Hash the random ASCII channel key
    # without logging it. Same arithmetic in Dart and Python.
    if not isinstance(key, str) or not key or not key.isascii():
        return 'unavailable'
    value = 5381
    for char in key:
        value = (value * 33 + ord(char)) % 4294967296
    return f'{value:08x}'


def safe_value(key: str, value: Any) -> Any:
    if key == 'sermon_category' and isinstance(value, str) and value in CATEGORIES:
        return value
    if key == 'source_language' and isinstance(value, str) and value in LANGUAGES:
        return value
    if key == 'recording_enabled' and type(value) is bool:
        return value
    if value is None:
        return None
    if isinstance(value, str):
        return {'redacted': True, 'utf8_bytes': len(value.encode('utf-8', errors='replace')), 'nonblank': bool(value.strip())}
    return {'redacted': True, 'type': type(value).__name__}


def metadata_shape(payload: dict) -> dict:
    return {key: safe_value(key, payload[key]) for key in DESCRIPTIVE if key in payload}


def safe_submission(body: dict) -> dict:
    payload = body['payload_json']
    allowed = ('channel_key', 'sermon_title', 'source_language', 'scripture_reference', 'speaker_display_name', 'recording_enabled', *DESCRIPTIVE, *TIMING)
    return {'title': safe_value('title', body['title']), 'client_submit_id': '[redacted]',
            'payload_json': {key: safe_value(key, payload[key]) for key in allowed if key in payload},
            'unrecognized_payload_fields': len(payload.keys() - set(allowed))}


def safe_response(response: Any) -> dict:
    try:
        raw = response.json()
    except (ValueError, TypeError):
        return {'json': False}
    if not isinstance(raw, dict):
        return {'json': True, 'object': False}
    try:
        UUID(raw.get('record_ref'))
        valid_ref = True
    except (ValueError, TypeError, AttributeError):
        valid_ref = False
    result = {'json': True, 'object': True, 'record_ref_valid': valid_ref,
              'detail_present': 'detail' in raw, 'record_ref_present': 'record_ref' in raw}
    for key in ('status', 'result'):
        if key in raw:
            value = raw[key]
            result[key] = value if isinstance(value, str) and value in {'created', 'duplicate', 'stored', 'ok', 'success', 'failed', 'rejected', 'updated'} else '[redacted]'
    for key in ('duplicate', 'created', 'idempotent_replay'):
        if type(raw.get(key)) is bool:
            result[key] = raw[key]
    if isinstance(raw.get('payload_json'), dict):
        result['payload_json'] = metadata_shape(raw['payload_json'])
    return result


def emit(stage: str, channel_key: Any, **data: Any) -> None:
    logger.info('[sermo-metadata] %s', json.dumps({'stage': stage, 'trace': trace_key(channel_key), **data}, ensure_ascii=True, separators=(',', ':')))
