"""Private container-to-room permit client and bounded provider dispatch.

No Studio credential, customer balance, or caller-supplied rate enters Python.
The virtual HTTP hostname is intercepted by the existing room Durable Object.
"""
from __future__ import annotations

import asyncio
import json
import logging
import time
from dataclasses import dataclass
from datetime import datetime
from decimal import Decimal, InvalidOperation
from uuid import uuid4

import httpx

from .openAiStream import TranscriptionStream

logger = logging.getLogger('uvicorn.error')
PRIVATE_URL = 'http://sermo-financial.internal/permit'
AUDIO_SECONDS = 120
PCM_BYTES_PER_SECOND = 48000
SAFETY_SECONDS = 3


class FinancialDispatchDenied(ValueError):
    """No financial permission to start or continue a provider operation."""


@dataclass
class DispatchPermit:
    operation: dict
    profile_key: str
    deadline: float
    started: float

    @classmethod
    def parse(cls, raw, expected, started):
        if not isinstance(raw, dict) or raw.get('operation') != expected or not isinstance(raw.get('pricing_profile_key'), str):
            raise FinancialDispatchDenied('Provider authorization could not be verified')
        try:
            expiration = datetime.fromisoformat(raw['lease_expires_at'].replace('Z', '+00:00')).timestamp()
            deadline = time.monotonic() + expiration - time.time() - SAFETY_SECONDS
            if expected['kind'] == 'audio':
                deadline = min(deadline, started + expected['max_audio_seconds'] - SAFETY_SECONDS)
            if deadline <= time.monotonic():
                raise ValueError('Expired')
        except (KeyError, TypeError, ValueError, OverflowError) as exc:
            raise FinancialDispatchDenied('Provider authorization expired') from exc
        return cls(expected, raw['pricing_profile_key'], deadline, started)

    def remaining(self):
        seconds = self.deadline - time.monotonic()
        if seconds <= 0:
            raise FinancialDispatchDenied('Recording reached its authorized credit limit')
        return seconds

    async def run(self, action, *args, **kwargs):
        # Construct the coroutine only after checking the deadline. asyncio's
        # total wall-clock timeout covers all HTTP phases, not just socket reads.
        timeout = self.remaining()
        return await asyncio.wait_for(action(*args, **kwargs), timeout=timeout)


class FinancialDispatch:
    def __init__(self):
        self.client = None
        self.text_queue = []
        self.batch_task = None

    async def rpc(self, payload):
        if self.client is None:
            self.client = httpx.AsyncClient(timeout=45, trust_env=False, follow_redirects=False)
        try:
            result = await asyncio.wait_for(self.client.post(PRIVATE_URL, json=payload), timeout=12 if payload.get('action') in ('bind', 'block') else 45)
            if result.status_code != 200:
                raise FinancialDispatchDenied('Insufficient authorized credits or settlement temporarily unavailable')
            value = result.json()
            if not isinstance(value, dict):
                raise ValueError('Invalid reply')
            return value
        except FinancialDispatchDenied:
            raise
        except Exception as exc:
            raise FinancialDispatchDenied('Financial authorization unavailable') from exc

    async def authorize(self, operations):
        started = time.monotonic()
        value = await self.rpc({'action': 'authorize', 'operations': operations})
        grants = value.get('permits')
        if not isinstance(grants, list) or len(grants) != len(operations):
            raise FinancialDispatchDenied('Provider authorization could not be verified')
        return [DispatchPermit.parse(raw, op, started) for raw, op in zip(grants, operations)]

    async def audio(self, model):
        op = {'operation_key': uuid4().hex, 'kind': 'audio', 'model': model, 'max_audio_seconds': AUDIO_SECONDS}
        return (await self.authorize([op]))[0]

    async def extend(self, permit):
        expected = permit.operation['max_audio_seconds']
        remaining = permit.remaining()
        raw = await asyncio.wait_for(self.rpc({'action': 'extend_audio', 'operation_key': permit.operation['operation_key'], 'expected_max_audio_seconds': expected}), timeout=remaining)
        updated = DispatchPermit.parse(raw['permit'], {**permit.operation, 'max_audio_seconds': expected + AUDIO_SECONDS}, permit.started)
        if updated.profile_key != permit.profile_key or updated.deadline <= permit.deadline:
            raise FinancialDispatchDenied('Audio extension was not verified')
        return updated

    async def text(self, model, language, request):
        # UTF-8 bytes conservatively bound ordinary text tokenization. Include
        # serialized schema/instructions and 8192 extra tokens for server framing.
        # Reject oversized requests rather than authorize an optimistic estimate.
        serialized = json.dumps(request, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
        maximum = len(serialized) + 8192
        if maximum > 80000 or request.get('max_output_tokens') != 1000:
            raise FinancialDispatchDenied('Translation exceeds the authorized request limit')
        op = {'operation_key': uuid4().hex, 'kind': 'text', 'model': model, 'language': language,
              'max_input_tokens': maximum, 'max_output_tokens': 1000}
        future = asyncio.get_running_loop().create_future()
        self.text_queue.append((op, future))
        if self.batch_task is None or self.batch_task.done():
            self.batch_task = asyncio.create_task(self._flush_text())
        return await future

    async def _flush_text(self):
        while self.text_queue:
            # Current translation workers independently schedule per-language
            # requests. Coalesce simultaneously queued work before dispatch.
            await asyncio.sleep(0.005)
            batch, self.text_queue = self.text_queue[:8], self.text_queue[8:]
            batch = [(op, future) for op, future in batch if not future.cancelled()]
            if not batch:
                continue
            try:
                grants = await self.authorize([op for op, _ in batch])
                for (_, future), grant in zip(batch, grants):
                    if not future.done():
                        future.set_result(grant)
            except Exception as exc:
                for _, future in batch:
                    if not future.done():
                        future.set_exception(exc)

    async def bind(self, permit, provider_id, *, final):
        if not isinstance(provider_id, str) or not provider_id:
            return False
        try:
            value = await self.rpc({'action': 'bind', 'operation_key': permit.operation['operation_key'], 'provider_id': provider_id, 'final': final})
            return value.get('accepted') is True
        except Exception:
            # No ID is fabricated; terminal reconciliation will retain an
            # unresolved permit if this notification never reached storage.
            logger.warning('[sermo-finance] provider identity checkpoint unavailable')
            return False

    async def block(self):
        try:
            await self.rpc({'action': 'block'})
        except Exception:
            logger.warning('[sermo-finance] provider limit notification unavailable')

    async def close(self):
        if self.batch_task is not None and not self.batch_task.done():
            self.batch_task.cancel()
            await asyncio.gather(self.batch_task, return_exceptions=True)
        if self.client is not None:
            await self.client.aclose()


class FinancialTranscriptionStream(TranscriptionStream):
    """One actual OpenAI session per claim. Extend the same session or stop."""
    def __init__(self, *args, financial: FinancialDispatch, **kwargs):
        super().__init__(*args, **kwargs)
        self.financial = financial
        self.permit = None
        self.audio_bytes = 0
        self.watchdog = None
        self.dispatch_lock = asyncio.Lock()
        self.stopping = False
        self.blocked = False
        self.financial_incomplete = False
        self.finish_task = None
        self.provider_seconds = Decimal(0)
        self.provider_limit_exceeded = False

    async def start(self):
        self.permit = await self.financial.audio(self.model)
        try:
            await self.permit.run(super().start)
            self.provider_session['dispatch_context'].update(financial_operation_key=self.permit.operation['operation_key'], pricing_profile_key=self.permit.profile_key)
            provider_id = self.provider_session.get('session_id')
            if not await self.financial.bind(self.permit, provider_id, final=False):
                raise FinancialDispatchDenied('Transcription identity could not be retained')
            self.permit.remaining()
            self.watchdog = asyncio.create_task(self._watch())
        except BaseException:
            # Even a failed handshake may have dispatched provider work.
            await self._close_provider()
            await self.financial.bind(self.permit, self.provider_session.get('session_id'), final=True)
            raise

    async def _close_provider(self):
        if self.socket is not None:
            # No new provider audio/commit when the confirmed limit is reached.
            try:
                await asyncio.wait_for(self.socket.close(), timeout=3)
            except Exception:
                transport = getattr(self.socket, 'transport', None)
                if transport is not None:
                    transport.abort()
        if self.reader is not None:
            self.reader.cancel()
            await asyncio.gather(self.reader, return_exceptions=True)
        self.socket = None
        self.reader = None

    def _byte_headroom(self):
        return (self.permit.operation['max_audio_seconds'] - SAFETY_SECONDS) * PCM_BYTES_PER_SECOND - self.audio_bytes

    async def _watch(self):
        try:
            while not self.stopping:
                await asyncio.sleep(1)
                async with self.dispatch_lock:
                    remaining = self.permit.remaining()
                    if self.provider_limit_exceeded:
                        raise FinancialDispatchDenied('Provider exceeded authorized duration')
                    if remaining <= 35 or self._byte_headroom() <= 35 * PCM_BYTES_PER_SECOND or Decimal(self.permit.operation['max_audio_seconds']) - self.provider_seconds <= 35:
                        self.permit = await self.financial.extend(self.permit)
        except asyncio.CancelledError:
            raise
        except Exception:
            # No new frames after a refused/ambiguous extension. Drain the last
            # buffered turn only while the *previous* confirmed permit permits
            # it. Expired/uncertain buffered usage stays unresolved.
            await self.stop()
            self.blocked = True
            await self.on_error('Recording stopped at the authorized credit limit. End and save to reconcile usage.')

    async def push(self, chunk):
        async with self.dispatch_lock:
            if self.blocked or self.stopping or not self.permit:
                raise FinancialDispatchDenied('Recording reached its authorized credit limit')
            if len(chunk) < 2 or len(chunk) > 19200 or len(chunk) % 2:
                raise ValueError('Expected nonempty <=19200-byte even-length PCM16 frames')
            if self.provider_limit_exceeded or len(chunk) > self._byte_headroom():
                raise FinancialDispatchDenied('Recording reached its authorized audio limit')
            # Count bytes before sending; a lost send response never makes the
            # capacity reusable. Wall time and PCM duration are both bounded.
            self.audio_bytes += len(chunk)
            try:
                await self.permit.run(super().push, chunk)
            except BaseException:
                self.financial_incomplete = True
                raise

    async def commit(self):
        async with self.dispatch_lock:
            if self.blocked or not self.permit or self.provider_limit_exceeded:
                if self.buffered_bytes:
                    self.financial_incomplete = True
                return
            try:
                await self.permit.run(super().commit)
            except BaseException:
                self.financial_incomplete = True
                raise

    async def _meter_turn(self, event):
        item = event.get('item_id')
        if item and item not in self.metered_items:
            usage = event.get('usage') or {}
            if usage.get('type') == 'duration':
                try:
                    duration = Decimal(str(usage.get('seconds')))
                    if duration.is_finite() and duration >= 0:
                        self.provider_seconds += duration
                except (InvalidOperation, ValueError):
                    pass
        await super()._meter_turn(event)
        if self.permit is not None and self.provider_seconds > self.permit.operation['max_audio_seconds']:
            self.provider_limit_exceeded = True
            await self.financial.block()

    async def _finish(self):
        try:
            if not self.blocked and self.permit is not None and self.socket is not None:
                try:
                    await self.permit.run(super().stop)
                except Exception:
                    self.financial_incomplete = self.financial_incomplete or bool(self.buffered_bytes or self.unfinished_turns)
                    self.blocked = True
            elif self.buffered_bytes or self.unfinished_turns:
                self.financial_incomplete = True
        finally:
            await self._close_provider()
            if self.permit is not None:
                await self.financial.bind(self.permit, self.provider_session.get('session_id'), final=True)

    async def stop(self):
        self.stopping = True
        if self.finish_task is None:
            current = asyncio.current_task()
            # Cancel only the renewal loop, not a drain already begun by it.
            if self.watchdog is not None and self.watchdog is not current:
                self.watchdog.cancel()
            self.finish_task = asyncio.create_task(self._finish())
        await asyncio.shield(self.finish_task)
