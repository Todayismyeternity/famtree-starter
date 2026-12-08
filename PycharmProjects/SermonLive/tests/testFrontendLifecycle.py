import json
from uuid import uuid4

import httpx
import pytest
from fastapi.testclient import TestClient

from app.channelStore import Store
from app.frontendLifecycle import FIELDS, build_request, validate_values
from app.serverApp import create_app
from app.studioAdapter import StudioAdapter
from testStudioIntegrationBoundary import settings, verified, grants

AUTH = {'Authorization': 'Bearer verified-test-token'}
OTHER = {'Authorization': 'Bearer other-token'}
KEY = 'frontend_timing_test_123456789'
KEY2 = 'frontend_timing_other_123456789'
TIMING = {'recording_started_at': '2026-12-08T16:00:00Z',
          'recording_ended_at': '2026-12-08T16:01:30Z', 'recording_duration_seconds': 60}


def adapter_for(calls, statuses):
    def handler(request):
        body = json.loads(request.content)
        if request.url.path.endswith('/actions/sermo_update_recording/execute'):
            assert request.headers['Authorization'] == AUTH['Authorization']
            assert request.headers['X-IntegriByte-Server-Key'] == 'test-key'
            calls.append(('update', body))
            status = statuses.pop(0)
            if status == 'timeout':
                raise httpx.ReadTimeout('test')
            if status == 'bad_receipt':
                return httpx.Response(200, json={'status': 'updated'})
            if status == 200:
                return httpx.Response(200, json={'status': 'updated', 'operation_key': body['operation_key'],
                    'changed': True, 'updated_fields': sorted(FIELDS)})
            if status == 'duplicate':
                return httpx.Response(200, json={'status': 'duplicate', 'operation_key': body['operation_key'],
                    'changed': True, 'updated_fields': sorted(FIELDS)})
            return httpx.Response(status)
        calls.append(('create', body))
        return httpx.Response(201, json={'record_ref': str(uuid4())})
    return StudioAdapter('https://api.integribyte.io', 'test-installation', True, transport=httpx.MockTransport(handler))


def create(client, key=KEY):
    assert client.post('/api/channels', json={'title': 'Test', 'channel_key': key, 'capabilities': grants()}, headers=AUTH).status_code == 201


def end(client, timing=TIMING, key=KEY, auth=AUTH):
    return client.post(f'/api/channels/{key}/status', json={'status': 'ended', 'recording_lifecycle': timing}, headers=auth)


def test_approved_action_is_owner_scoped_and_exact_retry(monkeypatch):
    monkeypatch.setenv('SERMON_STUDIO_SERVER_KEY', 'test-key')
    calls = []
    with TestClient(create_app(settings=settings(True), studio_verifier=verified, studio=adapter_for(calls, ['timeout', 'duplicate']))) as client:
        create(client)
        create(client, KEY2)
        assert end(client, auth=OTHER).status_code == 403
        result = end(client)
        assert result.status_code == 200 and result.json()['channel']['status'] == 'ended'
        assert result.json()['recording_lifecycle']['state'] == 'pending'
        assert calls[-1] == ('update', build_request(KEY, TIMING))
        assert client.get(f'/api/channels/{KEY2}').json()['status'] == 'live'
        assert not set(FIELDS).intersection(client.get(f'/api/channels/{KEY}').json())
        assert client.get(f'/api/channels/{KEY}/archive', headers=OTHER).status_code == 403
        assert end(client, TIMING | {'recording_duration_seconds': 61}).json()['recording_lifecycle']['reason'] == 'original_timing_retained'
        result = client.post(f'/api/channels/{KEY}/archive', headers=AUTH).json()
        assert result['recording_lifecycle']['state'] == 'committed'
        assert result['recording_lifecycle']['receipt_status'] == 'duplicate'
        assert calls[-1] == calls[-2] == ('update', build_request(KEY, TIMING))
        assert end(client).json()['recording_lifecycle']['state'] == 'committed'
        assert len(calls) == 4  # 2 creates + 2 exact updates; never repeat creation


@pytest.mark.parametrize('bad', [True, 1.5, '60', -1, 91])
def test_bad_metadata_does_not_block_finalization(monkeypatch, bad):
    monkeypatch.setenv('SERMON_STUDIO_SERVER_KEY', 'test-key')
    calls = []
    with TestClient(create_app(settings=settings(True), studio_verifier=verified, studio=adapter_for(calls, []))) as client:
        create(client)
        result = end(client, TIMING | {'recording_duration_seconds': bad})
        assert result.status_code == 200
        assert result.json()['channel']['status'] == 'ended'
        assert result.json()['recording_lifecycle']['state'] == 'invalid'
        assert len(calls) == 1
        assert client.get(f'/api/channels/{KEY}/archive', headers=AUTH).json()['state'] == 'empty'


@pytest.mark.parametrize('status,state', [(403,'blocked'),(404,'blocked'),(409,'blocked'),(422,'blocked'),(401,'auth_required'),(503,'pending'),('bad_receipt','pending'),(200,'committed')])
def test_studio_result_does_not_change_archive(monkeypatch, status, state):
    monkeypatch.setenv('SERMON_STUDIO_SERVER_KEY', 'test-key')
    calls = []
    with TestClient(create_app(settings=settings(True), studio_verifier=verified, studio=adapter_for(calls, [status]))) as client:
        create(client)
        result = end(client)
        assert result.status_code == 200 and result.json()['recording_lifecycle']['state'] == state
        assert client.get(f'/api/channels/{KEY}/archive', headers=AUTH).json()['state'] == 'empty'
        if state == 'blocked':
            assert end(client).json()['recording_lifecycle']['state'] == 'blocked'
            assert len(calls) == 2


def test_missing_key_leaves_intent_pending_and_no_create_retry(monkeypatch):
    monkeypatch.delenv('SERMON_STUDIO_SERVER_KEY', raising=False)
    calls = []
    with TestClient(create_app(settings=settings(True), studio_verifier=verified, studio=adapter_for(calls, []))) as client:
        create(client)
        result = end(client)
        assert result.json()['recording_lifecycle']['state'] == 'auth_required'
        assert len(calls) == 1
        assert client.app.state.store.frontend_lifecycle(KEY)['request'] == build_request(KEY, TIMING)


def test_validation_rejects_non_utc_unknown_keys_and_reversed_timestamps():
    for change in ({'recording_started_at': '2026-12-08T16:00:00'}, {'recording_started_at': '2026-12-08T16:00:00-06:00'},
                   {'recording_ended_at': '2026-12-08T15:00:00Z'}, {'credit_charge': 1}):
        with pytest.raises(ValueError):
            validate_values(TIMING | change)


def test_private_room_retains_exact_validated_frontend_intent(monkeypatch):
    monkeypatch.setenv('SERMO_ROOM_KEY', KEY)
    store = Store()
    store.ensure_verified_speaker('speaker@example.com', 'Speaker')
    store.create_channel('speaker@example.com', 'Message', '', 'Speaker', 'en', channel_id=KEY, studio_synced=True)
    store.set_status(KEY, 'ended')
    assert store.retain_frontend_lifecycle(KEY, TIMING)
    with TestClient(create_app(settings=settings(), store=store, studio_verifier=verified)) as client:
        checkpoint = client.get('/internal/room-runtime').json()['frontend_recording_lifecycle']
        assert checkpoint == {'state': 'pending', 'request': build_request(KEY, TIMING)}
        assert 'frontend_recording_lifecycle' not in client.get(f'/api/channels/{KEY}').json()
