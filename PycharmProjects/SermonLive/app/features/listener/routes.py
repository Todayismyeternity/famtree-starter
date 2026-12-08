
"""Sermo feature routes. Existing endpoints and payloads are preserved."""
from __future__ import annotations

from typing import Any
from fastapi import HTTPException

def register_listener_routes(app: Any, *, state: Any, broadcaster: Any, translations: Any = None) -> None:
    @app.get('/api/channels/{channel_id}')
    async def get_channel(channel_id: str) -> dict[str, Any]:
        channel = state.channel(channel_id)
        if not channel:
            raise HTTPException(404, 'Channel unavailable')
        channel['listeners'] = broadcaster.listener_count(channel_id)
        channel['translation_enabled'] = bool(translations and translations.enabled)
        return channel
