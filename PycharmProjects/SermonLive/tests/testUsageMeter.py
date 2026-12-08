import asyncio
import time

import httpx
import pytest
from fastapi.testclient import TestClient

from app.channelStore import Store
from app.config import Settings
from app.liveHub import LiveHub
from app.serverApp import create_app
from app.translationService import TranslationService
from app.usageMeter import AudioUsageBuffer, UsageMeter, translation_usage, utc_month


def settings():
    return Settings(redis_url='', require_redis=False, allowed_origins=(),
                    openai_api_key='mock-key', transcribe_model='mock', translate_model='mock',
                    translate_enabled=False, max_translation_languages=4,
                    studio_api_url='https://api.integribyte.io', studio_installation_key='test', studio_sync=False)


def verified(token):
    if token not in {'owner', 'other'}:
        raise ValueError('Invalid token')
    return {'sub': token, 'oid': 'org', 'sid': 'session', 'exp': int(time.time()) + 300}


def auth(token):
    return {'Authorization': f'Bearer {token}'}


class FakeTranscriber:
    def __init__(self, *args):
        pass

    async def start(self):
        pass

    async def push(self, data):
        if len(data) > 19200:
            raise ValueError('Too long')

    async def stop(self):
        pass


def receive_until(socket, kind):
    for _ in range(12):
        event = socket.receive_json()
        if event['type'] == kind:
            return event
    raise AssertionError(f'Expected {kind}')


def test_websocket_audio_isolation_and_flush():
    with TestClient(create_app(settings=settings(), studio_verifier=verified,
                               transcriber_factory=FakeTranscriber)) as client:
        assert client.get('/api/account/usage').status_code == 401
        key = client.post('/api/channels', headers=auth('owner'), json={'title': 'Test'}).json()['channel']['channel_id']
        with client.websocket_connect('/ws/channels/' + key) as socket:
            socket.send_json({'type': 'hello', 'role': 'speaker', 'access_token': 'owner'})
            receive_until(socket, 'snapshot')
            socket.send_json({'type': 'start_audio'})
            receive_until(socket, 'audio_started')
            socket.send_bytes(b'\x00' * 9600)
            socket.send_bytes(b'\x00' * 19202)
            receive_until(socket, 'error')
            socket.send_json({'type': 'stop_audio'})
            receive_until(socket, 'audio_stopped')
        row = client.get('/api/account/usage', headers=auth('owner')).json()
        assert row['transcription_seconds'] == 0.2
        assert row['billing_enabled'] is False and row['subscription'] is None
        assert row['storage_mode'] == 'local_diagnostics'
        assert client.get('/api/account/usage', headers=auth('other')).json()['audio_bytes'] == 0
        assert 'owner' not in row and 'org' not in row
        with client.websocket_connect('/ws/channels/' + key) as socket:
            socket.send_json({'type': 'hello', 'role': 'listener', 'language': 'es'})
            receive_until(socket, 'snapshot')
            socket.send_bytes(b'\x00' * 9600)
            receive_until(socket, 'error')
        assert client.get('/api/account/usage', headers=auth('owner')).json()['audio_bytes'] == 9600


@pytest.mark.asyncio
async def test_monthly_audio_buffer_and_redis_unavailable(monkeypatch, tmp_path):
    import app.usageMeter as module
    month = ['2026-11']
    monkeypatch.setattr(module, 'utc_month', lambda: month[0])
    meter = UsageMeter(LiveHub('', False))
    buffer = AudioUsageBuffer(meter)
    await buffer.add('org:owner', 48000)
    month[0] = '2026-12'
    await buffer.add('org:owner', 96000)
    await buffer.flush()
    assert (await meter.snapshot('org:owner'))['transcription_seconds'] == 2
    month[0] = '2026-11'
    assert (await meter.snapshot('org:owner'))['transcription_seconds'] == 1
    unavailable = UsageMeter(LiveHub('redis://unavailable', False), journal_dir=tmp_path)
    await unavailable.add('org:owner', month[0], audio_bytes=48000)
    assert (await unavailable.snapshot('org:owner'))['transcription_seconds'] == 1


@pytest.mark.asyncio
async def test_translation_owner_usage_and_missing_metadata(monkeypatch):
    store = Store()
    store.ensure_studio_speaker('org:owner')
    key = store.create_channel('org:owner', 'Test', '', 'Speaker', 'en')['channel_id']
    hub = LiveHub('', False)
    meter = UsageMeter(hub)
    service = TranslationService(store, hub, 'mock-key', 'mock', True, 4, usage=meter)
    original_client = httpx.AsyncClient
    responses = iter([
        httpx.Response(200, json={'usage': {'input_tokens': 120, 'output_tokens': 30,
            'input_tokens_details': {'cached_tokens': 20}}, 'output': [{'content': [{'type': 'output_text', 'text': 'Hola'}]}]}),
        httpx.Response(200, json={'output': [{'content': [{'type': 'output_text', 'text': 'Bonjour'}]}]}),
        httpx.Response(503),
    ])
    monkeypatch.setattr(httpx, 'AsyncClient', lambda **kw: original_client(**kw,
        transport=httpx.MockTransport(lambda request: next(responses))))
    segment = store.append_segment(key, 'Hello', 'en')
    service.submit(key, segment, 'en', 'es')
    service.submit(key, segment, 'en', 'es')  # pending duplicate must not trigger extra provider work
    await asyncio.gather(*list(service.tasks))
    service.submit(key, store.channel(key)['segments'][0], 'en', 'fr')
    await asyncio.gather(*list(service.tasks))
    service.submit(key, store.channel(key)['segments'][0], 'en', 'de')
    await asyncio.gather(*list(service.tasks))
    row = await meter.snapshot('org:owner')
    assert row['translation_requests'] == 3
    assert row['translation_responses'] == 2
    assert row['translation_input_tokens'] == 120
    assert row['translation_cached_input_tokens'] == 20
    assert row['translation_output_tokens'] == 30
    assert row['translation_usage_missing'] == 1
    assert row['translation_failed_requests'] == 1
    assert (await meter.snapshot('org:other'))['translation_requests'] == 0
    assert translation_usage({'usage': {'input_tokens': 1, 'output_tokens': -1}}) == {'translation_usage_missing': 1}


@pytest.mark.asyncio
async def test_file_storage_survives_restart_and_retries(monkeypatch, tmp_path):
    hub = LiveHub('redis://unavailable', False)
    meter = UsageMeter(hub, journal_dir=tmp_path, show_provider_costs=True)
    await meter.add('org:owner', utc_month(), audio_bytes=48000)
    other_instance = UsageMeter(hub, journal_dir=tmp_path)
    assert (await other_instance.snapshot('org:owner'))['transcription_seconds'] == 1
    assert (await other_instance.snapshot('org:other'))['transcription_seconds'] == 0
    persist = meter._persist
    def fail(row):
        raise OSError('test disk outage')
    monkeypatch.setattr(meter, '_persist', fail)
    await meter.add('org:owner', utc_month(), audio_bytes=48000)
    row = await meter.snapshot('org:owner')
    assert row['usage_complete'] is False and row['pending_events'] == 1
    assert row['transcription_seconds'] == 1
    monkeypatch.setattr(meter, '_persist', persist)
    await meter.retry()
    await meter.retry()
    row = await meter.snapshot('org:owner')
    assert row['usage_complete'] is True and row['transcription_seconds'] == 2
    assert row['event_count'] == 2
