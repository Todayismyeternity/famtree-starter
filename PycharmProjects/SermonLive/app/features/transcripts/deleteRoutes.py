"""Owner-authorized transcript deletion, independent of financial writes."""
from __future__ import annotations

import asyncio
import json
import logging
import os
import re
from typing import Any, Callable

import httpx
from fastapi import Depends, Header, HTTPException
from pydantic import BaseModel, Field

from ...studioAdapter import StudioPersistenceNotConfigured, StudioWriteError, StudioDeletionRejected
from ...studioSettlementClient import StudioSettlementClient, SettlementError
from ...creditService import number, balance_counter

logger = logging.getLogger('uvicorn.error')


class DeleteTranscriptRequest(BaseModel):
    record_key: str = Field(pattern=r'^[A-Za-z0-9_-]{20,64}$')


def unresolved_settlements(usage: Any, owner: str, channel_key: str, parent_ref: str | None) -> list[dict]:
    """Find concrete owner/record-scoped local intents without requiring a historical journal.

    An unreadable or unidentifiable existing intent is not proof of settlement.
    Missing local history alone is not evidence of an outstanding obligation.
    """
    if usage.journal_dir is None:
        return []
    owner_key = usage.owner_key(owner)
    matches = []
    for path in (usage.journal_dir / '_creditSettlement').glob('*.json'):
        entry = json.loads(path.read_text(encoding='utf-8'))
        if entry.get('owner_key') != owner_key or entry.get('installation_scope') != usage.installation_scope or entry.get('state') == 'stored':
            continue
        # When the original parent is known, it is stronger than a local status.
        if parent_ref and entry.get('parent_record_ref'):
            if entry['parent_record_ref'] == parent_ref:
                matches.append(entry)
            continue
        session, period = entry.get('session_key'), entry.get('period')
        if not isinstance(session, str) or not re.fullmatch(r'[a-fA-F0-9]{32}', session) or not isinstance(period, str) or not re.fullmatch(r'\d{4}-\d{2}', period):
            raise ValueError('Unverifiable local settlement identity')
        journal = usage.journal_dir / owner_key / period / (session + '.json')
        if not journal.is_file():
            # A real outstanding intent exists, but its recording is unknown.
            raise ValueError('Unverifiable local settlement association')
        row = json.loads(journal.read_text(encoding='utf-8'))
        if row.get('channel_key') == channel_key:
            if not entry.get('parent_record_ref') or row.get('channel_record_ref') != entry['parent_record_ref']:
                raise ValueError('Local settlement parent reference mismatch')
            matches.append(entry)
    return matches


async def committed_in_studio(entry: dict, client: StudioSettlementClient) -> bool:
    """Read the existing owner-bound usage history; never replay a debit to test eligibility."""
    request = entry.get('request')
    session, parent = entry.get('session_key'), entry.get('parent_record_ref')
    if not isinstance(request, dict) or not isinstance(session, str) or not re.fullmatch(r'[a-fA-F0-9]{32}', session) or not isinstance(parent, str) or not parent:
        return False
    if request.get('parent_record_ref') != parent or not isinstance(request.get('operation_key'), str) or not request['operation_key']:
        return False
    records = request.get('records')
    if not isinstance(records, dict) or not isinstance(records.get('sermo_usage_history'), dict):
        return False
    expected = records['sermo_usage_history']
    if expected.get('session_key') != session or expected.get('channel_record_ref') != parent or expected.get('last_settlement_key') != request['operation_key'] or expected.get('settlement_status') != 'settled':
        return False
    row = await client.server_session(parent, session)
    if not isinstance(row, dict) or row.get('session_key') != session or row.get('channel_record_ref') != parent or row.get('last_settlement_key') != request['operation_key'] or row.get('settlement_status') != 'settled':
        return False
    try:
        return (balance_counter(row.get('revision'), 'revision') == balance_counter(expected.get('revision'), 'revision')
                and balance_counter(expected.get('revision'), 'revision') > 0
                and number(row.get('credits_settled')) == number(expected.get('credits_settled')) >= 0)
    except (ValueError, TypeError):
        return False


async def reconcile_local_settlements(usage: Any, credits: Any, adapter: Any, server_key: str,
                                      owner: str, channel_key: str, parent_ref: str | None) -> None:
    entries = unresolved_settlements(usage, owner, channel_key, parent_ref)
    if not entries:
        return
    client = StudioSettlementClient(adapter.base_url, adapter.installation_key, server_key, transport=adapter.transport)
    for entry in entries:
        session = entry.get('session_key')
        if (credits is not None and session in credits.active) or session in usage.pending:
            raise HTTPException(409, 'Credit settlement is still pending. Retry after it is confirmed.')
        if not await committed_in_studio(entry, client):
            raise HTTPException(409, 'Credit settlement is still pending. Retry after it is confirmed.')
    # The read-only proof reconciles eligibility, not the original journal.
    # Keep every original intent and receipt; the Studio action makes the final decision.
    logger.info('[sermo-delete] local settlement eligibility verified against Studio history')


def register_delete_routes(app: Any, *, state: Any, archive_sync: Any, studio_adapter: Any,
                           usage: Any, translations: Any, broadcaster: Any, require_speaker: Callable[..., Any]) -> None:
    in_flight: set[str] = set()
    confirmed_owners: dict[str, str] = {}

    @app.post('/api/transcripts/delete')
    async def delete_transcript(request: DeleteTranscriptRequest, owner: str = Depends(require_speaker),
                                authorization: str = Header()) -> dict[str, Any]:
        key = request.record_key
        server_key = os.getenv('SERMON_STUDIO_SERVER_KEY', '').strip()
        if not studio_adapter.enabled or not server_key:
            raise HTTPException(503, 'Studio transcript deletion is not configured.')
        if key in in_flight:
            raise HTTPException(409, 'Deletion is already processing. Try again shortly.')
        in_flight.add(key)
        try:
            # Serialize with creation/retries of the same recording. Ended local
            # channels cannot restart audio or accept new source segments.
            async with archive_sync.create_lock:
                channel = state.channel(key)
                if channel is not None:
                    if not state.owned_by(key, owner):
                        raise HTTPException(403, 'Not a recording owner.')
                    if key in state.active_audio or channel['status'] != 'ended':
                        raise HTTPException(409, 'End the recording before deleting it.')
                if any(item[0] == key for item in translations.pending):
                    raise HTTPException(409, 'Transcript translations are still finishing. Retry shortly.')
                archive = archive_sync.channels.get(key)
                if archive is not None and not archive.finalized:
                    raise HTTPException(409, 'Finalize the recording before deleting it.')
                token = authorization[len('Bearer '):].strip()
                if channel is None and confirmed_owners.get(key) == owner:
                    return {'status': 'duplicate', 'deleted': True}
                try:
                    await reconcile_local_settlements(usage, getattr(app.state, 'credits', None), studio_adapter,
                                                      server_key, owner, key, archive.channel_ref if archive else None)
                except (OSError, ValueError, TypeError, AttributeError, SettlementError, httpx.HTTPError):
                    logger.warning('[sermo-delete] settlement recovery state unavailable')
                    raise HTTPException(503, 'Could not verify settlement recovery state. Retry later.') from None
                if archive is not None and archive_sync.status(key)['pending']:
                    if channel is None:
                        # Never flush an orphaned local archive with an unverified owner.
                        raise HTTPException(409, 'Transcript saving is incomplete. Retry after it finishes.')
                    archive.token = token
                    # Flush existing concrete pending writes using their stable submit IDs.
                    await archive_sync.flush(key)
                    if archive_sync.status(key)['pending']:
                        raise HTTPException(409, 'Transcript saving is incomplete. Retry after it finishes.')
                # Historical records may have no local runtime or journal. Do not
                # infer financial eligibility from a default Workflow status or
                # missing metadata. Studio atomically verifies ownership,
                # completed archival and all applicable settlement obligations.
                try:
                    receipt = await studio_adapter.delete_transcript(token, server_key, key)
                except StudioPersistenceNotConfigured as exc:
                    raise HTTPException(503, str(exc)) from exc
                except StudioDeletionRejected as exc:
                    raise HTTPException(exc.status, str(exc)) from exc
                except StudioWriteError as exc:
                    raise HTTPException(502, str(exc)) from exc
                except (httpx.HTTPError, asyncio.TimeoutError) as exc:
                    raise HTTPException(502, 'Studio deletion was not confirmed. Retry the same recording.') from exc
                # Confirmed deletion only: clear transcript text and caption
                # caches. The usage journal/outbox and parent references in them
                # remain untouched. A queued flush cannot recreate the archive.
                confirmed_owners[key] = owner
                archive_sync.deleted_channels.add(key)
                archive_sync.channels.pop(key, None)
                with state.lock:
                    state.channels.pop(key, None)
                # Ended listeners may still have a live socket. Close it so no
                # cached transcript can be requested again through this runtime.
                sockets = set(broadcaster.clients.get(key, {})) | set(broadcaster.speakers.get(key, set()))
                await asyncio.gather(*(socket.close(code=4404, reason='Recording deleted') for socket in sockets),
                                     return_exceptions=True)
                logger.info('[sermo-delete] status=%s', receipt['status'])
                return receipt
        finally:
            in_flight.discard(key)
