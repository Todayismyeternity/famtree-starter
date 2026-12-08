import asyncio
import json
from types import SimpleNamespace

import httpx
import pytest
from fastapi import HTTPException

from app.features.transcripts.historicalDeletion import historical_preflight, inspect_journal, HistoricalEvidenceError
from app.studioAdapter import StudioAdapter, StudioWriteError

KEY = 'x' * 24
SESSION = 'a' * 32
OWNER = 'org:user'


def fixture(tmp_path, state='stored'):
    usage = SimpleNamespace(journal_dir=tmp_path, owner_key=lambda _: 'owner', installation_scope='scope', simulated=False, pending={}, sessions={})
    p = tmp_path / 'owner' / '2026-11'; p.mkdir(parents=True)
    outbox = tmp_path / '_creditSettlement'; outbox.mkdir()
    row = dict(event_key=SESSION, owner_key='owner', organization_id='org', public_user_id='user', channel_key=KEY, channel_record_ref='ref', event_type='usage_session', status='finalized', pending_translations=0, simulated=False)
    request = dict(operation_key='original', records={'sermo_usage_history': {'session_key': SESSION, 'revision': 1}})
    entry = dict(session_key=SESSION, period='2026-11', owner_key='owner', installation_scope='scope', parent_record_ref='ref', state=state, request=request, receipt=dict(operation_key='original', status='stored', record_revisions={'sermo_usage_history': 1}))
    path = outbox / (SESSION + '.json'); path.write_text(json.dumps(entry)); (p / (SESSION + '.json')).write_text(json.dumps(row))
    return usage, path, entry


def adapter(*, status='ended', archive='saved', deletion=None):
    def handler(req):
        if '/actions/' in str(req.url):
            return httpx.Response(200, json=deletion)
        row = {'channel_key': KEY, 'status': status}
        if archive is not None: row['archive_status'] = archive
        return httpx.Response(200, json={'items': [row], 'has_more': False})
    return StudioAdapter('https://studio.example', 'install', True, transport=httpx.MockTransport(handler))


def test_stored_receipt(tmp_path):
    usage, _, _ = fixture(tmp_path)
    assert inspect_journal(usage, OWNER, KEY) == []


def test_missing_journal(tmp_path):
    usage, path, _ = fixture(tmp_path); path.unlink()
    with pytest.raises(HistoricalEvidenceError): inspect_journal(usage, OWNER, KEY)


def test_missing_session(tmp_path):
    usage, _, _ = fixture(tmp_path)
    next((tmp_path / 'owner').glob('*/*.json')).unlink()
    with pytest.raises(HistoricalEvidenceError): inspect_journal(usage, OWNER, KEY)


def test_conflict_not_rewritten(tmp_path):
    usage, _, _ = fixture(tmp_path, 'conflict')
    with pytest.raises(HistoricalEvidenceError): inspect_journal(usage, OWNER, KEY)


def test_unverified_receipt(tmp_path):
    usage, path, entry = fixture(tmp_path); entry['receipt']['operation_key'] = 'different'; path.write_text(json.dumps(entry))
    with pytest.raises(HistoricalEvidenceError): inspect_journal(usage, OWNER, KEY)


def test_requires_opt_in(tmp_path, monkeypatch):
    usage, _, _ = fixture(tmp_path); monkeypatch.delenv('SERMON_HISTORICAL_DELETION_ENABLED', raising=False)
    with pytest.raises(HTTPException) as e: asyncio.run(historical_preflight(adapter(), usage, None, OWNER, 'token', KEY))
    assert e.value.status_code == 409


@pytest.mark.parametrize('status,archive', [('live','saved'), ('ended',None), ('ended','saving')])
def test_completion_required(tmp_path, monkeypatch, status, archive):
    usage, _, _ = fixture(tmp_path); monkeypatch.setenv('SERMON_HISTORICAL_DELETION_ENABLED','true')
    with pytest.raises(HTTPException) as e: asyncio.run(historical_preflight(adapter(status=status,archive=archive), usage, None, OWNER, 'token', KEY))
    assert e.value.status_code == 409 and 'recording_completion_unverified' in e.value.detail


def test_prepared_original_recovery(tmp_path, monkeypatch):
    usage, path, entry = fixture(tmp_path, 'prepared'); monkeypatch.setenv('SERMON_HISTORICAL_DELETION_ENABLED','true')
    class Credits:
        active=set(); reserved=set(); lock=asyncio.Lock()
        async def flush(self, only):
            assert only == SESSION
            prior=json.loads(path.read_text()); assert prior['request']['operation_key']=='original'
            prior['state']='stored'; path.write_text(json.dumps(prior))
    asyncio.run(historical_preflight(adapter(), usage, Credits(), OWNER, 'token', KEY))
    assert json.loads(path.read_text())['request'] == entry['request']


def test_prepared_without_recovery_blocks(tmp_path, monkeypatch):
    usage, _, _ = fixture(tmp_path, 'prepared'); monkeypatch.setenv('SERMON_HISTORICAL_DELETION_ENABLED','true')
    with pytest.raises(HTTPException) as e: asyncio.run(historical_preflight(adapter(), usage, None, OWNER, 'token', KEY))
    assert e.value.status_code == 409


@pytest.mark.parametrize('receipt,valid', [({'status':'duplicate','deleted':True},True),({'status':'duplicate'},False),({'status':'deleted','deleted':True},True)])
def test_strict_deletion_ack(receipt,valid):
    call=adapter(deletion=receipt).delete_transcript('token','server',KEY)
    if valid: assert asyncio.run(call) == receipt
    else:
        with pytest.raises(StudioWriteError): asyncio.run(call)


def test_route_defers_archive_eligibility_to_studio(tmp_path, monkeypatch):
    from app.features.transcripts.deleteRoutes import register_delete_routes
    from fastapi import FastAPI
    app = FastAPI(); app.state.credits = None
    usage, _, _ = fixture(tmp_path)
    monkeypatch.setenv('SERMON_HISTORICAL_DELETION_ENABLED','true')
    monkeypatch.setenv('SERMON_STUDIO_SERVER_KEY','test-only')
    studio=StudioAdapter('https://studio.example','install',True,transport=httpx.MockTransport(lambda req: httpx.Response(409,json={'detail':'recording_completion_unverified'})))
    archive=SimpleNamespace(create_lock=asyncio.Lock(),channels={},deleted_channels=set())
    state=SimpleNamespace(channel=lambda _: None)
    register_delete_routes(app,state=state,archive_sync=archive,studio_adapter=studio,usage=usage,translations=SimpleNamespace(pending=set()),broadcaster=None,require_speaker=lambda: OWNER)
    async def call():
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app,client=('127.0.0.1',12345)),base_url='http://localhost') as client:
            return await client.post('/api/transcripts/delete',headers={'Authorization':'Bearer token'},json={'record_key':KEY})
    response=asyncio.run(call()); assert response.status_code==409 and 'recording_completion_unverified' in response.json()['detail']


def test_route_confirmed_delete_and_repeat(tmp_path, monkeypatch):
    from app.features.transcripts.deleteRoutes import register_delete_routes
    from fastapi import FastAPI
    from threading import RLock
    app = FastAPI(); app.state.credits = None
    usage, _, _ = fixture(tmp_path)
    monkeypatch.setenv('SERMON_HISTORICAL_DELETION_ENABLED','true')
    monkeypatch.setenv('SERMON_STUDIO_SERVER_KEY','test-only')
    studio=adapter(deletion={'status':'deleted','deleted':True})
    archive=SimpleNamespace(create_lock=asyncio.Lock(),channels={},deleted_channels=set())
    state=SimpleNamespace(channel=lambda _: None,channels={},lock=RLock())
    register_delete_routes(app,state=state,archive_sync=archive,studio_adapter=studio,usage=usage,translations=SimpleNamespace(pending=set()),broadcaster=SimpleNamespace(clients={},speakers={}),require_speaker=lambda: OWNER)
    async def call():
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app,client=('127.0.0.1',12345)),base_url='http://localhost') as client:
            first=await client.post('/api/transcripts/delete',headers={'Authorization':'Bearer token'},json={'record_key':KEY})
            second=await client.post('/api/transcripts/delete',headers={'Authorization':'Bearer token'},json={'record_key':KEY})
            return first,second
    first,second=asyncio.run(call()); assert first.json()=={'status':'deleted','deleted':True}; assert second.json()=={'status':'duplicate','deleted':True}; assert KEY in archive.deleted_channels
    assert inspect_journal(usage,OWNER,KEY)==[]
