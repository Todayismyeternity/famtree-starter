import asyncio
import json
from uuid import uuid4

import httpx
import pytest
from fastapi.testclient import TestClient

from app.serverApp import create_app
from app.studioAdapter import StudioAdapter
from testStudioIntegrationBoundary import settings, verified, grants

KEY = 'saved_recording_key_123456789'
OTHER = 'other_recording_key_123456789'
AUTH = {'Authorization': 'Bearer verified-test-token'}
DELETE = '/api/transcripts/delete'


class Studio:
    def __init__(self):
        self.calls = []
        self.deleted = set()
        self.fail_archive = False
        self.mode = 'normal'
        self.parent = str(uuid4())

    def handle(self, request):
        body = json.loads(request.content)
        if '/workflows/' in request.url.path:
            workflow = request.url.path.split('/')[-2]
            self.calls.append(workflow)
            if self.fail_archive and workflow == 'sermon_transcript_segments':
                return httpx.Response(503)
            return httpx.Response(201, json={'record_ref': self.parent if workflow == 'sermon_channels' else str(uuid4())})
        assert request.url.path.endswith('/actions/sermo_delete_transcript/execute')
        assert request.headers['X-IntegriByte-Server-Key'] == 'delete-test-key'
        assert request.headers['Authorization'] == AUTH['Authorization'] or self.mode == 'denied'
        assert set(body) == {'schema_version', 'record_key'} and body['schema_version'] == 1
        self.calls.append('delete')
        key = body['record_key']
        if self.mode == 'denied':
            return httpx.Response(403)
        if self.mode == 'malformed':
            return httpx.Response(200, json={'status': 'deleted', 'deleted': False})
        if key in self.deleted:
            return httpx.Response(200, json={'status': 'duplicate', 'deleted': True})
        self.deleted.add(key)
        if self.mode == 'lost':
            raise httpx.ReadTimeout('lost acknowledgement', request=request)
        return httpx.Response(200, json={'status': 'deleted', 'deleted': True})


@pytest.fixture
def runtime(monkeypatch):
    monkeypatch.setenv('SERMON_STUDIO_SERVER_KEY', 'delete-test-key')
    studio = Studio()
    adapter = StudioAdapter('https://api.integribyte.io', 'test-installation', True,
                            transport=httpx.MockTransport(studio.handle))
    app = create_app(settings=settings(True), studio_verifier=verified, studio=adapter)
    with TestClient(app) as client:
        yield client, studio


def create(client, key=KEY, end=False):
    assert client.post('/api/channels', headers=AUTH, json={'channel_key': key, 'title': 'Recording',
                       'capabilities': grants()}).status_code == 201
    if end:
        assert client.post(f'/api/channels/{key}/segments', headers=AUTH, json={'source_text': 'Saved text'}).status_code == 201
        assert client.post(f'/api/channels/{key}/status', headers=AUTH, json={'status': 'ended'}).status_code == 200


def delete(client, key=KEY, auth=AUTH):
    return client.post(DELETE, headers=auth, json={'record_key': key})


def test_drain_then_delete_and_clear_local_caches(runtime):
    client, studio = runtime
    create(client, end=True)
    state, archive, meter = client.app.state.store, client.app.state.archive_sync, client.app.state.usage
    # Preserve the exact bytes of financial diagnostics and settled recovery intent.
    folder = meter.journal_dir / '_creditSettlement'; folder.mkdir(parents=True, exist_ok=True)
    journal = folder / 'prior.json'; journal.write_text(json.dumps({'state': 'stored', 'parent_record_ref': studio.parent}))
    before = journal.read_bytes()
    response = delete(client)
    assert response.status_code == 200 and response.json() == {'status': 'deleted', 'deleted': True}
    assert studio.calls == ['sermon_channels', 'sermon_transcript_segments', 'delete']
    assert state.channel(KEY) is None and KEY not in archive.channels
    assert journal.read_bytes() == before
    client.portal.call(archive.flush, KEY)
    assert studio.calls[-1] == 'delete'
    assert client.get(f'/api/channels/{KEY}').status_code == 404
    assert delete(client).json() == {'status': 'duplicate', 'deleted': True}
    assert client.post('/api/channels', headers=AUTH, json={'channel_key': KEY, 'title': 'Recording', 'capabilities': grants()}).status_code == 409


def test_active_and_unauthorized_rejected(runtime):
    client, studio = runtime
    create(client)
    assert delete(client, auth={}).status_code == 401
    assert delete(client, auth={'Authorization': 'Bearer other-token'}).status_code == 403
    assert delete(client).status_code == 409
    assert client.app.state.store.begin_audio(KEY)
    assert delete(client).status_code == 409
    assert 'delete' not in studio.calls
    client.app.state.store.finish_audio(KEY)


def test_pending_archive_failure_keeps_record(runtime):
    client, studio = runtime
    create(client, end=True)
    studio.fail_archive = True
    assert delete(client).status_code == 409
    assert 'delete' not in studio.calls
    assert client.app.state.store.channel(KEY) is not None
    studio.fail_archive = False
    assert delete(client).status_code == 200


@pytest.mark.parametrize('mode', ['denied', 'malformed', 'lost'])
def test_unconfirmed_deletion_preserves_cache_and_retry(runtime, mode):
    client, studio = runtime
    create(client, end=True)
    studio.mode = mode
    assert delete(client).status_code == (403 if mode == 'denied' else 502)
    assert client.app.state.store.channel(KEY) is not None
    assert KEY in client.app.state.archive_sync.channels
    studio.mode = 'normal'
    assert delete(client).json()['status'] == ('duplicate' if mode == 'lost' else 'deleted')
    assert client.app.state.store.channel(KEY) is None


def test_pending_credit_settlement_blocks_without_modification(runtime):
    client, studio = runtime
    create(client, end=True)
    meter = client.app.state.usage
    folder = meter.journal_dir / '_creditSettlement'; folder.mkdir(parents=True, exist_ok=True)
    session = uuid4().hex
    journal = folder / (session + '.json')
    journal.write_text(json.dumps({'state': 'prepared', 'parent_record_ref': studio.parent,
                                    'owner_key': meter.owner_key('org:speaker'), 'installation_scope': meter.installation_scope,
                                    'session_key': session, 'period': '2026-11'}))
    before = journal.read_bytes()
    assert delete(client).status_code == 409
    assert journal.read_bytes() == before and 'delete' not in studio.calls


def test_historical_record_uses_studio_ownership(runtime):
    client, studio = runtime
    assert delete(client, OTHER).json() == {'status': 'deleted', 'deleted': True}
    studio.mode = 'denied'
    assert delete(client, 'other_owner_recording_key_1234', auth={'Authorization': 'Bearer other-token'}).status_code == 403


def test_invalid_key_and_missing_server_credential(runtime, monkeypatch):
    client, studio = runtime
    assert delete(client, '../bad').status_code == 422
    monkeypatch.delenv('SERMON_STUDIO_SERVER_KEY')
    assert delete(client).status_code == 503
    assert not studio.calls


@pytest.mark.asyncio
async def test_concurrent_delete_only_one_upstream_request(monkeypatch):
    monkeypatch.setenv('SERMON_STUDIO_SERVER_KEY', 'delete-test-key')
    started, release = asyncio.Event(), asyncio.Event()
    calls = []

    async def handler(request):
        calls.append(json.loads(request.content))
        started.set()
        await release.wait()
        return httpx.Response(200, json={'status': 'deleted', 'deleted': True})

    adapter = StudioAdapter('https://api.integribyte.io', 'test-installation', True,
                            transport=httpx.MockTransport(handler))
    app = create_app(settings=settings(True), studio_verifier=verified, studio=adapter)
    async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url='http://testserver') as client:
        first = asyncio.create_task(client.post(DELETE, headers=AUTH, json={'record_key': KEY}))
        await asyncio.wait_for(started.wait(), timeout=2)
        try:
            second = await asyncio.wait_for(client.post(DELETE, headers=AUTH, json={'record_key': KEY}), timeout=2)
            assert second.status_code == 409
            assert len(calls) == 1
        finally:
            release.set()
            result = await first
        assert result.status_code == 200


def test_historical_pending_reference_is_preserved(runtime):
    client, studio = runtime
    meter = client.app.state.usage
    owner_key = meter.owner_key('org:speaker')
    period, session = '2026-11', uuid4().hex
    folder = meter.journal_dir / '_creditSettlement'; folder.mkdir(parents=True, exist_ok=True)
    intent = folder / (session + '.json')
    intent.write_text(json.dumps({'state': 'active', 'parent_record_ref': studio.parent,
                                  'owner_key': owner_key, 'installation_scope': meter.installation_scope,
                                  'session_key': session, 'period': period}))
    measurement = meter.journal_dir / owner_key / period / (session + '.json')
    measurement.parent.mkdir(parents=True, exist_ok=True)
    measurement.write_text(json.dumps({'channel_key': KEY, 'channel_record_ref': studio.parent}))
    snapshots = intent.read_bytes(), measurement.read_bytes()
    assert delete(client).status_code == 409
    assert not studio.calls
    assert delete(client, OTHER).status_code == 200
    assert (intent.read_bytes(), measurement.read_bytes()) == snapshots
