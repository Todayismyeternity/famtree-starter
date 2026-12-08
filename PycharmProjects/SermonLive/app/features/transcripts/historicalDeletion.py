"""Fail-closed preflight for one-time local historical transcript deletion."""
from __future__ import annotations

import json
import os
import re
from pathlib import Path
from urllib.parse import quote

import httpx
from fastapi import HTTPException


class HistoricalEvidenceError(ValueError):
    pass


def require_evidence(condition, message):
    if not condition:
        raise HistoricalEvidenceError(message)


def view_rows(data):
    require_evidence(isinstance(data, dict), 'Unexpected Studio history response.')
    envelope = data.get('data') if isinstance(data.get('data'), dict) else data
    rows = data.get('data') if isinstance(data.get('data'), list) else next((envelope[k] for k in ('rows', 'records', 'items', 'results') if k in envelope), None)
    require_evidence(isinstance(rows, list), 'Studio history rows are unavailable.')
    fields = []
    for row in rows:
        require_evidence(isinstance(row, dict), 'Invalid Studio history row.')
        nested = next((row[k] for k in ('fields', 'values', 'record', 'data') if isinstance(row.get(k), dict)), row)
        fields.append(nested)
    return fields, envelope


async def query_record(adapter, token, key):
    root = f'{adapter.base_url}/api/v1/app-runtime/{quote(adapter.installation_key, safe="")}/views/'
    require_evidence(adapter.base_url.startswith('https://'), 'Studio HTTPS is required.')
    async with httpx.AsyncClient(timeout=15, transport=adapter.transport, follow_redirects=False) as client:
        async def query(view, body):
            response = await client.post(root + view + '/query', headers={'Authorization': f'Bearer {token}'}, json=body)
            if response.status_code in (401, 403):
                raise HTTPException(response.status_code, 'Studio history authorization failed.')
            if response.status_code != 200:
                raise HTTPException(503, 'Studio history could not be verified.')
            return view_rows(response.json())

        found = []
        for offset in range(0, 10000, 100):
            rows, envelope = await query('sermon_channel_history', {'limit': 100, 'offset': offset})
            found.extend(row for row in rows if row.get('channel_key') == key)
            page = envelope.get('pagination') if isinstance(envelope.get('pagination'), dict) else {}
            more = envelope.get('has_more', envelope.get('hasMore', page.get('has_more', page.get('hasMore'))))
            total = envelope.get('total', page.get('total'))
            if more is False or (type(total) is int and offset + len(rows) >= total) or (more is not True and total is None and len(rows) < 100):
                break
        else:
            raise HistoricalEvidenceError('Studio history pagination could not be completed.')
        require_evidence(len(found) == 1, 'Recording ownership could not be verified in Studio history.')
        detail, _ = await query('sermon_transcript_detail', {'limit': 1, 'offset': 0, 'filters': [{'field': 'channel_key', 'operator': 'eq', 'value': key}]})
        require_evidence(len(detail) == 1 and detail[0].get('channel_key') == key, 'Studio transcript detail could not be verified.')
    records = [found[0], detail[0]]
    statuses = [row[field] for row in records for field in ('status', 'channel_status') if row.get(field) is not None]
    archives = [row[field] for row in records for field in ('archive_status', 'archive_state') if row.get(field) is not None]
    require_evidence(bool(statuses) and all(x == 'ended' for x in statuses), 'recording_completion_unverified: Studio must confirm ended status.')
    require_evidence(bool(archives) and all(x in ('saved', 'empty') for x in archives), 'recording_completion_unverified: Studio must confirm completed archive status.')
    return records


def read_json(path):
    require_evidence(path.is_file(), 'Historical journal record is missing.')
    value = json.loads(path.read_text(encoding='utf-8'))
    require_evidence(isinstance(value, dict), 'Historical journal record is invalid.')
    return value


def inspect_journal(usage, owner, key):
    root = usage.journal_dir
    owner_key = usage.owner_key(owner)
    org, separator, user = owner.partition(':')
    require_evidence(bool(separator and org and user) and not usage.simulated, 'A real Studio identity and original production journal are required.')
    require_evidence(root is not None and Path(root).is_dir(), 'Original historical journal directory is missing.')
    root = Path(root)
    require_evidence((root / '_creditSettlement').is_dir() and (root / owner_key).is_dir(), 'Historical settlement journal coverage is unverified.')
    entries = {}
    for path in (root / '_creditSettlement').glob('*.json'):
        entry = read_json(path)
        if entry.get('owner_key') != owner_key:
            continue
        require_evidence(entry.get('installation_scope') == usage.installation_scope, 'Historical settlement installation mismatch.')
        session, period = entry.get('session_key'), entry.get('period')
        require_evidence(isinstance(session, str) and re.fullmatch(r'[a-fA-F0-9]{32}', session) and isinstance(period, str) and re.fullmatch(r'\d{4}-\d{2}', period) and path.stem == session, 'Invalid historical settlement identity.')
        row = read_json(root / owner_key / period / (session + '.json'))
        require_evidence(row.get('event_key') == session and row.get('owner_key') == owner_key and row.get('organization_id') == org and row.get('public_user_id') == user and row.get('channel_record_ref') == entry.get('parent_record_ref') and bool(entry.get('parent_record_ref')), 'Historical settlement ownership or parent mismatch.')
        if row.get('channel_key') == key:
            entries[session] = (entry, row)
    sessions = set()
    for path in (root / owner_key).glob('*/*.json'):
        row = read_json(path)
        if row.get('channel_key') != key:
            continue
        require_evidence(row.get('owner_key') == owner_key and row.get('organization_id') == org and row.get('public_user_id') == user and row.get('simulated') is False, 'Historical usage ownership or simulation mismatch.')
        require_evidence(row.get('event_type') == 'usage_session', 'Historical usage lacks a verifiable settlement session.')
        session = row.get('event_key')
        require_evidence(isinstance(session, str) and session == path.stem and session in entries, 'recording_settlement_reconciliation_required: session lacks original settlement intent.')
        require_evidence(row.get('status') == 'finalized' and row.get('pending_translations') == 0, 'Historical usage session is not finalized.')
        sessions.add(session)
    require_evidence(bool(sessions) and sessions == set(entries), 'recording_settlement_reconciliation_required: no complete original journal evidence for recording.')
    require_evidence(len({entry['parent_record_ref'] for entry, _ in entries.values()}) == 1, 'Historical journal has conflicting recording references.')
    for row in list(usage.pending.values()) + list(usage.sessions.values()):
        if row.get('channel_key') == key:
            require_evidence(row.get('event_key') not in usage.pending and row.get('status') == 'finalized', 'Historical usage has pending local writes.')
    prepared = []
    for session, (entry, row) in entries.items():
        state = entry.get('state')
        if state == 'stored' and entry.get('no_usage') is True:
            require_evidence(not row.get('measurement_count') and not row.get('audio_bytes') and not row.get('buckets'), 'Stored no-usage intent conflicts with journal measurements.')
            continue
        require_evidence(state in ('prepared', 'stored'), 'recording_settlement_reconciliation_required: original intent is active, conflicted or blocked.')
        request = entry.get('request')
        require_evidence(isinstance(request, dict) and isinstance(request.get('operation_key'), str) and bool(request['operation_key']), 'Original settlement request is missing.')
        records = request.get('records')
        require_evidence(isinstance(records, dict) and bool(records) and all(isinstance(v, dict) and 'revision' in v for v in records.values()), 'Original settlement record revisions are missing.')
        history = records.get('sermo_usage_history')
        require_evidence(isinstance(history, dict) and history.get('session_key') == session, 'Original settlement request session mismatch.')
        if state == 'prepared':
            prepared.append(session)
        else:
            receipt = entry.get('receipt')
            require_evidence(isinstance(receipt, dict) and receipt.get('status') in ('stored', 'duplicate') and receipt.get('operation_key') == request['operation_key'] and receipt.get('record_revisions') == {k: v['revision'] for k, v in records.items()}, 'Stored settlement receipt is unverified.')
    return prepared


async def historical_preflight(adapter, usage, credits, owner, token, key):
    if os.getenv('SERMO_ROOM_KEY') or os.getenv('SERMON_HISTORICAL_DELETION_ENABLED', '').lower() != 'true':
        raise HTTPException(409, 'Historical deletion requires the original local runtime in reconciliation mode.')
    try:
        await query_record(adapter, token, key)
        if credits is not None:
            async with credits.lock:
                prepared = inspect_journal(usage, owner, key)
                require_evidence(not credits.active and owner not in credits.reserved, 'A local settlement session is still active.')
        else:
            prepared = inspect_journal(usage, owner, key)
        if prepared:
            require_evidence(credits is not None, 'Original settlement recovery is not configured. Use the existing credit settlement configuration.')
            for session in prepared:
                await credits.flush(only=session)
            async with credits.lock:
                require_evidence(not inspect_journal(usage, owner, key), 'Original settlement is still pending. Retry after acknowledgement.')
        # Re-check authoritative completion after potentially slow settlement requests.
        await query_record(adapter, token, key)
    except HistoricalEvidenceError as exc:
        raise HTTPException(409, str(exc)) from None
    except (OSError, ValueError, TypeError, AttributeError, KeyError, httpx.HTTPError) as exc:
        raise HTTPException(503, 'Historical reconciliation evidence could not be read. No deletion was submitted.') from None
