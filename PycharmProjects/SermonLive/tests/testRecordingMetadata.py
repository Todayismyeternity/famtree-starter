import json
from datetime import datetime
from uuid import uuid4

import httpx
from fastapi.testclient import TestClient
from app.channelStore import Store
from app.serverApp import create_app
from app.studioAdapter import StudioAdapter
from testStudioIntegrationBoundary import settings, verified, grants


def test_metadata_creation_grants_retry_and_private_access():
    calls = []
    def submit(request):
        calls.append(json.loads(request.content))
        return httpx.Response(201, json={'record_ref': str(uuid4())})
    adapter = StudioAdapter('https://api.integribyte.io', 'test-installation', True,
                            transport=httpx.MockTransport(submit))
    key = 'metadata_channel_123456789'
    auth = {'Authorization': 'Bearer verified-test-token'}
    metadata = {'sermon_series': 'Abiding', 'sermon_category': 'bible_study',
                'description': 'Message description', 'church_name': 'Church', 'location_name': 'Amarillo'}
    allowed = grants()
    for grant in allowed:
        if grant['resource_key'] == 'sermon_channels':
            grant['field_keys'] += list(metadata)
    data = {'title': 'Message', 'channel_key': key, 'capabilities': allowed, **metadata}
    with TestClient(create_app(settings=settings(True), studio_verifier=verified, studio=adapter)) as client:
        assert client.post('/api/channels', json={**data, 'sermon_category': 'invalid'}, headers=auth).status_code == 422
        assert client.post('/api/channels', json={**data, 'capabilities': grants()}, headers=auth).status_code == 503
        assert not calls
        assert client.post('/api/channels', json=data, headers=auth).status_code == 201
        assert all(calls[0]['payload_json'][k] == v for k, v in metadata.items())
        assert 'recording_started_at' not in calls[0]['payload_json']
        assert client.post('/api/channels', json=data, headers=auth).status_code == 201
        assert len(calls) == 1
        assert client.post('/api/channels', json={**data, 'church_name': 'Different'}, headers=auth).status_code == 409
        assert not (metadata.keys() & client.get(f'/api/channels/{key}').json().keys())
        assert client.get(f'/api/channels/{key}/archive').status_code == 401
        assert client.get(f'/api/channels/{key}/archive', headers={'Authorization': 'Bearer other-token'}).status_code == 403
        assert client.get(f'/api/channels/{key}/archive', headers=auth).json()['recording_metadata'] == metadata
        with client.websocket_connect(f'/ws/channels/{key}') as socket:
            socket.send_json({'type': 'hello', 'role': 'listener'})
            while True:
                msg = socket.receive_json()
                if msg['type'] == 'snapshot':
                    assert not (metadata.keys() & msg['channel'].keys())
                    break


def test_clock_excludes_pause_setup_drain_and_repeat_end():
    store = Store()
    store.ensure_verified_speaker('speaker@example.com', 'Speaker')
    key = store.create_channel('speaker@example.com', 'Title', '', 'Speaker', 'en')['channel_id']
    assert store.recording_metadata(key) == {}
    assert store.begin_audio(key)
    assert store.recording_metadata(key) == {}  # no accepted audio yet
    for _ in range(29):
        store.record_audio_frame(key, 9600)  # 5.8 seconds
    first = store.recording_metadata(key)['recording_started_at']
    store.finish_audio(key)
    store.set_status(key, 'paused')
    store.record_audio_frame(key, 9600)  # ignored outside an active claim
    assert store.recording_metadata(key)['recording_duration_seconds'] == 5
    store.set_status(key, 'live')
    assert store.begin_audio(key)
    for _ in range(24):
        store.record_audio_frame(key, 9600)  # 4.8 seconds
    store.finish_audio(key)
    store.set_status(key, 'ended')
    metadata = store.recording_metadata(key)
    assert metadata['recording_duration_seconds'] == 10
    assert metadata['recording_started_at'] == first
    assert datetime.fromisoformat(first).utcoffset().total_seconds() == 0
    assert datetime.fromisoformat(metadata['recording_ended_at']).utcoffset().total_seconds() == 0
    store.set_status(key, 'ended')
    assert store.recording_metadata(key) == metadata
    assert '_recording_metadata' not in store.channel(key)
    assert '_recorded_pcm_bytes' not in store.channel(key)
    # Existing deletion clears the private metadata along with the channel.
    with store.lock:
        store.channels.pop(key)
    assert store.recording_metadata(key) == {}


def test_failed_or_unused_audio_never_invents_duration():
    store = Store()
    store.ensure_verified_speaker('speaker@example.com', 'Speaker')
    key = store.create_channel('speaker@example.com', 'Title', '', 'Speaker', 'en')['channel_id']
    assert store.begin_audio(key)
    store.finish_audio(key)
    store.set_status(key, 'ended')
    assert store.recording_metadata(key) == {}


def test_websocket_capture_metadata_excludes_paused_audio(monkeypatch):
    monkeypatch.setenv('SERMON_METER_TEST_MODE', 'true')
    auth = {'Authorization': 'Bearer verified-test-token'}
    with TestClient(create_app(settings=settings(), studio_verifier=verified)) as client:
        result = client.post('/api/channels', json={'title': 'Offline recording'}, headers=auth)
        assert result.status_code == 201
        key = result.json()['channel']['channel_id']
        def receive_until(socket, kind):
            for _ in range(100):
                event = socket.receive_json()
                if event['type'] == kind:
                    return event
            raise AssertionError(f'No {kind} event')
        with client.websocket_connect(f'/ws/channels/{key}') as socket:
            socket.send_json({'type': 'hello', 'role': 'speaker', 'access_token': 'verified-test-token'})
            receive_until(socket, 'snapshot')
            for count in (5, 6):
                socket.send_json({'type': 'start_audio'})
                receive_until(socket, 'audio_started')
                for _ in range(count):
                    socket.send_bytes(b'\x00\x00' * 4800)  # 0.2 s each
                socket.send_json({'type': 'stop_audio'})
                receive_until(socket, 'audio_stopped')
                assert client.post(f'/api/channels/{key}/status', json={'status': 'paused'}, headers=auth).status_code == 200
                assert client.post(f'/api/channels/{key}/status', json={'status': 'live'}, headers=auth).status_code == 200
        assert client.post(f'/api/channels/{key}/status', json={'status': 'ended'}, headers=auth).status_code == 200
        metadata = client.get(f'/api/channels/{key}/archive', headers=auth).json()['recording_metadata']
        assert metadata['recording_duration_seconds'] == 2
        assert datetime.fromisoformat(metadata['recording_started_at']) <= datetime.fromisoformat(metadata['recording_ended_at'])
        assert not set(metadata).intersection(client.get(f'/api/channels/{key}').json())
