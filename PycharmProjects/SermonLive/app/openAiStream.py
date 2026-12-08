"""OpenAI transcription bridge: browser PCM16/24 kHz -> live caption events.

The OpenAI key stays in the local SermonLive process, never in Flutter or the
JavaScript microphone bridge. gpt-live-transcribe requires manual turn commits.
"""
from __future__ import annotations

import asyncio
import base64
import json
import logging
import os
from collections.abc import Awaitable, Callable
from typing import Any

from .providerDispatchContext import AUDIO_ENDPOINT, DirectOpenAIConnect as connect, dispatch_context

logger = logging.getLogger('uvicorn.error')


class TranscriptionStream:
    def __init__(self, api_key: str, model: str, source_language: str,
                 on_partial: Callable[[str], Awaitable[None]], on_complete: Callable[[str], Awaitable[None]],
                 on_error: Callable[[str], Awaitable[None]]):
        self.api_key = api_key
        self.model = model
        self.source_language = source_language
        self.on_partial = on_partial
        self.on_complete = on_complete
        self.on_error = on_error
        self.on_usage = None
        self.metered_items: set[str] = set()
        self.provider_session: dict = {}
        self.socket: Any = None
        self.reader: asyncio.Task | None = None
        self.ready: asyncio.Future[None] | None = None
        self.buffered_bytes = 0
        self.unfinished_turns = 0
        self.finals_received = asyncio.Event()
        self.finals_received.set()
        self.pending_text: dict[str, str] = {}
        self.frames_sent = 0
        self.commits_sent = 0
        self.delta_events = 0
        self.final_events = 0
        # Transcripts may contain personal information; print words only when
        # the developer explicitly enables this local debugging option.
        explicit_log = os.getenv('SERMON_ASR_LOG_TEXT')
        self.log_text = (explicit_log.strip().lower() == 'true' if explicit_log is not None
                         else os.getenv('SERMON_LOCAL_TEST_MODE', 'false').lower() == 'true')
        logger.info('[sermon-asr] openai.transcript_logging enabled=%s', self.log_text)

    async def start(self) -> None:
        logger.info('[sermon-asr] openai.connecting model=%s language=%s', self.model, self.source_language)
        self.provider_session['dispatch_context'] = dispatch_context(endpoint=AUDIO_ENDPOINT, model=self.model, requested_tier=None, source_file=__file__)
        self.socket = await connect(AUDIO_ENDPOINT, proxy=None,
                                    additional_headers={'Authorization': f'Bearer {self.api_key}'},
                                    max_size=2**20, open_timeout=12)
        logger.info('[sermon-asr] openai.websocket_connected')
        loop = asyncio.get_running_loop()
        self.ready = loop.create_future()
        self.reader = asyncio.create_task(self._listen())
        try:
            await self.socket.send(json.dumps({'type': 'session.update', 'session': {
                'type': 'transcription', 'audio': {'input': {
                    'format': {'type': 'audio/pcm', 'rate': 24000},
                    'transcription': {'model': self.model, 'languages': [self.source_language]},
                    'turn_detection': None}}}}))
            # A WebSocket upgrade is not proof that OpenAI accepted this session.
            await asyncio.wait_for(self.ready, timeout=12)
            logger.info('[sermon-asr] openai.session_ready model=%s', self.model)
        except Exception as exc:
            logger.warning('[sermon-asr] openai.start_failed error_type=%s detail=%s', type(exc).__name__, str(exc)[:300])
            if self.reader is not None:
                self.reader.cancel()
            if self.socket is not None:
                await self.socket.close()
            self.socket = None
            raise

    async def push(self, chunk: bytes) -> None:
        if not self.socket or len(chunk) < 2 or len(chunk) > 19200 or len(chunk) % 2:
            raise ValueError('Expected nonempty <=19200-byte even-length PCM16 frames')
        await self.socket.send(json.dumps({'type': 'input_audio_buffer.append',
            'audio': base64.b64encode(chunk).decode('ascii')}))
        self.buffered_bytes += len(chunk)
        self.frames_sent += 1
        if self.frames_sent == 1 or self.frames_sent % 25 == 0:
            logger.info('[sermon-asr] openai.audio_forwarded frames=%s phrase_bytes=%s frame_bytes=%s',
                        self.frames_sent, self.buffered_bytes, len(chunk))

    async def commit(self) -> None:
        if self.socket and 0 < self.buffered_bytes < 4800:
            logger.info('[sermon-asr] openai.commit_skipped insufficient_pcm_bytes=%s min_bytes=4800',
                        self.buffered_bytes)
        if self.socket and self.buffered_bytes >= 4800:
            # Count committed turns so Stop Speaking waits briefly for their
            # final transcripts instead of closing the OpenAI connection early.
            self.unfinished_turns += 1
            self.finals_received.clear()
            self.commits_sent += 1
            logger.info('[sermon-asr] openai.commit_sent turn=%s pcm_bytes=%s', self.commits_sent, self.buffered_bytes)
            await self.socket.send(json.dumps({'type': 'input_audio_buffer.commit'}))
        self.buffered_bytes = 0

    async def stop(self) -> None:
        logger.info('[sermon-asr] openai.stop_requested frames=%s commits=%s deltas=%s finals=%s',
                    self.frames_sent, self.commits_sent, self.delta_events, self.final_events)
        try:
            await self.commit()
            if self.reader is not None and self.unfinished_turns > 0:
                try:
                    await asyncio.wait_for(self.finals_received.wait(), timeout=7)
                except asyncio.TimeoutError:
                    logger.warning('Transcription final event timed out; closing audio session')
        finally:
            if self.reader is not None:
                self.reader.cancel()
                try:
                    await self.reader
                except asyncio.CancelledError:
                    pass
            if self.socket is not None:
                await self.socket.close()
            self.socket = None
            self.reader = None
            logger.info('[sermon-asr] openai.session_closed frames=%s commits=%s finals=%s',
                        self.frames_sent, self.commits_sent, self.final_events)

    async def _listen(self) -> None:
        try:
            async for raw in self.socket:
                event = json.loads(raw)
                event_type = event.get('type')
                if self.log_text and event_type in {
                    'conversation.item.input_audio_transcription.delta',
                    'conversation.item.input_audio_transcription.completed',
                    'conversation.item.input_audio_transcription.failed',
                }:
                    logger.info('[sermon-asr] openai.received type=%s text=%r', event_type,
                                str(event.get('delta') or event.get('transcript') or '')[:1000])
                item = event.get('item_id') or 'current'
                if event_type in {'session.created', 'session.updated', 'input_audio_buffer.committed'}:
                    logger.info('[sermon-asr] openai.event type=%s', event_type)
                if event_type in {'session.created', 'session.updated'}:
                    accepted_session = event.get('session') or {}
                    accepted_model = (((accepted_session.get('audio') or {}).get('input') or {}).get('transcription') or {}).get('model')
                    for key, value in {'session_id': accepted_session.get('id'), 'model': accepted_model, 'service_tier': accepted_session.get('service_tier'), 'processing_region': accepted_session.get('processing_region')}.items():
                        if isinstance(value, str) and value:
                            self.provider_session[key] = value
                if event_type == 'session.updated':
                    accepted_input = ((event.get('session') or {}).get('audio') or {}).get('input') or {}
                    accepted_transcription = accepted_input.get('transcription') or {}
                    logger.info('[sermon-asr] openai.session_config model=%s format=%s turn_detection=%s',
                                accepted_transcription.get('model', 'unspecified'),
                                accepted_input.get('format', 'unspecified'),
                                accepted_input.get('turn_detection', 'unspecified'))
                    if self.ready is not None and not self.ready.done():
                        self.ready.set_result(None)
                elif event_type == 'conversation.item.input_audio_transcription.delta':
                    self.delta_events += 1
                    self.pending_text[item] = self.pending_text.get(item, '') + str(event.get('delta') or '')
                    if self.delta_events == 1 or self.delta_events % 10 == 0:
                        logger.info('[sermon-asr] openai.transcript_delta events=%s current_chars=%s',
                                    self.delta_events, len(self.pending_text[item]))
                    if self.log_text:
                        logger.info('[sermon-asr] transcript_partial=%r', self.pending_text[item][:400])
                    await self.on_partial(self.pending_text[item])
                elif event_type == 'conversation.item.input_audio_transcription.completed':
                    await self._meter_turn(event)
                    received_deltas = self.pending_text.pop(item, '').strip()
                    text = str(event.get('transcript') or '').strip()
                    # Preserve legitimate live deltas if the final event is empty.
                    if not text and received_deltas:
                        logger.warning('[sermon-asr] openai.empty_final_using_received_deltas item=%s chars=%s',
                                       item, len(received_deltas))
                        text = received_deltas
                    self.final_events += 1
                    logger.info('[sermon-asr] openai.transcript_final turn=%s chars=%s',
                                self.final_events, len(text))
                    if self.log_text:
                        logger.info('[sermon-asr] transcript_final=%r', text[:6000])
                    if text:
                        await self.on_complete(text)
                    else:
                        logger.warning('[sermon-asr] openai.empty_transcript turn=%s; verify local PCM RMS, microphone selection, and WAV capture',
                                       self.final_events)
                        # Silence is a successful completed turn, not a fatal
                        # microphone error. Clear the interim caption without
                        # interrupting the browser or discarding usage metadata.
                        await self.on_complete('')
                    self._finished_turn()
                elif event_type == 'conversation.item.input_audio_transcription.failed':
                    await self._meter_turn(event)
                    self.pending_text.pop(item, None)
                    logger.warning('[sermon-asr] openai.transcript_failed item=%s', item)
                    await self.on_error('A spoken phrase could not be transcribed. Please continue speaking.')
                    self._finished_turn()
                elif event_type == 'error':
                    error_info = event.get('error') or {}
                    message = str(error_info.get('message', 'Transcription unavailable'))
                    logger.warning('[sermon-asr] openai.error code=%s message=%s',
                                   error_info.get('code', 'unknown'), message[:500])
                    if self.ready is not None and not self.ready.done():
                        self.ready.set_exception(RuntimeError(message))
                    else:
                        await self.on_error(message)
                elif event_type not in {'session.created', 'input_audio_buffer.committed'}:
                    logger.info('[sermon-asr] openai.event type=%s', event_type)
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            logger.warning('[sermon-asr] openai.reader_failed error_type=%s detail=%s',
                           type(exc).__name__, str(exc)[:300])
            if self.ready is not None and not self.ready.done():
                self.ready.set_exception(RuntimeError(f'Transcription startup failed: {exc}'))
            else:
                await self.on_error(f'Transcription connection closed: {exc}')
        finally:
            if self.ready is not None and not self.ready.done():
                self.ready.set_exception(ConnectionError('OpenAI closed before transcription was configured'))
            self.finals_received.set()

    async def _meter_turn(self, event: dict) -> None:
        if self.on_usage is None:
            return
        item = event.get('item_id')
        if item and item in self.metered_items:
            return
        if item:
            self.metered_items.add(item)
        try:
            await self.on_usage({**event, '_sermo_provider_session': dict(self.provider_session)})
        except Exception as exc:
            logger.error('[sermo-usage] turn_meter_failed error=%s', type(exc).__name__)

    def _finished_turn(self) -> None:
        self.unfinished_turns = max(0, self.unfinished_turns - 1)
        if self.unfinished_turns == 0:
            self.finals_received.set()
