import json
import time
from uuid import uuid4

import httpx
import pytest
from fastapi.testclient import TestClient

from app.config import Settings
from app.serverApp import create_app
from app.studioAdapter import StudioAdapter, REQUIRED, approved_fields, StudioPersistenceNotConfigured


def settings(sync=False):
    return Settings(redis_url='', require_redis=False, allowed_origins=(),
                    openai_api_key='', transcribe_model='test', translate_model='test',
                    translate_enabled=False, max_translation_languages=1,
                    studio_api_url='https://api.integribyte.io',
                    studio_installation_key='test-installation', studio_sync=sync)


def verified(token):
    if token not in {'verified-test-token', 'other-token'}:
        raise ValueError('Invalid token')
    return {'sub': 'speaker' if token == 'verified-test-token' else 'other', 'oid': 'org', 'sid': 'session', 'exp': int(time.time()) + 300}


def grants():
    return [{'resource_type': 'workflow', 'resource_key': key, 'operation': 'submit',
             'field_keys': sorted(fields)} for key, fields in REQUIRED.items()]


def test_missing_grants():
    with pytest.raises(StudioPersistenceNotConfigured):
        approved_fields([])


def test_verified_temporary_channel():
    with TestClient(create_app(settings=settings(), studio_verifier=verified)) as client:
        assert client.post('/api/channels', json={'title': 'Title'}).status_code == 401
        response = client.post('/api/channels', json={'title': 'Title'},
                               headers={'Authorization': 'Bearer verified-test-token'})
        assert response.status_code == 201
        channel = response.json()['channel']
        assert channel['studio_synced'] is False
        with client.websocket_connect('/ws/channels/' + channel['channel_id']) as socket:
            socket.send_json({'type': 'hello', 'role': 'listener', 'language': 'es'})
            assert any(event['type'] == 'snapshot' for event in [socket.receive_json(), socket.receive_json()])


def test_durable_parent_order_and_retry():
    calls = []
    refs = {}
    failed = False
    def handler(request):
        nonlocal failed
        payload = json.loads(request.content)
        assert request.headers['Authorization'] == 'Bearer verified-test-token'
        workflow = request.url.path.split('/')[-2]
        calls.append((workflow, payload))
        key = payload['client_submit_id']
        if workflow == 'sermon_caption_versions' and not failed:
            failed = True
            return httpx.Response(503)
        refs.setdefault(key, str(uuid4()))
        return httpx.Response(201, json={'record_ref': refs[key]})
    adapter = StudioAdapter('https://api.integribyte.io', 'test-installation', True,
                            transport=httpx.MockTransport(handler))
    key = 'test_channel_key_123456789'
    auth = {'Authorization': 'Bearer verified-test-token'}
    with TestClient(create_app(settings=settings(True), studio_verifier=verified, studio=adapter)) as client:
        data = {'title': 'Title', 'channel_key': key, 'capabilities': grants()}
        assert client.post('/api/channels', json={**data, 'capabilities': []}, headers=auth).status_code == 503
        response = client.post('/api/channels', json=data, headers=auth)
        assert response.status_code == 201
        assert client.post('/api/channels', json=data, headers=auth).status_code == 201
        assert len(calls) == 1
        assert 'record_ref' not in response.json()['channel']
        assert client.get(f'/api/channels/{key}/archive', headers={'Authorization': 'Bearer other-token'}).status_code == 403
        assert client.post(f'/api/channels/{key}/segments', json={'source_text': 'Hello'}, headers=auth).status_code == 201
        assert client.post(f'/api/channels/{key}/segments', json={'source_text': 'World'}, headers=auth).status_code == 201
        assert client.post(f'/api/channels/{key}/segments/1/revisions', json={'language':'en','text':'Hello!'}, headers=auth).status_code == 200
        sync = client.app.state.archive_sync
        client.portal.call(sync.flush, key)
        assert sync.status(key)['state'] == 'recording'
        assert len(calls) == 1
        # No save before End transcription, including explicit retry/refresh.
        assert client.post(f'/api/channels/{key}/archive', headers=auth).json()['state'] == 'recording'
        assert len(calls) == 1
        assert client.app.state.store.begin_audio(key)
        with pytest.raises(ValueError, match='Microphone is still finishing'):
            client.app.state.store.set_status(key, 'ended')
        client.app.state.store.finish_audio(key)
        assert client.post(f'/api/channels/{key}/status', json={'status':'ended'}, headers=auth).status_code == 200
        assert client.post(f'/api/channels/{key}/status', json={'status':'ended'}, headers=auth).status_code == 200
        assert client.post(f'/api/channels/{key}/segments', json={'source_text':'Late'}, headers=auth).status_code == 409
        client.portal.call(sync.flush, key)
        assert sync.status(key)['pending'] == 1
        client.portal.call(sync.flush, key)
        assert sync.status(key)['state'] == 'saved'
        assert [x[0] for x in calls] == ['sermon_channels', 'sermon_transcript_segments', 'sermon_caption_versions', 'sermon_caption_versions']
        assert calls[2][1] == calls[3][1]
        assert calls[1][1]['payload_json']['source_text'] == 'Hello World'
        assert calls[1][1]['payload_json']['channel_record_ref'] == refs[key+':channel']
        assert calls[2][1]['payload_json']['segment_record_ref'] == refs[key+':transcript:final']
        assert calls[2][1]['payload_json']['caption_text'] == 'Hello! World'
        client.portal.call(sync.flush, key)
        assert len(calls) == 4


def test_channel_creation_reports_upstream_status_and_missing_reference():
    auth = {'Authorization': 'Bearer verified-test-token'}
    outcomes = iter([httpx.Response(403), httpx.Response(201, json={'record_number': '1'})])
    adapter = StudioAdapter('https://api.integribyte.io', 'test-installation', True,
                            transport=httpx.MockTransport(lambda _: next(outcomes)))
    data = {'title': 'Title', 'channel_key': 'test_channel_key_123456789', 'capabilities': grants()}
    with TestClient(create_app(settings=settings(True), studio_verifier=verified, studio=adapter)) as client:
        first = client.post('/api/channels', json=data, headers=auth)
        assert first.status_code == 502 and 'HTTP 403' in first.json()['detail']
        second = client.post('/api/channels', json=data, headers=auth)
        assert second.status_code == 502 and 'record_ref' in second.json()['detail']
        assert client.get('/api/channels', headers=auth).json() == {'items': []}


def test_renewed_lease_keeps_speaker_socket_authorized():
    now = int(time.time())
    def verify(token):
        if token not in {'initial', 'renewed'}:
            raise ValueError('invalid')
        return {'sub': 'speaker', 'oid': 'org', 'sid': 'session',
                'exp': now + (2 if token == 'initial' else 300)}
    with TestClient(create_app(settings=settings(), studio_verifier=verify)) as client:
        result = client.post('/api/channels', json={'title':'Title'}, headers={'Authorization':'Bearer initial'})
        key = result.json()['channel']['channel_id']
        with client.websocket_connect('/ws/channels/' + key) as socket:
            socket.send_json({'type':'hello','role':'speaker','access_token':'initial'})
            assert any(event['type'] == 'snapshot' for event in [socket.receive_json(), socket.receive_json()])
            assert client.post(f'/api/channels/{key}/archive', json={}, headers={'Authorization':'Bearer renewed'}).status_code == 200
            time.sleep(max(0, now + 2.1 - time.time()))
            socket.send_json({'type':'source_text','text':'Renewed session'})
            event = socket.receive_json()
            assert event['type'] == 'segment_added'
            assert event['segment']['source_text'] == 'Renewed session'
