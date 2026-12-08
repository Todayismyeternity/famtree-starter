"""Deletion eligibility is authoritative in Studio, not inferred from stale local flags."""
import asyncio
import json
from types import SimpleNamespace
from threading import RLock

import httpx
import pytest
from fastapi import FastAPI

from app.features.transcripts.deleteRoutes import register_delete_routes
from app.studioAdapter import StudioAdapter

KEY = 'reconciled_recording_key_12345'
OWNER = 'org:user'
SESSION = 'a' * 32
PARENT = 'record-parent'
OPERATION = f'{SESSION}:2'
AUTH = {'Authorization': 'Bearer owner-token'}


def fixture(tmp_path, monkeypatch, *, journal_state=None, row_overrides=None, deletion_status=200,
            deletion_body=None, running=False, local_owner=True):
    monkeypatch.setenv('SERMON_STUDIO_SERVER_KEY', 'fixture-trusted-only')
    monkeypatch.delenv('SERMON_HISTORICAL_DELETION_ENABLED', raising=False)
    calls = []
    reads = []
    history = {'session_key': SESSION, 'channel_record_ref': PARENT, 'last_settlement_key': OPERATION,
               'revision': 2, 'credits_settled': '0.010000000000', 'settlement_status': 'settled'}
    def handler(req):
        if req.url.path.endswith('/views/sermon_transcript_detail/query') or req.url.path.endswith('/usage-events'):
            assert req.headers['Authorization'] == AUTH['Authorization']
            assert 'X-IntegriByte-Server-Key' not in req.headers
            reads.append(req.url.path)
            if req.method == 'POST':
                assert json.loads(req.content) == {'limit':1,'offset':0,'filters':[{'field':'channel_key','operator':'eq','value':KEY}]}
                return httpx.Response(200,json={'items':[{'channel_key':KEY,'sermon_title':'Flutter recording timer','status':'ready','archive_status':'saved'}],'count':1})
            return httpx.Response(200,json={'items':[{'channel_key':KEY,'generation':1,'outcome':'closed','completeness':'final','usage':{'usage_complete':True}}],'count':1,'limit':25,'offset':0})
        body = json.loads(req.content)
        calls.append((req.url.path, body))
        assert req.headers['X-IntegriByte-Server-Key'] == 'fixture-trusted-only'
        if '/views/' in req.url.path:
            assert req.url.path.endswith('/views/sermo_account_usage_history/query')
            assert body['owner_record_ref'] == PARENT
            assert body['filters'] == [{'field':'session_key','operator':'eq','value':SESSION}]
            return httpx.Response(200, json={'items':[history | (row_overrides or {})], 'count':1})
        assert req.url.path.endswith('/actions/sermo_delete_transcript/execute')
        assert req.headers['Authorization'] == AUTH['Authorization']
        assert body == {'schema_version':1,'record_key':KEY}
        return httpx.Response(deletion_status, json=deletion_body if deletion_body is not None else {'status':'deleted','deleted':True})
    adapter=StudioAdapter('https://studio.example','install',True,transport=httpx.MockTransport(handler))
    app=FastAPI();app.state.credits=None
    usage=SimpleNamespace(journal_dir=tmp_path,owner_key=lambda _: 'owner',installation_scope='scope',pending={},sessions={})
    if journal_state:
        folder=tmp_path/'_creditSettlement';folder.mkdir()
        entry={'owner_key':'owner','installation_scope':'scope','state':journal_state,'session_key':SESSION,'period':'2026-12','parent_record_ref':PARENT,'request':{'parent_record_ref':PARENT,'operation_key':OPERATION,'records':{'sermo_usage_history':history}}}
        if journal_state=='active':entry.pop('request')
        (folder/(SESSION+'.json')).write_text(json.dumps(entry))
        source=tmp_path/'owner'/'2026-12';source.mkdir(parents=True)
        (source/(SESSION+'.json')).write_text(json.dumps({'channel_key':KEY,'channel_record_ref':PARENT}))
    snapshots={p:p.read_bytes() for p in tmp_path.rglob('*.json')}
    state=SimpleNamespace(channel=lambda _: {'status':'live'} if running else None,owned_by=lambda *_:local_owner,active_audio={KEY} if running else set(),channels={},lock=RLock())
    archive=SimpleNamespace(create_lock=asyncio.Lock(),channels={},deleted_channels=set())
    register_delete_routes(app,state=state,archive_sync=archive,studio_adapter=adapter,usage=usage,translations=SimpleNamespace(pending=set()),broadcaster=SimpleNamespace(clients={},speakers={}),require_speaker=lambda: OWNER)
    async def execute():
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app),base_url='https://sermo.example') as client:
            return await client.post('/api/transcripts/delete',headers=AUTH,json={'record_key':KEY})
    return SimpleNamespace(execute=execute,calls=calls,reads=reads,archive=archive,usage=usage,app=app,snapshots=snapshots)


def test_historical_no_journal_or_workflow_status_requires_only_authoritative_action(tmp_path,monkeypatch):
    f=fixture(tmp_path,monkeypatch)
    assert asyncio.run(f.execute()).json()=={'status':'deleted','deleted':True}
    assert len(f.calls)==1 and KEY in f.archive.deleted_channels
    assert asyncio.run(f.execute()).json()=={'status':'duplicate','deleted':True}
    assert len(f.calls)==1


@pytest.mark.parametrize('state',['prepared','conflict','blocked'])
def test_stale_local_intent_with_exact_authoritative_settlement_is_eligible(tmp_path,monkeypatch,state):
    f=fixture(tmp_path,monkeypatch,journal_state=state)
    assert asyncio.run(f.execute()).status_code==200
    assert len(f.calls)==2
    assert all(p.read_bytes()==data for p,data in f.snapshots.items())


@pytest.mark.parametrize('overrides',[{'settlement_status':'pending'}, {'last_settlement_key':'other'}, {'revision':3}, {'credits_settled':'0.02'}, {'channel_record_ref':'wrong'}, {'session_key':'wrong'}])
def test_mismatched_settlement_evidence_blocks_without_mutating_journal(tmp_path,monkeypatch,overrides):
    f=fixture(tmp_path,monkeypatch,journal_state='prepared',row_overrides=overrides)
    assert asyncio.run(f.execute()).status_code in (409,503)
    assert len(f.calls)==1 and '/views/' in f.calls[0][0]
    assert KEY not in f.archive.deleted_channels
    assert all(p.read_bytes()==data for p,data in f.snapshots.items())


def test_actual_active_local_intent_or_pending_checkpoint_blocks(tmp_path,monkeypatch):
    f=fixture(tmp_path,monkeypatch,journal_state='active')
    assert asyncio.run(f.execute()).status_code==409
    assert not f.calls
    assert all(p.read_bytes()==data for p,data in f.snapshots.items())


@pytest.mark.parametrize('code',['recording_settlement_reconciliation_required','recording_completion_unverified'])
def test_studio_denial_is_authoritative_even_without_local_evidence(tmp_path,monkeypatch,code):
    f=fixture(tmp_path,monkeypatch,deletion_status=409,deletion_body={'detail':{'code':code}})
    response=asyncio.run(f.execute());assert response.status_code==409 and code in response.json()['detail']
    assert KEY not in f.archive.deleted_channels and len(f.calls)==1


@pytest.mark.parametrize('status,body,expected',[(403,{},403),(200,{'status':'duplicate','deleted':False},502),(503,{},503)])
def test_rejected_or_unverified_receipts_never_clear_state(tmp_path,monkeypatch,status,body,expected):
    f=fixture(tmp_path,monkeypatch,deletion_status=status,deletion_body=body)
    assert asyncio.run(f.execute()).status_code==expected
    assert KEY not in f.archive.deleted_channels


@pytest.mark.parametrize('owned,expected',[(True,409),(False,403)])
def test_live_local_recording_and_wrong_owner_never_contact_studio(tmp_path,monkeypatch,owned,expected):
    f=fixture(tmp_path,monkeypatch,running=True,local_owner=owned)
    assert asyncio.run(f.execute()).status_code==expected
    assert not f.calls


def test_terminal_usage_rejection_reports_matching_identity_and_final_evidence(tmp_path,monkeypatch,caplog):
    f=fixture(tmp_path,monkeypatch,deletion_status=409,deletion_body={'detail':{'code':'recording_settlement_reconciliation_required','diagnostic':{'blocked':'terminal_usage_unverified','receipt_present':True,'private':'PRIVATE_VALUE'}}})
    response=asyncio.run(f.execute())
    assert response.status_code==409 and response.json()['detail']=='terminal_usage_unverified'
    assert len(f.calls)==1 and len(f.reads)==2 and KEY not in f.archive.deleted_channels
    assert '"blocked": "terminal_usage_unverified"' in caplog.text and '"receipt_present": true' in caplog.text
    assert '"state": "matched"' in caplog.text and '"completeness": "final"' in caplog.text
    assert all(value not in caplog.text for value in (KEY,'PRIVATE_VALUE','Flutter recording timer','fixture-trusted-only'))


def test_zero_dollar_settlement_is_valid_authoritative_receipt():
    from app.features.transcripts.deleteRoutes import committed_in_studio
    row={'session_key':SESSION,'channel_record_ref':PARENT,'last_settlement_key':OPERATION,'revision':2,'credits_settled':'0.000000000000','settlement_status':'settled'}
    async def session(parent,key):
        assert (parent,key)==(PARENT,SESSION)
        return row.copy()
    entry={'session_key':SESSION,'parent_record_ref':PARENT,'request':{'parent_record_ref':PARENT,'operation_key':OPERATION,'records':{'sermo_usage_history':row}}}
    assert asyncio.run(committed_in_studio(entry,SimpleNamespace(server_session=session)))


def test_safe_rejection_keeps_exact_known_reason_and_no_raw_detail():
    from app.deletionDiagnostics import sanitized_rejection
    assert sanitized_rejection({'detail':'blocked=terminal_usage_unverified receipt_present=True'})=={'code':'terminal_usage_unverified','blocked':'terminal_usage_unverified','receipt_present':True}
    assert sanitized_rejection({'detail':'private response'})=={'code':'unrecognized_studio_rejection','blocked':None,'receipt_present':None}
