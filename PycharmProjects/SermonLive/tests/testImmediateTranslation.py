"""Default translation dispatch does not intentionally sleep or split queued batches."""
import asyncio

import pytest

from app.channelStore import Store
from app.liveHub import LiveHub
from app.translationService import TranslationService


@pytest.mark.asyncio
async def test_immediate_dispatch_and_natural_backlog_batching(monkeypatch):
    store = Store()
    owner = 'speaker@example.test'
    store.ensure_studio_speaker(owner)
    channel = store.create_channel(owner, 'Title', '', 'Speaker', 'en')['channel_id']
    service = TranslationService(store, LiveHub('', False), 'fake', 'gpt-6.1-terra', True, 4)
    assert service.buffer_seconds == 0
    entered, release, second = asyncio.Event(), asyncio.Event(), asyncio.Event()
    batches = []

    async def translate(group, batch, source_language):
        batches.append([segment['sequence'] for segment in batch])
        if len(batches) == 1:
            entered.set()
            await release.wait()
        else:
            second.set()

    monkeypatch.setattr(service, '_translate_batch', translate)
    try:
        first = store.append_segment(channel, 'First sentence.', 'en')
        service.submit(channel, first, 'en', 'es')
        # No stop, no full batch: the first request must dispatch immediately.
        await asyncio.wait_for(entered.wait(), timeout=0.5)
        assert batches == [[1]]
        for text in ('Second sentence.', 'Third sentence.'):
            segment = store.append_segment(channel, text, 'en')
            service.submit(channel, segment, 'en', 'es')
            service.submit(channel, segment, 'en', 'es')  # duplicate demand
        assert batches == [[1]]
        release.set()
        await asyncio.wait_for(second.wait(), timeout=0.5)
        await asyncio.gather(*list(service.tasks))
        assert batches == [[1], [2, 3]]
        assert not service.pending
    finally:
        release.set()
        tasks = list(service.tasks)
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
