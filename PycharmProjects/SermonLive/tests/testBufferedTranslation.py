"""Buffered multilingual broadcast and at-cost atomic credit settlement."""
import asyncio
import json
import time
from decimal import Decimal

import httpx
import pytest
from fastapi.testclient import TestClient

from app.channelStore import Store
from app.config import Settings
from app.liveHub import LiveHub
from app.meterTestStream import MeterTestStream
from app.serverApp import create_app
from app.studioAdapter import StudioAdapter, REQUIRED
from app.studioSettlementClient import StudioSettlementClient
from app.translationService import TranslationService
from app.usageMeter import UsageMeter, utc_month, translation_usage
from testCreditSettlement import Studio, setup, record, OWNER, MODEL, REF

TEXT_MODEL = 'gpt-6.1-terra'


def receive_kind(socket, kind, limit=40):
    for _ in range(limit):
        message = socket.receive_json()
        if message['type'] == kind:
            return message
    raise AssertionError(f'Missing {kind}')


def test_multilingual_websocket_buffer_and_combined_settlement(monkeypatch):
    # Keep the explicit buffered-mode regression; production defaults to immediate dispatch.
    monkeypatch.setattr('app.serverApp.TranslationService', lambda *args, **kwargs: TranslationService(*args, **kwargs, buffer_seconds=4.0))
    studio = Studio()
    for name, value in {'SERMON_CREDIT_SETTLEMENT_ENABLED': 'true', 'SERMON_CREDIT_TRANSLATION_ENABLED': 'true',
                        'SERMON_STUDIO_SERVER_KEY': 'server-test-key', 'SERMON_METER_TEST_MODE': 'false'}.items():
        monkeypatch.setenv(name, value)
    monkeypatch.setattr('app.serverApp.StudioSettlementClient', lambda *args: StudioSettlementClient(*args, transport=httpx.MockTransport(studio.handle)))
    adapter = StudioAdapter('https://studio.example', 'installation', True, transport=httpx.MockTransport(lambda _: httpx.Response(201, json={'record_ref': REF})))
    config = Settings('', False, (), 'fake-provider-key', MODEL, TEXT_MODEL, True, 4, 'https://studio.example', 'installation', True)
    calls = []
    original_post = httpx.AsyncClient.post

    async def post(client, url, *args, **kwargs):
        if str(url) != 'https://api.openai.com/v1/responses':
            return await original_post(client, url, *args, **kwargs)
        body = kwargs['json']
        calls.append(body)
        assert body['reasoning']['effort'] == 'none' and body['store'] is False
        assert body['text']['format']['strict'] is True
        inputs = json.loads(body['input'])
        assert inputs['title'] == 'Translation test'
        segments = inputs['segments']
        language = 'es' if 'to Spanish.' in body['instructions'] else 'fr'
        text = json.dumps({'translations': [{'sequence': s['sequence'], 'text': f'{language} segment {s["sequence"]}'} for s in segments]})
        return httpx.Response(200, request=httpx.Request('POST', str(url)), json={
            'id': f'provider-{language}', 'model': TEXT_MODEL, 'status': 'completed',
            'usage': {'input_tokens': 100, 'output_tokens': 40, 'input_tokens_details': {'cached_tokens': 20, 'cache_write_tokens': 40, 'cache_write_tokens_details': {'ttl_30m_tokens': 40, 'ttl_12h_tokens': 0}}},
            'output': [{'content': [{'type': 'output_text', 'text': text}]}]})

    monkeypatch.setattr(httpx.AsyncClient, 'post', post)
    app = create_app(settings=config, studio=adapter, studio_verifier=lambda _: {'oid': 'org', 'sub': 'speaker', 'sid': 'session', 'exp': int(time.time()) + 300}, transcriber_factory=MeterTestStream)
    auth = {'Authorization': 'Bearer speaker-token'}
    grants = [{'resource_type': 'workflow', 'resource_key': k, 'operation': 'submit', 'field_keys': list(v)} for k, v in REQUIRED.items()]
    with TestClient(app) as client:
        response = client.post('/api/channels', headers=auth, json={'title': 'Translation test', 'channel_key': 'channel_test_123456789', 'capabilities': grants})
        assert response.status_code == 201
        key = response.json()['channel']['channel_id']
        path = '/ws/channels/' + key
        with client.websocket_connect(path) as es, client.websocket_connect(path) as es2, client.websocket_connect(path) as fr:
            for listener, lang in [(es, 'es'), (es2, 'es'), (fr, 'fr')]:
                listener.send_json({'type': 'hello', 'role': 'listener', 'language': lang})
                assert receive_kind(listener, 'snapshot')['channel']['translation_enabled'] is True
            with client.websocket_connect(path) as speaker:
                speaker.send_json({'type': 'hello', 'role': 'speaker', 'access_token': 'speaker-token'})
                receive_kind(speaker, 'snapshot')
                speaker.send_json({'type': 'start_audio'})
                receive_kind(speaker, 'audio_started')
                for _ in range(2):
                    for _ in range(10):
                        speaker.send_bytes(b'\0' * 4800)
                    speaker.send_json({'type': 'commit_audio'})
                # Both originals arrive independently of translation.
                assert receive_kind(es, 'segment_added')['segment']['sequence'] == 1
                assert receive_kind(es, 'segment_added')['segment']['sequence'] == 2
                speaker.send_json({'type': 'stop_audio'})
                receive_kind(speaker, 'audio_stopped')
                for listener, lang in [(es, 'es'), (es2, 'es'), (fr, 'fr')]:
                    seen = set()
                    for _ in range(4):
                        event = receive_kind(listener, 'segment_updated')
                        if lang in event['segment']['captions']:
                            seen.add(event['segment']['sequence'])
                        if seen == {1, 2}:
                            break
                    assert seen == {1, 2}
                # Finalization signal follows the last translated caption.
                assert receive_kind(es, 'transcription_status')['stage'] == 'audio_finalized'
                snapshot = client.get('/api/channels/' + key).json()
                assert all({'es', 'fr'} <= set(segment['captions']) for segment in snapshot['segments'])
                assert len(calls) == 2  # two languages, three listeners, two segments
                assert all(len(json.loads(c['input'])['segments']) == 2 for c in calls)
                client.portal.call(app.state.credits.flush)
                assert len(studio.calls) == 1
                history = studio.calls[0]['records']['sermo_usage_history']
                usage = history['usage_payload_json']
                assert usage['translation_requests'] == 2 and usage['pending_translations'] == 0
                assert usage['translation_cost_usd'] == '0.000582000000'
                assert history['credits_settled'] == '0.001148666667'
                assert studio.balance_row['available_credits'] == '9.998851333333'
                assert usage['status'] == 'finalized' and usage['usage_complete']
                # Switching after Stop cannot create new provider charges.
                es.send_json({'type': 'select_language', 'language': 'de'})
                receive_kind(es, 'presence')
                assert len(calls) == 2
                assert len(client.portal.call(app.state.credits._entries)) == 1


@pytest.mark.asyncio
async def test_credit_translation_reservation_and_recovery(tmp_path):
    studio = Studio()
    meter, service = setup(tmp_path, studio)
    key = await record(meter, service, finalize=False)
    reservation = service.reserve_translation(key, Decimal('1'))
    assert reservation == Decimal('1')
    assert service.reserve_translation(key, Decimal('11')) is None
    assert service.translation_reservations[key] == Decimal('1')
    service.release_translation(key, reservation)
    assert service.translation_reservations[key] == 0
    meter.bind_segment('channel', 1, key)
    meter.translation_queued('channel', 1)
    await meter.translation_started(key)
    # Recover a checkpoint with an unresolved provider operation; charge only
    # known transcription cost and preserve incomplete usage metadata.
    _, recovered = setup(tmp_path, studio)
    await recovered.flush()
    history = studio.calls[0]['records']['sermo_usage_history']
    assert history['session_status'] == 'recovered'
    assert not history['usage_complete'] and history['cost_status'] == 'partial'
    assert history['usage_payload_json']['pending_translations'] == 1
    assert Decimal(history['credits_settled']) > 0


@pytest.mark.asyncio
async def test_language_cap_and_no_historical_billing(tmp_path):
    store = Store()
    store.ensure_studio_speaker(OWNER)
    channel = store.create_channel(OWNER, 'Title', '', 'Speaker', 'en')['channel_id']
    hub = LiveHub('', False)
    meter, credits = setup(tmp_path, Studio())
    service = TranslationService(store, hub, 'fake', 'gpt-5-mini', True, 2, usage=meter, credits=credits, buffer_seconds=0)
    old = store.append_segment(channel, 'Old text', 'en')
    service.submit(channel, old, 'en', 'es')
    assert not service.pending
    balance = await credits.authorize(OWNER, 'speaker-token', channel)
    key = await meter.start_session(OWNER, channel)
    await credits.begin(OWNER, 'speaker-token', key, balance)
    segment = store.append_segment(channel, 'New text', 'en')
    meter.bind_segment(channel, segment['sequence'], key)
    for language in ('en', 'es', 'es', 'fr', 'de'):
        service.submit(channel, segment, 'en', language)
    assert {p[2] for p in service.pending} == {'es', 'fr'}
    await service.drain(key)  # no live demand: no provider requests
    assert not service.pending and meter.sessions[key]['pending_translations'] == 0
    service.submit(channel, segment, 'en', 'es')
    assert not service.pending


@pytest.mark.asyncio
async def test_terra_cache_write_cost_and_missing_metadata(tmp_path):
    meter = UsageMeter(LiveHub('', False), text_model=TEXT_MODEL, journal_dir=tmp_path)
    key = await meter.start_session(OWNER, 'channel')
    body = {'model': TEXT_MODEL, 'usage': {'input_tokens': 12000, 'output_tokens': 100,
            'input_tokens_details': {'cached_tokens': 4000, 'cache_write_tokens': 7000,
                                     'cache_write_tokens_details': {'ttl_30m_tokens': 3000, 'ttl_12h_tokens': 4000}}}}
    counts = translation_usage(body, TEXT_MODEL)
    await meter.add(OWNER, utc_month(), channel_id='channel', event_type='translation_request', session_id=key,
                    translation_requests=1, translation_responses=1, **counts)
    assert meter.sessions[key]['translation_cost_usd'] == '0.015450000000'
    body['usage']['input_tokens_details'].pop('cache_write_tokens')
    counts = translation_usage(body, TEXT_MODEL)
    assert counts['translation_usage_missing'] == 1
    await meter.add(OWNER, utc_month(), channel_id='channel', event_type='translation_request', session_id=key,
                    translation_requests=1, translation_responses=1, **counts)
    assert meter.sessions[key]['translation_cost_usd'] == '0.015450000000'
    assert meter.sessions[key]['cost_status'] == 'partial'
    assert not meter.sessions[key]['usage_complete']
