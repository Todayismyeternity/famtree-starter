import json
from decimal import Decimal

import pytest

from app.liveHub import LiveHub
from app.usageMeter import UsageMeter, AudioUsageBuffer, utc_month, translation_usage
from app.usagePricing import AUDIO_RATES


@pytest.mark.asyncio
async def test_event_cost_owner_ref_and_history(tmp_path, monkeypatch):
    owner = 'org:owner'
    meter = UsageMeter(LiveHub('redis://unavailable', False), journal_dir=tmp_path,
                       installation_key='test', recording_ref=lambda key: 'record-ref', show_provider_costs=True)
    buffer = AudioUsageBuffer(meter, 'channel-key')
    for _ in range(600):
        await buffer.add(owner, 4800)
    await buffer.flush()
    # Existing events retain original estimates even if a configured rate changes.
    monkeypatch.setitem(AUDIO_RATES, 'gpt-live-transcribe', Decimal('0.020'))
    await meter.add(owner, utc_month(), channel_id='channel-key', event_type='translation_request',
                    target_language='es', provider_model='gpt-5-mini', provider_request_id='mock-provider-id', session_id=buffer.session_id,
                    translation_requests=1, translation_responses=1, translation_input_tokens=600,
                    translation_cached_input_tokens=100, translation_output_tokens=200)
    await buffer.finish_session()
    summary = await meter.snapshot(owner)
    assert summary['audio_bytes'] == 2880000 and summary['transcription_seconds'] == 60
    assert abs(Decimal(summary['estimated_provider_cost']['transcription_usd']) - Decimal('0.017')) < Decimal('0.00000000001')
    assert summary['estimated_provider_cost']['translation_usd'] == '0.000527500000'
    rows = [json.loads(path.read_text()) for path in tmp_path.rglob('*.json')]
    assert len(rows) == 1 and rows[0]['measurement_count'] == 13
    assert rows[0]['status'] == 'finalized' and rows[0]['credits_consumed'] is None
    assert all(row['channel_record_ref'] == 'record-ref' and row['public_user_id'] == 'owner' for row in rows)
    assert all(bucket['audio_rate_per_minute'] == '0.017' for bucket in rows[0]['buckets'] if bucket['event_type'] == 'transcription_audio')
    other_installation = UsageMeter(LiveHub('', False), journal_dir=tmp_path, installation_key='other')
    assert (await other_installation.snapshot(owner))['event_count'] == 0


@pytest.mark.asyncio
async def test_unknown_tokens_and_turn_metadata(tmp_path):
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path, show_provider_costs=True)
    await meter.add('org:owner', utc_month(), translation_requests=1, translation_responses=1,
                    **translation_usage({'usage': {'input_tokens': 40, 'output_tokens': 20}}))
    await meter.record_turn('org:owner', 'channel', {'type': 'conversation.item.input_audio_transcription.completed',
                           'item_id': 'item-1', 'usage': {'type': 'duration', 'seconds': 2.5}})
    rows = [json.loads(path.read_text()) for path in tmp_path.rglob('*.json')]
    translation = next(row for row in rows if row['event_type'] == 'translation_request')
    turn = next(row for row in rows if row['event_type'] == 'transcription_turn')
    assert translation['cached_input_tokens'] is None and translation['provider_cost_usd'] is None
    assert turn['provider_audio_seconds'] == '2.500000000000' and turn['provider_cost_usd'] is None
    summary = await meter.snapshot('org:owner')
    assert summary['transcription_seconds'] == 0 and summary['usage_complete'] is False
    assert summary['estimated_provider_cost']['total_usd'] is None


@pytest.mark.asyncio
async def test_lost_local_acknowledgement(tmp_path, monkeypatch):
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path)
    original = meter._persist
    def lost_ack(row):
        original(row)
        raise OSError('simulated lost acknowledgement')
    monkeypatch.setattr(meter, '_persist', lost_ack)
    await meter.add('org:owner', utc_month(), audio_bytes=48000)
    assert len(meter.pending) == 1
    monkeypatch.setattr(meter, '_persist', original)
    await meter.retry()
    row = await meter.snapshot('org:owner')
    assert row['event_count'] == 1 and row['transcription_seconds'] == 1


@pytest.mark.asyncio
async def test_stop_and_restart(tmp_path):
    owner = 'org:owner'
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path, show_provider_costs=True)
    buffer = AudioUsageBuffer(meter, 'channel')
    await buffer.add(owner, 4800)
    await buffer.finish_session()
    await buffer.finish_session()
    assert buffer.session_bytes == 0
    restarted = UsageMeter(LiveHub('', False), journal_dir=tmp_path, show_provider_costs=True)
    summary = await restarted.snapshot(owner)
    assert summary['audio_bytes'] == 4800 and summary['event_count'] == 1
    assert summary['estimated_provider_cost']['total_usd'] == '0.000028333333'


@pytest.mark.asyncio
async def test_live_log_replay_single_final_json(tmp_path):
    owner = 'org:owner'
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path, show_provider_costs=True)
    buffer = AudioUsageBuffer(meter, 'channel')
    await buffer.start(owner)
    key = buffer.session_id
    await meter.add(owner, utc_month(), channel_id='channel', session_id=key,
                    event_type='transcription_session', transcription_sessions=1)
    for _ in range(5):
        await buffer.add(owner, 243072)
    for i in range(16):
        await meter.record_turn(owner, 'channel', {'type': 'conversation.item.input_audio_transcription.completed',
                              'item_id': f'item-{i}', 'usage': {'seconds': 2}}, session_id=key)
    await buffer.add(owner, 29824)
    path, = tmp_path.rglob('*.json')
    live = json.loads(path.read_text())
    assert live['status'] == 'active' and live['audio_bytes'] == 1215360
    await buffer.finish_session()
    final = json.loads(path.read_text())
    assert len(list(tmp_path.rglob('*.json'))) == 1
    assert final['event_key'] == key and final['status'] == 'finalized'
    assert final['audio_bytes'] == 1245184 and final['transcription_turns'] == 16
    assert final['measurement_count'] == 23
    assert final['audio_duration_seconds'] == '25.941333333333'
    assert final['provider_cost_usd'] == '0.009066666667'
    assert final['credit_status'] == 'not_configured' and final['credits_consumed'] is None
    await buffer.finish_session()
    assert json.loads(path.read_text()) == final
    await buffer.start(owner)
    await buffer.add(owner, 48000)
    await buffer.finish_session()
    assert len(list(tmp_path.rglob('*.json'))) == 2
    assert (await meter.snapshot(owner))['audio_bytes'] == 1293184


@pytest.mark.asyncio
async def test_pending_and_late_translation_same_session(tmp_path):
    owner = 'org:owner'
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path, show_provider_costs=True)
    buffer = AudioUsageBuffer(meter, 'channel')
    await buffer.add(owner, 48000)
    key = buffer.session_id
    meter.bind_segment('channel', 1, key)
    assert meter.translation_queued('channel', 1) == key
    await buffer.finish_session()
    path, = tmp_path.rglob('*.json')
    assert json.loads(path.read_text())['status'] == 'settling'
    for n in range(2):
        if n:
            assert meter.translation_queued('channel', 1) == key
            await meter.translation_started(key)
            assert json.loads(path.read_text())['status'] == 'settling'
        await meter.add(owner, utc_month(), channel_id='channel', session_id=key,
                        event_type='translation_request', translation_requests=1, translation_responses=1,
                        translation_input_tokens=600, translation_cached_input_tokens=100,
                        translation_output_tokens=200)
        await meter.translation_finished(key)
        row = json.loads(path.read_text())
        assert row['status'] == 'finalized' and row['translation_requests'] == n+1
    assert len(list(tmp_path.rglob('*.json'))) == 1
    assert (await meter.snapshot(owner))['translation_requests'] == 2


@pytest.mark.asyncio
async def test_aggregate_disk_retry_replaces_checkpoint_without_double_count(tmp_path, monkeypatch):
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path)
    buffer = AudioUsageBuffer(meter, 'channel')
    await buffer.add('org:owner', 48000)
    original = meter._persist
    def fail(row):
        raise OSError('test outage')
    monkeypatch.setattr(meter, '_persist', fail)
    await buffer.flush()
    await buffer.add('org:owner', 96000)
    await buffer.finish_session()
    assert len(meter.pending) == 1
    monkeypatch.setattr(meter, '_persist', original)
    await meter.retry()
    await meter.retry()
    path, = tmp_path.rglob('*.json')
    row = json.loads(path.read_text())
    assert row['audio_bytes'] == 144000 and row['status'] == 'finalized'
    assert (await meter.snapshot('org:owner'))['transcription_seconds'] == 3
