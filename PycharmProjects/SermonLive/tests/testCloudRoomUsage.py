import asyncio
from types import SimpleNamespace

from app.roomUsage import RoomUsage
from app.channelStore import Store


def test_checkpoint_reuses_meter_and_deduplicates_revisions():
    async def check():
        old = {'event_key': 'a', 'channel_key': 'room', 'audio_bytes': 48000}
        current = {'event_key': 'a', 'channel_key': 'room', 'event_type': 'usage_session',
                   'status': 'finalized', 'usage_complete': True, 'audio_bytes': 96000,
                   'provider_audio_seconds': '1.5', 'provider_cost_usd': '0.01',
                   'translation_requests': 2, 'translation_responses': 2,
                   'translation_input_tokens': 100, 'translation_output_tokens': 30,
                   'buckets': [{'target_language': 'es', 'translation_requests': 2}]}
        unrelated = {'event_key': 'b', 'channel_key': 'other', 'audio_bytes': 999999}
        meter = SimpleNamespace(lock=asyncio.Lock(), memory={'a': old, 'b': unrelated},
                                pending={'a': old}, sessions={'a': current}, simulated=False)
        room = RoomUsage(meter, 'room')
        room.presence(10)
        room.presence(3)
        data = await room.snapshot(final=True)
        assert data['audio_seconds_forwarded'] == 2
        assert data['transcription_provider_seconds'] == 1.5
        assert data['translation_requests'] == 2
        assert data['translation_language_requests'] == {'es': 2}
        assert data['estimated_provider_cost_usd'] == '0.01'
        assert data['peak_listeners'] == 10
        assert data['audio_seconds_committed'] is None
        assert data['usage_complete'] is True
        current['audio_bytes'] = 48000
        assert await room.snapshot() == data
    asyncio.run(check())


def test_room_finalization_gate_preserves_store_owner_and_rejects_new_audio():
    state = Store()
    state.ensure_verified_speaker('speaker@example.test', 'Speaker')
    key = state.create_channel('speaker@example.test', 'Test', '', 'Speaker', 'en')['channel_id']
    assert state.channel_owner(key) == 'speaker@example.test'
    state.closing.add(key)
    assert not state.begin_audio(key)
    try:
        state.append_segment(key, 'text', 'en')
    except ValueError:
        pass
    else:
        raise AssertionError('Closing room accepted new segment')
    assert state.set_status(key, 'ended')['status'] == 'ended'
