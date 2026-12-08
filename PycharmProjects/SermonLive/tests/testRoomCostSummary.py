from decimal import Decimal
from copy import deepcopy

import pytest

from app.roomUsage import RoomUsage
from app.roomCostSummary import build_room_cost_summary
from app.liveHub import LiveHub
from app.usageMeter import UsageMeter, utc_month, translation_usage


async def example(model="gpt-6-luna", duration=60):
    meter = UsageMeter(LiveHub("", False), text_model=model)
    key = await meter.start_session("org:owner", "room")
    await meter.add("org:owner", utc_month(), channel_id="room", session_id=key, event_type="transcription_audio", audio_bytes=2880000)
    if duration is not None:
        await meter.record_turn("org:owner", "room", {"usage": {"seconds": duration}}, session_id=key)
    body = {"model": model, "usage": {"input_tokens": 1000, "output_tokens": 300, "input_tokens_details": {"cached_tokens": 200, "cache_write_tokens": 0, "cache_write_tokens_details": {"ttl_30m_tokens": 0, "ttl_12h_tokens": 0}}}}
    await meter.add("org:owner", utc_month(), channel_id="room", session_id=key, event_type="translation_request", provider_model=model, translation_requests=1, translation_responses=1, **translation_usage(body))
    await meter.finish_session(key)
    return meter, deepcopy(meter.sessions[key])


@pytest.mark.asyncio
async def test_luna_and_transcription_both_in_final_summary_not_wire_payload():
    meter, _ = await example('gpt-6-luna')
    room = RoomUsage(meter, 'room')
    await room.snapshot()
    assert room.cost_summary is None
    data = await room.snapshot(final=True)
    report = room.cost_summary
    assert report['state'] == 'estimated', report
    assert Decimal(report['transcription_usd']) == Decimal('0.017')
    assert Decimal(report['translation_usd']) == Decimal('0.000232')
    assert Decimal(report['estimated_total_usd']) == Decimal('0.017232')
    assert report['credits_deducted_usd'] == '0'
    assert report['chargeable'] is False
    assert 'cost_summary' not in data
    frozen = deepcopy(report)
    await room.snapshot(final=True)
    assert room.cost_summary == frozen


@pytest.mark.asyncio
async def test_partial_duration_stays_nonchargeable():
    meter, _ = await example('gpt-6-luna', duration=None)
    room = RoomUsage(meter, 'room')
    await room.snapshot(final=True)
    assert room.cost_summary['state'] == 'partial_estimate'
    assert Decimal(room.cost_summary['translation_usd']) == Decimal('0.000232')
    assert room.cost_summary['credits_deducted_usd'] == '0'


@pytest.mark.asyncio
async def test_simulated_and_missing_component_never_turn_into_zero_estimate():
    _, row = await example('gpt-6-luna')
    row['translation_cost_usd'] = None
    report = build_room_cost_summary([row], {'state': 'review_required', 'reasons': ['usage_incomplete']})
    assert report['translation_usd'] is None
    assert report['estimated_total_usd'] is None
    assert report['state'] == 'partial_estimate'
    assert build_room_cost_summary([row], None, simulated=True)['state'] == 'unavailable'
    assert build_room_cost_summary([], None)['estimated_total_usd'] is None


@pytest.mark.asyncio
async def test_inconsistent_totals_are_not_displayed():
    _, row = await example('gpt-6-luna')
    row['provider_cost_usd'] = '100'
    result = build_room_cost_summary([row], None)
    assert result['state'] == 'unavailable'
    assert result['estimated_total_usd'] is None
    assert build_room_cost_summary([row], {'state': 'review_required', 'reasons': ['meter_cost_mismatch']})['transcription_usd'] is None
