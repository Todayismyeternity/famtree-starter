"""Provider-duration reconciliation without an artificial allowance."""
import json
from decimal import Decimal

import pytest

from app.liveHub import LiveHub
from app.usageMeter import AudioUsageBuffer, UsageMeter, utc_month


@pytest.mark.asyncio
async def test_actual_session_replay_and_monthly(tmp_path):
    owner = 'org:speaker'
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path, show_provider_costs=True)
    buffer = AudioUsageBuffer(meter, 'channel')
    await buffer.start(owner)
    session_id = buffer.session_id
    for i, seconds in enumerate([2, 2, 2, 2, 2, 1]):
        await meter.record_turn(owner, 'channel', {'item_id': f'turn-{i}', 'usage': {'seconds': seconds}}, session_id=session_id)
    # Provider usage can be available before the local PCM flush.
    path, = tmp_path.rglob('*.json')
    assert json.loads(path.read_text())['provider_cost_usd'] == '0.003116666667'
    await buffer.add(owner, 405504)
    await buffer.finish_session()
    row = json.loads(path.read_text())
    assert row['audio_duration_seconds'] == '8.448000000000'
    assert row['provider_audio_seconds'] == '11.000000000000'
    assert row['duration_cost_bases'] == ['provider_reported']
    assert row['estimated_billable_audio_seconds'] == '11.000000000000'
    assert row['base_provider_cost_usd'] == '0.003116666667'
    assert row['provider_cost_usd'] == '0.003116666667'
    assert row['credits_consumed'] is None
    restarted = UsageMeter(LiveHub('', False), journal_dir=tmp_path, show_provider_costs=True)
    summary = await restarted.snapshot(owner)
    assert summary['event_count'] == 1 and summary['transcription_seconds'] == 8.448
    assert summary['estimated_provider_cost']['total_usd'] == row['provider_cost_usd']
    assert summary['estimated_billable_audio_seconds'] == row['estimated_billable_audio_seconds']
    assert json.loads(path.read_text()) == row


@pytest.mark.asyncio
async def test_local_fallback_missing_metadata_is_partial(tmp_path):
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path, show_provider_costs=True)
    buffer = AudioUsageBuffer(meter, 'channel')
    await buffer.add('owner', 48000)
    await meter.record_turn('owner', 'channel', {'item_id': 'turn'}, session_id=buffer.session_id)
    await buffer.finish_session()
    row = json.loads(next(tmp_path.rglob('*.json')).read_text())
    assert row['estimated_billable_audio_seconds'] == '1.000000000000'
    assert row['provider_cost_usd'] == '0.000283333333'
    assert row['cost_status'] == 'partial'
    assert not row['usage_complete']


@pytest.mark.asyncio
async def test_failed_start_does_not_poison_monthly_usage(tmp_path):
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path, show_provider_costs=True)
    session_id = await meter.start_session('owner', 'failed-channel')
    await meter.add('owner', utc_month(), channel_id='failed-channel', session_id=session_id,
                    event_type='transcription_session', operation_status='failed', transcription_sessions=1, transcription_session_failures=1)
    await meter.finish_session(session_id)
    buffer = AudioUsageBuffer(meter, 'channel')
    await buffer.add('owner', 48000)
    await buffer.finish_session()
    summary = await meter.snapshot('owner')
    assert summary['usage_complete'] and summary['transcription_session_failures'] == 1
    assert summary['estimated_provider_cost']['total_usd'] == '0.000283333333'


@pytest.mark.asyncio
async def test_legacy_session_remains_unadjusted(tmp_path):
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path, show_provider_costs=True)
    buffer = AudioUsageBuffer(meter, 'channel')
    await buffer.add('owner', 2880000)
    await buffer.finish_session()
    path, = tmp_path.rglob('*.json')
    row = json.loads(path.read_text())
    row.pop('cost_policy_version')
    path.write_text(json.dumps(row))
    summary = await meter.snapshot('owner')
    assert summary['estimated_provider_cost']['total_usd'] == '0.017000000000'


@pytest.mark.asyncio
async def test_provider_duration_lower_than_local_supersedes_estimate(tmp_path):
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path, show_provider_costs=True)
    buffer = AudioUsageBuffer(meter, 'channel')
    await buffer.add('owner', 480000)
    await meter.record_turn('owner', 'channel', {'item_id': 'turn', 'usage': {'seconds': 8}}, session_id=buffer.session_id)
    path, = tmp_path.rglob('*.json')
    assert json.loads(path.read_text())['estimated_billable_audio_seconds'] == '10.000000000000'
    await buffer.finish_session()
    row = json.loads(path.read_text())
    assert row['audio_duration_seconds'] == '10.000000000000'
    assert row['estimated_billable_audio_seconds'] == '8.000000000000'
    assert row['provider_cost_usd'] == '0.002266666667'
    assert row['duration_cost_bases'] == ['provider_reported']
