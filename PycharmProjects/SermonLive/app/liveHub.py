"""WebSocket fan-out via Redis Pub/Sub (local-memory mode for offline tests)."""
from __future__ import annotations

import asyncio
import json
import logging
from collections import defaultdict
from typing import Any

from fastapi import WebSocket

try:
    import redis.asyncio as redis
except ImportError:
    redis = None

logger = logging.getLogger(__name__)


class LiveHub:
    def __init__(self, redis_url: str, require_redis: bool):
        self.redis_url = redis_url
        self.require_redis = require_redis
        self.redis: Any = None
        self.pubsub: Any = None
        self.reader: asyncio.Task | None = None
        self.clients: dict[str, dict[WebSocket, str]] = defaultdict(dict)
        self.speakers: dict[str, set[WebSocket]] = defaultdict(set)
        self.lock = asyncio.Lock()
        self.mode = 'memory'
        self.usage = None

    async def start(self) -> None:
        if self.redis_url:
            try:
                if redis is None:
                    raise RuntimeError("redis package not installed")
                self.redis = redis.from_url(self.redis_url, decode_responses=True, socket_connect_timeout=1)
                await self.redis.ping()
                self.pubsub = self.redis.pubsub()
                self.reader = asyncio.create_task(self._read())
                self.mode = 'redis'
                return
            except Exception as exc:
                if self.redis is not None:
                    await self.redis.aclose()
                self.redis = None
                logger.warning('Redis unavailable: %s; using one-process WebSocket fan-out', exc)
        if self.require_redis:
            raise RuntimeError('SERMON_REQUIRE_REDIS is true but Redis is unavailable')

    async def close(self) -> None:
        if self.reader:
            self.reader.cancel()
            try:
                await self.reader
            except asyncio.CancelledError:
                pass
        if self.pubsub is not None:
            await self.pubsub.aclose()
        if self.redis is not None:
            await self.redis.aclose()

    async def add(self, channel: str, socket: WebSocket, role: str, language: str = '') -> None:
        async with self.lock:
            was_empty = not self.clients[channel] and not self.speakers[channel]
            if role == 'speaker':
                self.speakers[channel].add(socket)
            else:
                self.clients[channel][socket] = language
            if was_empty and self.pubsub is not None:
                await self.pubsub.subscribe(self._topic(channel))
        await self.presence(channel)

    async def remove(self, channel: str, socket: WebSocket) -> None:
        async with self.lock:
            self.clients[channel].pop(socket, None)
            self.speakers[channel].discard(socket)
            if not self.clients[channel] and not self.speakers[channel] and self.pubsub is not None:
                await self.pubsub.unsubscribe(self._topic(channel))
        await self.presence(channel)

    async def set_language(self, channel: str, socket: WebSocket, language: str) -> None:
        if socket in self.clients[channel]:
            self.clients[channel][socket] = language
            await self.presence(channel)

    def demand(self, channel: str) -> set[str]:
        return set(self.clients[channel].values())

    def listener_count(self, channel: str) -> int:
        return len(self.clients[channel])

    async def presence(self, channel: str) -> None:
        if self.usage is not None:
            self.usage.presence(self.listener_count(channel))
        counts: dict[str, int] = {}
        for language in self.clients[channel].values():
            counts[language] = counts.get(language, 0) + 1
        await self.publish(channel, {'type': 'presence', 'listeners': len(self.clients[channel]), 'language_demand': counts})

    async def publish(self, channel: str, payload: dict[str, Any]) -> None:
        if self.redis is not None:
            await self.redis.publish(self._topic(channel), json.dumps(payload, ensure_ascii=False))
        else:
            await self._deliver(channel, payload)

    async def _deliver(self, channel: str, payload: dict[str, Any]) -> None:
        sockets = list(self.clients[channel]) + list(self.speakers[channel])
        for socket in sockets:
            try:
                await socket.send_json(payload)
            except Exception:
                self.clients[channel].pop(socket, None)
                self.speakers[channel].discard(socket)
                if self.usage is not None:
                    self.usage.presence(self.listener_count(channel))

    async def _read(self) -> None:
        while True:
            try:
                async for msg in self.pubsub.listen():
                    if msg.get('type') == 'message':
                        topic = msg['channel']
                        if isinstance(topic, bytes):
                            topic = topic.decode()
                        channel = topic.removeprefix('sermon:')
                        await self._deliver(channel, json.loads(msg['data']))
            except asyncio.CancelledError:
                raise
            except Exception:
                logger.exception('Redis subscription failed; retrying')
                await asyncio.sleep(0.5)

    @staticmethod
    def _topic(channel: str) -> str:
        return f'sermon:{channel}'
