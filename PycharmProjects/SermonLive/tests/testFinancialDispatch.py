"""Private permit integration tests; all Studio/OpenAI requests are mocked."""
import asyncio
import json
import time
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock

import httpx
import pytest

from app.channelStore import Store
from app.financialDispatch import DispatchPermit, FinancialDispatch, FinancialDispatchDenied, FinancialTranscriptionStream
from app.liveHub import LiveHub
from app.openAiStream import TranscriptionStream
from app.translationService import TranslationService
from app.usageMeter import UsageMeter


def grant(op):
    return {'operation': op, 'pricing_profile_key': 'fixture-profile',
            'lease_expires_at': (datetime.now(timezone.utc) + timedelta(seconds=180)).isoformat()}


def permit(op):
    return DispatchPermit.parse(grant(op), op, time.monotonic())


@pytest.mark.asyncio
async def test_permit_deadline_and_binding_fail_before_provider_call():
    op = {'kind': 'text', 'operation_key': 'fixture'}
    call = AsyncMock()
    with pytest.raises(FinancialDispatchDenied):
        DispatchPermit.parse(grant({**op, 'operation_key': 'wrong'}), op, time.monotonic())
    p = permit(op)
    p.deadline = time.monotonic() - 1
    with pytest.raises(FinancialDispatchDenied):
        await p.run(call)
    call.assert_not_awaited()


@pytest.mark.asyncio
async def test_simultaneous_languages_coalesce_on_private_gateway():
    gate = FinancialDispatch()
    seen = []
    def respond(request):
        assert str(request.url) == 'http://sermo-financial.internal/permit'
        assert 'authorization' not in request.headers
        body = json.loads(request.content)
        seen.append(body)
        return httpx.Response(200, json={'permits': [grant(op) for op in body['operations']]})
    gate.client = httpx.AsyncClient(transport=httpx.MockTransport(respond), trust_env=False)
    try:
        permits = await asyncio.gather(*(gate.text('gpt-6-luna', lang, {'input': 'Hello', 'max_output_tokens': 1000}) for lang in ('es', 'fr', 'de')))
        assert len(seen) == 1 and len(seen[0]['operations']) == 3
        assert [p.operation['language'] for p in permits] == ['es', 'fr', 'de']
        assert len({p.operation['operation_key'] for p in permits}) == 3
        assert all(p.operation['max_input_tokens'] > 8192 for p in permits)
    finally:
        await gate.close()


@pytest.mark.asyncio
async def test_audio_denied_before_provider_handshake(monkeypatch):
    start = AsyncMock()
    monkeypatch.setattr(TranscriptionStream, 'start', start)
    gate = FinancialDispatch()
    gate.audio = AsyncMock(side_effect=FinancialDispatchDenied('denied'))
    stream = FinancialTranscriptionStream('fake', 'gpt-live-transcribe', 'en', AsyncMock(), AsyncMock(), AsyncMock(), financial=gate)
    with pytest.raises(FinancialDispatchDenied):
        await stream.start()
    start.assert_not_awaited()


@pytest.mark.asyncio
async def test_audio_claim_identity_and_hard_limit(monkeypatch):
    op = {'kind': 'audio', 'operation_key': 'fixture', 'model': 'gpt-live-transcribe', 'max_audio_seconds': 120}
    p = permit(op)
    gate = FinancialDispatch()
    gate.audio = AsyncMock(return_value=p)
    gate.bind = AsyncMock(return_value=True)
    async def start(self):
        self.provider_session = {'session_id': 'sess_fixture', 'dispatch_context': {}}
        self.socket = AsyncMock()
    push = AsyncMock()
    stop = AsyncMock()
    monkeypatch.setattr(TranscriptionStream, 'start', start)
    monkeypatch.setattr(TranscriptionStream, 'push', push)
    monkeypatch.setattr(TranscriptionStream, 'stop', stop)
    stream = FinancialTranscriptionStream('fake', 'gpt-live-transcribe', 'en', AsyncMock(), AsyncMock(), AsyncMock(), financial=gate)
    await stream.start()
    try:
        assert stream.provider_session['dispatch_context']['financial_operation_key'] == 'fixture'
        await stream.push(b'\x00' * 4800)
        push.assert_awaited_once()
        stream.audio_bytes = 117 * 48000
        with pytest.raises(FinancialDispatchDenied):
            await stream.push(b'\x00' * 4800)
        assert push.await_count == 1
        gate.bind.assert_awaited_once_with(p, 'sess_fixture', final=False)
    finally:
        await stream.stop()
        await stream.stop()
    stop.assert_awaited_once()
    assert gate.bind.await_count == 2
    gate.bind.assert_awaited_with(p, 'sess_fixture', final=True)


@pytest.mark.asyncio
@pytest.mark.parametrize('denied', [True, False])
async def test_translation_provider_is_gated_and_actual_identity_is_retained(denied):
    store = Store()
    store.ensure_studio_speaker('org:speaker')
    channel = store.create_channel('org:speaker', 'Title', 'John 15', 'Speaker', 'en')['channel_id']
    hub = LiveHub('', False)
    meter = UsageMeter(hub, text_model='gpt-6-luna', capture_evidence=True)
    gate = FinancialDispatch()
    op = {'kind': 'text', 'operation_key': 'fixture', 'model': 'gpt-6-luna', 'language': 'es', 'max_input_tokens': 20000, 'max_output_tokens': 1000}
    p = permit(op)
    gate.text = AsyncMock(side_effect=FinancialDispatchDenied('denied') if denied else None, return_value=p)
    gate.bind = AsyncMock(return_value=True)
    calls = []
    def handle(request):
        calls.append(request)
        assert str(request.url) == 'https://api.openai.com/v1/responses'
        payload = json.loads(request.content)
        assert payload['service_tier'] == 'default' and payload['max_output_tokens'] == 1000
        return httpx.Response(200, headers={'x-request-id': 'req_fixture'}, json={'id': 'resp_fixture', 'model': 'gpt-6-luna', 'status': 'completed', 'service_tier': 'default', 'usage': {'input_tokens': 120, 'output_tokens': 20, 'input_tokens_details': {'cached_tokens': 0, 'cache_write_tokens': 0}, 'output_tokens_details': {'reasoning_tokens': 0}}, 'output': [{'content': [{'type': 'output_text', 'text': '{"translations":[{"sequence":1,"text":"Hola"}]}'}]}]})
    service = TranslationService(store, hub, 'fake', 'gpt-6-luna', True, 4, usage=meter, financial=gate)
    service._client = httpx.AsyncClient(transport=httpx.MockTransport(handle))
    segment = store.append_segment(channel, 'Hello.', 'en')
    try:
        if denied:
            with pytest.raises(FinancialDispatchDenied):
                await service._translate_batch_impl((channel, 'es', None), [segment], 'en', {})
            assert not calls and not meter.provider_observations
        else:
            await service._translate_batch_impl((channel, 'es', None), [segment], 'en', {})
            assert len(calls) == 1
            gate.bind.assert_awaited_once_with(p, 'req_fixture', final=True)
            row = meter.provider_observations[channel][0]
            assert row['dispatch_context']['financial_operation_key'] == 'fixture'
            assert row['service_tier'] == 'default'
            assert store.channel(channel)['segments'][0]['captions']['es']['text'] == 'Hola'
    finally:
        await service.close()
