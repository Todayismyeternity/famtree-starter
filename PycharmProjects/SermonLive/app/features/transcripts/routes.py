"""Sermo feature routes. Existing endpoints and payloads are preserved."""
from __future__ import annotations

from typing import Any, Callable
from fastapi import Depends, HTTPException
from ...schemas import SegmentRequest, RevisionRequest
from ...translationService import LANGUAGES

def register_transcript_routes(app: Any, *, state: Any, broadcaster: Any, require_speaker: Callable[..., Any], require_owner: Callable[..., Any], broadcast_segment: Callable[..., Any]) -> None:
    @app.post('/api/channels/{channel_id}/segments', status_code=201)
    async def add_segment(channel_id: str, request: SegmentRequest,
                          email: str = Depends(require_speaker)) -> dict[str, Any]:
        require_owner(channel_id, email)
        channel = state.channel(channel_id)
        try:
            segment = state.append_segment(channel_id, request.source_text, channel['source_language'])
        except ValueError as exc:
            raise HTTPException(409, str(exc)) from exc
        await broadcast_segment(channel_id, segment)
        return {'segment': segment}

    @app.post('/api/channels/{channel_id}/segments/{sequence}/revisions')
    async def revise(channel_id: str, sequence: int, request: RevisionRequest,
                     email: str = Depends(require_speaker)) -> dict[str, Any]:
        require_owner(channel_id, email)
        if state.channel(channel_id)['status'] == 'ended' or channel_id in state.closing:
            raise HTTPException(409, 'Transcription has ended; historical transcript is finalized.')
        if request.language not in LANGUAGES:
            raise HTTPException(422, 'Unsupported language')
        try:
            segment = state.revise_caption(channel_id, sequence, request.language,
                                           request.text, request.reason, allow_first=True)
        except ValueError as exc:
            raise HTTPException(404, str(exc)) from exc
        await broadcaster.publish(channel_id, {'type': 'segment_updated', 'segment': segment})
        return {'segment': segment}
