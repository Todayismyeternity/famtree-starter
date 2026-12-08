"""Sermo feature routes. Existing endpoints and payloads are preserved."""
from __future__ import annotations

import asyncio
import json
import logging
import os
import re
from typing import Any, Callable
from fastapi import WebSocket, WebSocketDisconnect
from starlette import websockets as starlette_websockets
from ...audioTrace import AudioSignalTrace
from ...openAiStream import TranscriptionStream
from ...financialDispatch import FinancialDispatchDenied
from ...translationService import LANGUAGES
from ...usageMeter import AudioUsageBuffer, utc_month, timestamp
logger = logging.getLogger('uvicorn.error')
# Newer Starlette releases can raise a different disconnect exception on send.
_SOCKET_DISCONNECT_ERRORS = (WebSocketDisconnect, getattr(starlette_websockets, 'WebSocketDisconnected', WebSocketDisconnect))


async def acknowledge_audio_stop(socket: WebSocket) -> bool:
    try:
        await socket.send_json({'type': 'audio_stopped'})
        return True
    except _SOCKET_DISCONNECT_ERRORS:
        logger.info('[sermon-asr] audio_stop_ack_skipped reason=socket_closed')
        return False
    except RuntimeError as exc:
        # Older ASGI/Starlette versions use RuntimeError for a closed send.
        if 'close message has been sent' not in str(exc) and "after sending 'websocket.close'" not in str(exc):
            raise
        logger.info('[sermon-asr] audio_stop_ack_skipped reason=socket_closed')
        return False


def register_live_routes(app: Any, *, state: Any, broadcaster: Any, translations: Any, config: Any, verified_speaker: Callable[..., Any], speaker_lease: Callable[..., Any], local_test_access: Callable[..., Any], origin_allowed: Callable[..., Any], broadcast_segment: Callable[..., Any], make_transcriber: Callable[..., Any], is_loopback_address: Callable[..., Any], usage: Any, meter_test_mode: bool = False, credits: Any = None) -> None:
    @app.websocket('/ws/channels/{channel_id}')
    async def live_channel(socket: WebSocket, channel_id: str) -> None:
        origin = socket.headers.get('origin')
        if not origin_allowed(origin):
            logger.warning('SermonLive channel WebSocket rejected origin=%s channel=%s',
                           origin, channel_id)
            await socket.close(code=1008, reason='Origin not permitted')
            return
        channel = state.channel(channel_id)
        if channel is None:
            logger.info('SermonLive WebSocket channel unavailable channel=%s (server restart or expired link)', channel_id)
            # Accept solely to deliver a structured terminal error. A pre-accept
            # close appears as an opaque HTTP 403 in browser WebSocket logs.
            await socket.accept()
            await socket.send_json({
                'type': 'channel_unavailable',
                'message': 'This channel no longer exists on the local test server. '
                           'Open a new channel and share its new QR link.',
            })
            await socket.close(code=4404, reason='Channel unavailable')
            return
        await socket.accept()
        socket_label = f'{id(socket):x}'
        logger.info('[sermon-asr] websocket.accepted channel=%s socket=%s peer=%s origin=%s',
                    channel_id, socket_label, socket.client.host if socket.client else '?', origin or 'none')
        registered = False
        stream: TranscriptionStream | None = None
        audio_claimed = False
        audio_usage = AudioUsageBuffer(usage, channel_id)
        credit_balance = None
        credit_session_id = None
        credit_reserved = False
        role = 'listener'
        lease_valid = lambda: True
        language = 'es'
        audio_frames = 0
        audio_bytes = 0
        audio_detected = False
        input_trace = AudioSignalTrace(enabled_capture=(
            config.local_test_mode and is_loopback_address(socket.client.host if socket.client else '')
            and os.getenv('SERMON_ASR_CAPTURE_WAV', 'false').lower() == 'true'))
        try:
            hello = await asyncio.wait_for(socket.receive_json(), timeout=10)
            if hello.get('type') != 'hello':
                await socket.close(code=1008, reason='Handshake required')
                return
            role = hello.get('role', 'listener')
            logger.info('[sermon-asr] websocket.hello channel=%s socket=%s role=%s',
                        channel_id, socket_label, role)
            if role not in {'listener', 'speaker'}:
                await socket.close(code=1008, reason='Invalid role')
                return
            if role == 'speaker':
                token = str(hello.get('access_token', ''))
                email = await verified_speaker(token,
                    local_test_access(socket.client.host if socket.client else '',
                                      socket.url.hostname or '', socket.headers.get('origin')))
                if not email or not state.owned_by(channel_id, email):
                    logger.info('SermonLive speaker WebSocket rejected: missing/expired session or wrong channel owner')
                    await socket.close(code=1008, reason='Speaker session invalid or expired')
                    return
                lease_valid = speaker_lease(token, email)
            else:
                language = str(hello.get('language', 'es'))
                if language not in LANGUAGES:
                    language = 'es'
            await broadcaster.add(channel_id, socket, role, language)
            logger.info('[sermon-asr] websocket.joined channel=%s socket=%s role=%s listeners=%s',
                        channel_id, socket_label, role, broadcaster.listener_count(channel_id))
            registered = True
            channel = state.channel(channel_id)
            if channel is None:
                await socket.close(code=4404, reason='Channel unavailable')
                return
            channel['listeners'] = broadcaster.listener_count(channel_id)
            channel['translation_enabled'] = translations.enabled
            await socket.send_json({'type': 'snapshot', 'channel': channel})
            if role == 'listener' and channel['status'] != 'ended':
                translations.on_language_selected(channel_id, channel['source_language'], language)

            async def on_partial(text: str) -> None:
                if not lease_valid():
                    return
                # Original-language interim words are pushed to both screens.
                # Translation begins only after the phrase is finalized.
                logger.info('[sermon-asr] caption.partial_broadcast channel=%s chars=%s speakers=%s listeners=%s',
                            channel_id, len(text), len(broadcaster.speakers[channel_id]),
                            broadcaster.listener_count(channel_id))
                await broadcaster.publish(channel_id, {'type': 'source_partial',
                                                       'text': text, 'language': channel['source_language']})

            async def on_complete(text: str) -> None:
                refreshed = state.channel(channel_id)
                if lease_valid() and refreshed and refreshed['status'] == 'live' and channel_id not in state.closing and text.strip():
                    segment = state.append_segment(channel_id, text.strip(), refreshed['source_language'])
                    logger.info('[sermon-asr] caption.saved channel=%s sequence=%s chars=%s',
                                channel_id, segment['sequence'], len(text.strip()))
                    usage.bind_segment(channel_id, segment['sequence'], audio_usage.session_id)
                    await broadcast_segment(channel_id, segment)
                await broadcaster.publish(channel_id, {'type': 'source_partial', 'text': ''})

            async def on_error(message: str) -> None:
                logger.warning('SermonLive transcription event: %s', message)
                await broadcaster.publish(channel_id, {'type': 'transcription_error', 'message': message})

            async def record_unfinished_turns() -> None:
                remaining = getattr(stream, 'unfinished_turns', 0)
                if getattr(stream, 'financial_incomplete', False):
                    remaining = max(1, remaining)
                    stream.financial_incomplete = False
                if remaining and audio_usage.session_id is not None:
                    await usage.add(email, utc_month(), channel_id=channel_id, session_id=audio_usage.session_id,
                                    event_type='transcription_turn', operation_status='unknown',
                                    transcription_turns=remaining, transcription_turn_unknown_outcomes=remaining,
                                    transcription_usage_missing=remaining)

            while True:
                if not lease_valid():
                    await socket.close(code=1008, reason='Studio speaker session expired')
                    break
                try:
                    event = await asyncio.wait_for(socket.receive(), timeout=5) if role == 'speaker' else await socket.receive()
                except asyncio.TimeoutError:
                    continue
                if not lease_valid():
                    await socket.close(code=1008, reason='Studio speaker session expired')
                    break
                if event['type'] == 'websocket.disconnect':
                    break
                if state.channel_owner(channel_id) is None:
                    await socket.close(code=4404, reason='Channel unavailable')
                    break
                raw = event.get('bytes')
                if raw is not None:
                    audio_frames += 1
                    audio_bytes += len(raw)
                    if role != 'speaker' or stream is None:
                        await socket.send_json({'type': 'error', 'message': 'Start audio capture first'})
                        continue
                    if credits and credit_balance is not None and credits.should_stop(credit_session_id, credit_balance,
                            audio_usage.bytes, len(raw), getattr(stream, 'unfinished_turns', 0)):
                        await socket.send_json({'type': 'error', 'message': 'Recording stopped at the credit overdraft limit.'})
                        break
                    try:
                        input_trace.add(raw)
                        if audio_frames == 1 or audio_frames % 25 == 0:
                            logger.info('[sermon-asr] browser.audio_received channel=%s role=%s frames=%s total_bytes=%s frame_bytes=%s',
                                        channel_id, role, audio_frames, audio_bytes, len(raw))
                            signal = input_trace.total()
                            logger.info('[sermon-asr] browser.pcm_signal channel=%s frames=%s bytes=%s duration_s=%.2f rms=%.5f peak=%.5f level=%s',
                                        channel_id, audio_frames, audio_bytes, signal['seconds'],
                                        signal['rms'], signal['peak'], signal['speech_level'])
                        await stream.push(raw)
                        state.record_audio_frame(channel_id, len(raw))
                        await audio_usage.add(email, len(raw))
                    except FinancialDispatchDenied as exc:
                        await socket.send_json({'type': 'error', 'message': str(exc)})
                        break
                    except ValueError as exc:
                        logger.warning('[sermon-asr] browser.audio_rejected channel=%s detail=%s',
                                       channel_id, str(exc))
                        await socket.send_json({'type': 'error', 'message': str(exc)})
                    continue
                if not event.get('text'):
                    continue
                try:
                    message = json.loads(event['text'])
                except json.JSONDecodeError:
                    await socket.send_json({'type': 'error', 'message': 'Invalid message'})
                    continue
                kind = message.get('type')
                if role == 'speaker' and kind in {'speaker_debug', 'mic_client_stage'}:
                    # Strictly allowlisted stage names: never log bearer tokens,
                    # audio payloads, arbitrary browser details or credentials.
                    stage = str(message.get('stage', ''))
                    if re.fullmatch(r'[a-z][a-z0-9_]{0,55}', stage):
                        logger.info('[sermon-asr] browser.%s channel=%s socket=%s stage=%s',
                                    'speaker_ui' if kind == 'speaker_debug' else 'mic_stage',
                                    channel_id, socket_label, stage)
                    continue
                if role == 'listener':
                    if kind == 'select_language':
                        selected = str(message.get('language', 'es'))
                        if selected in LANGUAGES:
                            await broadcaster.set_language(channel_id, socket, selected)
                            snapshot = state.channel(channel_id)
                            if snapshot is None:
                                break
                            if snapshot['status'] != 'ended':
                                translations.on_language_selected(channel_id, snapshot['source_language'], selected)
                    continue
                if kind == 'source_text':
                    text = str(message.get('text', '')).strip()
                    if text and len(text) <= 6000:
                        refreshed = state.channel(channel_id)
                        if refreshed and refreshed['status'] == 'live' and channel_id not in state.closing:
                            segment = state.append_segment(channel_id, text, refreshed['source_language'])
                            await broadcast_segment(channel_id, segment)
                elif kind == 'mic_level' and stream is not None:
                    try:
                        rms = float(message.get('rms', 0.0))
                    except (ValueError, TypeError):
                        continue
                    if 0 <= rms <= 1:
                        logger.info('[sermon-asr] browser.mic_level channel=%s rms=%.4f speech_detected=%s',
                                    channel_id, rms, bool(message.get('speech_detected')))
                        if rms >= 0.009 and not audio_detected:
                            audio_detected = True
                            await broadcaster.publish(channel_id, {
                                'type': 'transcription_status', 'stage': 'audio_detected'})
                elif kind == 'start_audio':
                    logger.info('[sermon-asr] websocket.control_received channel=%s socket=%s type=start_audio',
                                channel_id, socket_label)
                    logger.info('[sermon-asr] browser.start_audio channel=%s source_language=%s model=%s openai_configured=%s',
                                channel_id, channel['source_language'], config.transcribe_model,
                                bool(config.openai_api_key))
                    if stream is not None:
                        continue
                    if not config.openai_api_key and not meter_test_mode:
                        logger.warning('[sermon-asr] openai.key_missing channel=%s', channel_id)
                        await socket.send_json({'type': 'error', 'message':
                            'Speech recognition is temporarily unavailable. Contact the service administrator.'})
                        continue
                    if not state.begin_audio(channel_id):
                        await socket.send_json({'type': 'error', 'message': 'Recording ended or microphone already active.'})
                        continue
                    audio_claimed = True
                    refreshed = state.channel(channel_id)
                    if credits:
                        try:
                            credit_balance = await credits.authorize(email, token, channel_id)
                            credit_reserved = True
                        except Exception as exc:
                            state.finish_audio(channel_id)
                            audio_claimed = False
                            await socket.send_json({'type': 'error', 'message': str(exc) if isinstance(exc, ValueError) else 'Could not verify Studio credits. Try again.'})
                            continue
                    await audio_usage.start(email)
                    if credits:
                        try:
                            credit_session_id = audio_usage.session_id
                            await credits.begin(email, token, credit_session_id, credit_balance)
                        except Exception:
                            await audio_usage.finish_session()
                            credits.release(email, credit_session_id)
                            credit_reserved = False
                            credit_session_id = None
                            state.finish_audio(channel_id)
                            audio_claimed = False
                            await socket.send_json({'type': 'error', 'message': 'Could not save usage checkpoint. Try again.'})
                            continue
                    stream = make_transcriber(config.openai_api_key, config.transcribe_model,
                        refreshed['source_language'], on_partial, on_complete, on_error)
                    async def meter_turn(event):
                        await usage.record_turn(email, channel_id, event, session_id=audio_usage.session_id)
                    if isinstance(stream, TranscriptionStream):
                        stream.on_usage = meter_turn
                    started_at, start_period = timestamp(), utc_month()
                    try:
                        await stream.start()
                        await usage.add(email, start_period, channel_id=channel_id, event_type='transcription_session',
                                        occurred_at=started_at, session_id=audio_usage.session_id, transcription_sessions=1)
                        logger.info('[sermon-asr] %s.stream_ready channel=%s', 'meter_test' if meter_test_mode else 'openai', channel_id)
                        await broadcaster.publish(channel_id, {'type': 'transcription_status',
                                                               'stage': 'openai_ready'})
                        await socket.send_json({'type': 'audio_started'})
                    except Exception as exc:
                        if isinstance(exc, FinancialDispatchDenied) and hasattr(stream, 'permit') and stream.permit is None:
                            await audio_usage.finish_session()
                            stream = None
                            state.finish_audio(channel_id)
                            audio_claimed = False
                            await socket.send_json({'type': 'error', 'message': str(exc)})
                            continue
                        await usage.add(email, start_period, channel_id=channel_id, event_type='transcription_session',
                                        occurred_at=started_at, session_id=audio_usage.session_id, operation_status='failed', transcription_sessions=1, transcription_session_failures=1)
                        await audio_usage.finish_session()
                        if credits and credit_reserved:
                            await credits.finish(email, credit_session_id)
                            credit_reserved = False
                            credit_session_id = None
                        logger.warning('[sermon-asr] openai.stream_start_failed channel=%s error_type=%s detail=%s',
                                       channel_id, type(exc).__name__, str(exc)[:300])
                        stream = None
                        state.finish_audio(channel_id)
                        audio_claimed = False
                        await socket.send_json({'type': 'error',
                            'message': f'OpenAI transcription startup failed: {exc}'})
                elif kind == 'commit_audio' and stream is not None:
                    signal = input_trace.finish_phrase()
                    logger.info('[sermon-asr] browser.commit_audio channel=%s frames=%s bytes=%s phrase_seconds=%.2f phrase_rms=%.5f phrase_peak=%.5f signal=%s',
                                channel_id, audio_frames, audio_bytes, signal['seconds'],
                                signal['rms'], signal['peak'], signal['speech_level'])
                    if signal['speech_level'] == 'low':
                        logger.warning('[sermon-asr] browser.speech_level_low channel=%s; microphone may contain silence or very quiet audio', channel_id)
                    await stream.commit()
                elif kind == 'stop_audio' and stream is not None:
                    logger.info('[sermon-asr] browser.stop_audio channel=%s frames=%s bytes=%s signal=%s',
                                channel_id, audio_frames, audio_bytes, input_trace.total())
                    await stream.stop()
                    await record_unfinished_turns()
                    await translations.drain(audio_usage.session_id)
                    await audio_usage.finish_session()
                    if credits and credit_reserved:
                        await credits.finish(email, credit_session_id)
                        credit_reserved = False
                        credit_session_id = None
                    stream = None
                    state.finish_audio(channel_id)
                    audio_claimed = False
                    capture_path = input_trace.save_capture(socket_label)
                    if capture_path is not None:
                        logger.warning('[sermon-asr] browser.debug_wav_saved path=%s (private speech audio; delete after testing)', capture_path)
                    # The public listener stream remains independent of the
                    # microphone socket. Signal that all final captions are in
                    # the channel snapshot, even if the mic has disconnected.
                    await broadcaster.publish(channel_id, {'type': 'transcription_status', 'stage': 'audio_finalized'})
                    if not await acknowledge_audio_stop(socket):
                        break
        except (*_SOCKET_DISCONNECT_ERRORS, asyncio.TimeoutError):
            pass
        finally:
            try:
                if stream is not None:
                    try:
                        await stream.stop()
                    finally:
                        await record_unfinished_turns()
            finally:
                try:
                    await translations.drain(audio_usage.session_id)
                    await audio_usage.finish_session()
                finally:
                    if credits and credit_reserved:
                        await credits.finish(email, credit_session_id)
                    if audio_claimed:
                        state.finish_audio(channel_id)
            if registered:
                logger.info('[sermon-asr] websocket.left channel=%s socket=%s role=%s audio_frames=%s audio_bytes=%s',
                            channel_id, socket_label, role, audio_frames, audio_bytes)
                await broadcaster.remove(channel_id, socket)
