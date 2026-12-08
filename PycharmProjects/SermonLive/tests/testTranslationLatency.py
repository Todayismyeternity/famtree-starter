"""Regression tests for translation dispatch, connection pooling and diagnostics."""
import asyncio
import json
import logging

import httpx
import pytest

from app.channelStore import Store
from app.liveHub import LiveHub
from app.translationService import TranslationService
from app.usageMeter import UsageMeter


class SlowSourceHub(LiveHub):
    def __init__(self):
        super().__init__('', False)
        self.source_entered = asyncio.Event()
        self.release_source = asyncio.Event()
        self.events = []

    def demand(self, channel):
        return {'es'}

    async def publish(self, channel, payload):
        if payload['type'] == 'segment_added':
            self.source_entered.set()
            await self.release_source.wait()
        self.events.append(payload['type'])


def make_channel():
    store = Store()
    owner = 'org:speaker'
    store.ensure_studio_speaker(owner)
    channel = store.create_channel(owner, 'Title', 'John 15', 'Speaker', 'en')['channel_id']
    return store, channel


def result_for(request, model='gpt-6.1-terra'):
    payload = json.loads(request.content)
    items = json.loads(payload['input'])['segments']
    return httpx.Response(200, json={'id': 'test', 'model': model, 'status': 'completed',
        'usage': {'input_tokens': 120, 'output_tokens': 20, 'input_tokens_details': {'cached_tokens': 0, 'cache_write_tokens': 0}, 'output_tokens_details': {'reasoning_tokens': 0}},
        'output': [{'content': [{'type': 'output_text', 'text': json.dumps({'translations': [{'sequence': i['sequence'], 'text': 'Hola'} for i in items]})}]}]})


@pytest.mark.asyncio
async def test_provider_dispatch_overlaps_source_delivery_without_reordering():
    store, channel = make_channel()
    hub = SlowSourceHub()
    provider_entered = asyncio.Event()
    async def handle(request):
        provider_entered.set()
        return result_for(request)
    service = TranslationService(store, hub, 'fake', 'gpt-6.1-terra', True, 4)
    service._client = httpx.AsyncClient(transport=httpx.MockTransport(handle))
    segment = store.append_segment(channel, 'Hello.', 'en')
    broadcast = asyncio.create_task(service.publish_source(channel, segment, 'en'))
    try:
        await asyncio.wait_for(hub.source_entered.wait(), 1)
        await asyncio.wait_for(provider_entered.wait(), 1)
        # API response is available while the original broadcast is blocked.
        assert not broadcast.done()
        assert 'segment_updated' not in hub.events
        hub.release_source.set()
        await asyncio.wait_for(broadcast, 1)
        await asyncio.wait_for(asyncio.gather(*list(service.tasks)), 1)
        assert hub.events == ['segment_added', 'segment_updated']
        assert store.channel(channel)['segments'][0]['captions']['es']['text'] == 'Hola'
        assert not service._enqueued_at and not service._source_delivery
    finally:
        hub.release_source.set()
        await asyncio.gather(broadcast, *list(service.tasks), return_exceptions=True)
        await service.close()


@pytest.mark.asyncio
@pytest.mark.parametrize('model,effort', [('gpt-6.1-terra', 'none'), ('gpt-5-mini', 'minimal')])
async def test_pool_context_and_latency_metrics(monkeypatch, caplog, model, effort):
    store, channel = make_channel()
    hub = LiveHub('', False)
    service = TranslationService(store, hub, 'fake', model, True, 4)
    requests, clients = [], []
    original = httpx.AsyncClient
    def handle(request):
        requests.append(json.loads(request.content))
        return result_for(request, model)
    def build(**kwargs):
        client = original(**kwargs, transport=httpx.MockTransport(handle))
        clients.append(client)
        return client
    monkeypatch.setattr(httpx, 'AsyncClient', build)
    caplog.set_level(logging.INFO, logger='uvicorn.error')
    old = ' '.join('word' + str(i) for i in range(180))
    store.append_segment(channel, old, 'en')
    try:
        for text in ('First.', 'Second.'):
            segment = store.append_segment(channel, text, 'en')
            service.submit(channel, segment, 'en', 'es')
            await asyncio.gather(*list(service.tasks))
        assert len(requests) == 2 and len(clients) == 1
        assert all(r['reasoning']['effort'] == effort and r['store'] is False and r['text']['format']['strict'] for r in requests)
        assert all(len(json.loads(r['input'])['preceding_context'].split()) <= 50 for r in requests)
        assert json.loads(requests[0]['input'])['preceding_context'] == ' '.join(old.split()[-50:])
        assert all('prompt_cache_options' in r for r in requests) == model.startswith('gpt-6')
        logs = [json.loads(record.message[record.message.index('{'):]) for record in caplog.records if '[sermo-translation-latency] model=' in record.message]
        assert len(logs) == 2
        for log in logs:
            assert log['outcome'] == 'completed' and log['published'] == 1
            assert log['translation_input_tokens'] == 120 and log['translation_output_tokens'] == 20
            assert log['reasoning_tokens'] == 0
            for key in ('queue_wait_ms', 'slot_wait_ms', 'pre_request_checkpoint_ms', 'provider_response_ms', 'post_response_checkpoint_ms', 'source_publish_wait_ms', 'caption_publish_ms', 'total_translation_latency_ms'):
                assert log[key] >= 0
        assert not service._enqueued_at
    finally:
        await service.close()
    assert clients[0].is_closed and service._client is None


@pytest.mark.asyncio
async def test_provider_failure_logs_latency_and_releases_queue(caplog):
    store, channel = make_channel()
    service = TranslationService(store, LiveHub('', False), 'fake', 'gpt-6.1-terra', True, 4)
    service._client = httpx.AsyncClient(transport=httpx.MockTransport(lambda request: httpx.Response(503)))
    caplog.set_level(logging.INFO, logger='uvicorn.error')
    try:
        segment = store.append_segment(channel, 'Hello.', 'en')
        service.submit(channel, segment, 'en', 'es')
        await asyncio.gather(*list(service.tasks))
        assert not service.pending and not service._enqueued_at
        assert 'es' not in store.channel(channel)['segments'][0]['captions']
        assert any('"outcome":"failed"' in record.message and 'provider_response_ms' in record.message for record in caplog.records)
    finally:
        await service.close()


@pytest.mark.asyncio
async def test_batch_release_uses_one_checkpoint_and_preserves_other_pending_work(tmp_path):
    store, channel = make_channel()
    hub = LiveHub('', False)
    meter = UsageMeter(hub, journal_dir=tmp_path)
    service = TranslationService(store, hub, 'fake', 'gpt-6.1-terra', True, 4, usage=meter)
    key = await meter.start_session('org:speaker', channel)
    batch = []
    for i in range(3):
        segment = store.append_segment(channel, f'Hello {i}.', 'en')
        meter.bind_segment(channel, segment['sequence'], key)
        meter.translation_queued(channel, segment['sequence'])
        service.pending.add((channel, segment['sequence'], 'es'))
        batch.append(segment)
    # One extra queued translation belongs to a different language worker.
    meter.translation_queued(channel, 1)
    service.pending.add((channel, 1, 'fr'))
    revision = meter.sessions[key]['revision']
    await service._release_batch((channel, 'es', key), batch)
    assert meter.sessions[key]['pending_translations'] == 1
    assert meter.sessions[key]['revision'] == revision + 1
    assert service.pending == {(channel, 1, 'fr')}
    await service._release_batch((channel, 'fr', key), batch[:1])
    assert meter.sessions[key]['pending_translations'] == 0
    assert not service.pending
    await service.close()
