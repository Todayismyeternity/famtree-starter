import json
from unittest.mock import AsyncMock

import pytest
from fastapi import WebSocketDisconnect

from app.features.live.routes import acknowledge_audio_stop
from app.openAiStream import TranscriptionStream


class ProviderEvents:
    def __init__(self, events):
        self.events = events

    async def __aiter__(self):
        for event in self.events:
            yield json.dumps(event)


@pytest.mark.asyncio
async def test_empty_final_clears_partial_without_fatal_error_and_preserves_meter():
    partial, complete, error, meter = (AsyncMock() for _ in range(4))
    stream = TranscriptionStream('test', 'model', 'en', partial, complete, error)
    stream.on_usage = meter
    stream.unfinished_turns = 1
    event = {'type': 'conversation.item.input_audio_transcription.completed',
             'item_id': 'silence', 'transcript': '', 'usage': {'type': 'duration', 'seconds': 1}}
    stream.socket = ProviderEvents([event])
    await stream._listen()
    complete.assert_awaited_once_with('')
    error.assert_not_awaited()
    meter.assert_awaited_once_with(event)
    assert stream.unfinished_turns == 0
    assert stream.finals_received.is_set()


@pytest.mark.asyncio
async def test_true_provider_error_still_reaches_client():
    partial, complete, error = (AsyncMock() for _ in range(3))
    stream = TranscriptionStream('test', 'model', 'en', partial, complete, error)
    stream.socket = ProviderEvents([{'type': 'error', 'error': {'message': 'Provider unavailable'}}])
    await stream._listen()
    error.assert_awaited_once_with('Provider unavailable')
    complete.assert_not_awaited()


@pytest.mark.asyncio
@pytest.mark.parametrize('exc', [WebSocketDisconnect(1000), RuntimeError('Cannot call "send" once a close message has been sent.'), RuntimeError("Cannot call send after sending 'websocket.close'")])
async def test_stop_ack_on_closed_socket_is_nonfatal(exc):
    socket = AsyncMock()
    socket.send_json.side_effect = exc
    assert await acknowledge_audio_stop(socket) is False
    socket.send_json.assert_awaited_once_with({'type': 'audio_stopped'})


@pytest.mark.asyncio
async def test_stop_ack_success_and_unrelated_error():
    socket = AsyncMock()
    assert await acknowledge_audio_stop(socket) is True
    socket.send_json.side_effect = RuntimeError('unrelated error')
    with pytest.raises(RuntimeError, match='unrelated error'):
        await acknowledge_audio_stop(socket)
