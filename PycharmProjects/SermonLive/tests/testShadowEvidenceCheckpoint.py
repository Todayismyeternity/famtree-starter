import asyncio
from copy import deepcopy
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from app.roomUsage import RoomUsage
from app.serverApp import create_app
from testStudioIntegrationBoundary import settings


def meter(entries, enabled=True):
    return SimpleNamespace(lock=asyncio.Lock(), memory={}, pending={}, sessions={}, simulated=False,
                           capture_evidence=enabled, provider_observations={'room': entries})


@pytest.mark.asyncio
async def test_checkpoint_has_fixed_upper_bound_and_preserves_every_observation():
    entries = [{'provider_request_id': f'req_{i}', 'region': 'unknown', 'review_reasons': ['processing_region_missing']} for i in range(130)]
    room = RoomUsage(meter(entries), 'room')
    data = await room.snapshot()
    meta = deepcopy(room.evidence_checkpoint)
    assert meta['count'] == 130 and not meta['final'] and not meta['chargeable']
    assert 'shadow_evidence_checkpoint' not in data and 'settlement_evidence' not in data
    entries.append({'provider_request_id': 'req_late'})
    result = []
    for offset, end in [(0, 64), (64, 128), (128, 130)]:
        page = await room.evidence_page(meta['epoch'], offset, end)
        result.extend(page['entries'])
    assert result == entries[:130]
    result[0]['region'] = 'edited'
    assert entries[0]['region'] == 'unknown'
    with pytest.raises(ValueError):
        await room.evidence_page(meta['epoch'], 130, 131)
    await room.snapshot()
    assert room.evidence_checkpoint['count'] == 131


@pytest.mark.asyncio
async def test_invalid_ranges_and_epoch_are_rejected():
    room = RoomUsage(meter([{}] * 65), 'room')
    await room.snapshot()
    for epoch, offset, end in [('wrong', 0, 1), (room.evidence_epoch, -1, 1), (room.evidence_epoch, 0, 65), (room.evidence_epoch, 1, 1)]:
        with pytest.raises(ValueError):
            await room.evidence_page(epoch, offset, end)


@pytest.mark.asyncio
async def test_disabled_capture_has_no_page():
    room = RoomUsage(meter([], False), 'room')
    await room.snapshot()
    assert room.evidence_checkpoint is None
    with pytest.raises(ValueError):
        await room.evidence_page(room.evidence_epoch, 0, 1)


def test_local_runtime_rejects_private_evidence_route(monkeypatch):
    monkeypatch.delenv('SERMO_ROOM_KEY', raising=False)
    client = TestClient(create_app(settings=settings()))
    assert client.get('/internal/room-shadow-evidence', params={'epoch': 'x', 'offset': 0, 'end': 1}).status_code == 404
