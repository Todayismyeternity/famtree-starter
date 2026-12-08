"""Sermo feature routes. Existing endpoints and payloads are preserved."""
from __future__ import annotations

import asyncio
import logging
import os
from typing import Any, Callable
from fastapi import Depends, HTTPException, Header
from ...schemas import ChannelRequest, StatusRequest
from ...frontendLifecycle import persist
from ...metadataTrace import emit, metadata_shape
from ...studioAdapter import StudioPersistenceNotConfigured, StudioWriteError
from ...translationService import LANGUAGES
logger = logging.getLogger('uvicorn.error')

def register_speaker_routes(app: Any, *, state: Any, config: Any, studio_adapter: Any, archive_sync: Any, require_speaker: Callable[..., Any], require_owner: Callable[..., Any], broadcaster: Any, local_test_speaker_email: str, translations: Any = None) -> None:
    @app.post('/api/channels', status_code=201)
    async def create_channel(request: ChannelRequest, email: str = Depends(require_speaker),
                             authorization: str = Header()) -> dict[str, Any]:
        room_key = os.getenv('SERMO_ROOM_KEY', '')
        if room_key and request.channel_key != room_key:
            raise HTTPException(409, 'Container is dedicated to another room')
        if request.source_language not in LANGUAGES:
            raise HTTPException(422, 'Unsupported source language')
        durable = config.studio_sync and not (email == local_test_speaker_email and config.local_test_mode)
        if durable and not request.channel_key:
            raise HTTPException(422, 'Stable channel key required for Studio recording.')
        metadata = request.recording_metadata()
        emit('backend_received', request.channel_key, metadata=metadata_shape(metadata), durable=durable,
             dedicated_room=bool(room_key))
        async with archive_sync.create_lock:
            if request.channel_key in archive_sync.deleted_channels:
                raise HTTPException(409, 'Recording key has been deleted. Create a new recording.')
            if request.channel_key and state.channel(request.channel_key):
                if not state.owned_by(request.channel_key, email):
                    raise HTTPException(409, 'Channel key unavailable')
                existing = state.channel(request.channel_key)
                saved_metadata = state.recording_metadata(request.channel_key)
                original_metadata = {key: value for key, value in saved_metadata.items() if not key.startswith('recording_')}
                if ((existing['title'], existing['passage'], existing['source_language'], existing['speaker']) != (
                        request.title, request.passage, request.source_language, request.speaker.strip() or state.users[email]['display_name'])
                        or original_metadata != metadata):
                    raise HTTPException(409, 'Channel key already used for different recording')
                emit('backend_reused_existing', request.channel_key, studio_submission=False)
                return {'channel': existing}
            speaker = request.speaker.strip() or state.users[email]['display_name']
            if durable:
                try:
                    await archive_sync.create(request.channel_key, authorization[len('Bearer '):].strip(),
                        request.capabilities, request.title, request.passage, speaker, request.source_language, metadata)
                except StudioPersistenceNotConfigured as exc:
                    raise HTTPException(503, str(exc)) from exc
                except StudioWriteError as exc:
                    raise HTTPException(502, str(exc)) from exc
                except Exception as exc:
                    logger.warning('Studio channel create failed: %s', type(exc).__name__)
                    raise HTTPException(502, 'Studio recording creation failed; retry the same recording.') from exc
            channel = state.create_channel(email, request.title, request.passage, speaker,
                request.source_language, channel_id=request.channel_key, studio_synced=durable, metadata=metadata)
            emit('backend_created', request.channel_key, studio_synced=durable)
            return {'channel': channel}

    @app.get('/api/channels/{channel_id}/archive')
    async def archive_status(channel_id: str, email: str = Depends(require_speaker)) -> dict[str, Any]:
        require_owner(channel_id, email)
        return archive_sync.status(channel_id) | {'recording_metadata': state.recording_metadata(channel_id),
            'recording_lifecycle': state.frontend_lifecycle_status(channel_id)}

    @app.post('/api/channels/{channel_id}/archive')
    async def retry_archive(channel_id: str, email: str = Depends(require_speaker),
                            authorization: str = Header()) -> dict[str, Any]:
        require_owner(channel_id, email)
        archive = archive_sync.channels.get(channel_id)
        if archive is not None:
            archive.token = authorization[len('Bearer '):].strip()
            archive.retry_at = 0.0
            # Transcript delivery still runs in its existing worker. Metadata retry
            # uses the same original intent and refreshed authenticated owner token.
        if state.channel(channel_id)['status'] == 'ended':
            await persist(state, studio_adapter, channel_id, authorization[len('Bearer '):].strip())
        return archive_sync.status(channel_id) | {'recording_metadata': state.recording_metadata(channel_id),
            'recording_lifecycle': state.frontend_lifecycle_status(channel_id)}

    @app.get('/api/channels')
    async def speaker_channels(email: str = Depends(require_speaker)) -> dict[str, Any]:
        return {'items': state.speaker_channels(email)}
    @app.post('/api/channels/{channel_id}/status')
    async def change_status(channel_id: str, request: StatusRequest,
                            email: str = Depends(require_speaker), authorization: str = Header()) -> dict[str, Any]:
        require_owner(channel_id, email)
        # Allow the microphone WebSocket to drain its final OpenAI events first.
        # Do not mark the channel ended while on_complete may still append words.
        if request.status == 'ended':
            for _ in range(200):
                if channel_id not in state.active_audio:
                    break
                await asyncio.sleep(0.25)
        dedicated = bool(os.getenv('SERMO_ROOM_KEY'))
        if dedicated and channel_id in state.closing:
            raise HTTPException(409, 'Recording is finalizing; retry shortly')
        closing = dedicated and request.status == 'ended' and state.channel(channel_id)['status'] != 'ended'
        if closing:
            if channel_id in state.active_audio:
                raise HTTPException(409, 'Microphone is still finishing')
            state.closing.add(channel_id)
        try:
            if closing and not await translations.drain_room(channel_id):
                raise HTTPException(409, 'Translations still finishing; retry End transcription')
            channel = state.set_status(channel_id, request.status)
        except ValueError as exc:
            raise HTTPException(409, str(exc)) from exc
        finally:
            if closing:
                state.closing.discard(channel_id)
                translations.closing_rooms.discard(channel_id)
        if request.status == 'ended':
            archive = archive_sync.channels.get(channel_id)
            if archive is not None:
                archive.token = authorization[len('Bearer '):].strip()
                archive_sync.finalize(channel_id, channel)
        timing_matches = True
        if request.status == 'ended':
            timing_matches = state.retain_frontend_lifecycle(channel_id, request.recording_lifecycle)
            logger.info('[sermo-recording-lifecycle] received=%s state=%s matches=%s',
                        request.recording_lifecycle is not None, state.frontend_lifecycle_status(channel_id)['state'], timing_matches)
        await broadcaster.publish(channel_id, {'type': 'status', 'status': request.status})
        result = {'channel': channel}
        if request.status == 'ended':
            # Audio/translation drains and archive finalization already occurred.
            # A bounded, independent action attempt must not fail completion.
            if timing_matches:
                result['recording_lifecycle'] = await persist(state, studio_adapter, channel_id, authorization[len('Bearer '):].strip())
            else:
                result['recording_lifecycle'] = {'state': 'blocked', 'reason': 'original_timing_retained'}
        return result
