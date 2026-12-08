import asyncio
import logging
from copy import deepcopy
from decimal import Decimal

from app.liveHub import LiveHub
from app.usageMeter import UsageMeter, utc_month
from app.roomUsage import RoomUsage
from app.settlementReadiness import audit_room_settlement


async def example(model='gpt-5-mini', simulated=False, duration=60):
    meter = UsageMeter(LiveHub('', False), text_model=model, simulated=simulated)
    key = await meter.start_session('org:owner', 'room')
    await meter.add('org:owner', utc_month(), channel_id='room', session_id=key, event_type='transcription_audio', audio_bytes=2880000)
    if duration is not None:
        await meter.record_turn('org:owner', 'room', {'usage': {'seconds': duration}}, session_id=key)
    counts = dict(translation_requests=1, translation_responses=1, translation_input_tokens=1000, translation_cached_input_tokens=200, translation_output_tokens=300)
    if model == 'gpt-6.1-terra':
        counts.update(translation_cache_write_30m_tokens=100, translation_cache_write_12h_tokens=50)
    await meter.add('org:owner', utc_month(), channel_id='room', session_id=key, event_type='translation_request', provider_model=model, **counts)
    await meter.finish_session(key)
    return meter, deepcopy(meter.sessions[key])


def test_provider_seconds_and_tokens_at_cost():
    _, row = asyncio.run(example(duration=30))
    report = audit_room_settlement([row])
    assert report['state'] == 'candidate', report
    assert Decimal(report['transcription_usd']) == Decimal('0.0085')
    assert Decimal(report['translation_usd']) == Decimal('0.000805')
    assert report['automatic_debit'] is False


def test_terra_cache_write_rates():
    _, row = asyncio.run(example('gpt-6.1-terra'))
    report = audit_room_settlement([row])
    assert report['state'] == 'candidate', report
    assert Decimal(report['translation_usd']) == Decimal('0.002410')


def test_pcm_estimate_never_becomes_candidate():
    _, row = asyncio.run(example(duration=None))
    report = audit_room_settlement([row])
    assert report['state'] == 'review_required'
    assert report['provider_cost_usd'] is None


def test_duplicate_simulated_and_partial_are_not_billable():
    _, row = asyncio.run(example())
    assert audit_room_settlement([row, row])['state'] == 'review_required'
    assert audit_room_settlement([row], simulated=True)['state'] == 'review_required'
    row['usage_complete'] = False
    assert audit_room_settlement([row])['state'] == 'review_required'


def test_meter_mismatch_and_unknown_rates():
    _, row = asyncio.run(example())
    bad = deepcopy(row)
    bad['provider_cost_usd'] = '1'
    assert audit_room_settlement([bad])['state'] == 'review_required'
    bucket = next(b for b in row['buckets'] if b['event_type'] == 'translation_request')
    bucket['provider_model'] = 'unknown-model'
    assert audit_room_settlement([row])['state'] == 'review_required'


def test_room_audit_does_not_change_studio_payload(caplog):
    async def run():
        meter, _ = await example()
        room = RoomUsage(meter, 'room')
        first = await room.snapshot(final=True)
        assert 'policy' not in first and 'automatic_debit' not in first
        assert first == await room.snapshot(final=True)
    with caplog.at_level(logging.INFO, logger='uvicorn.error'):
        asyncio.run(run())
    logs = [r for r in caplog.records if '[sermo-settlement-shadow]' in r.message]
    assert len(logs) == 1 and 'candidate' in logs[0].message
