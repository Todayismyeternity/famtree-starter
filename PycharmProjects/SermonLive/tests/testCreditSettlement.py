import json
import time
from fastapi.testclient import TestClient
from app.config import Settings
from app.serverApp import create_app
from app.studioAdapter import StudioAdapter, REQUIRED
from app.meterTestStream import MeterTestStream
from decimal import Decimal

import httpx
import pytest

from app.creditService import build_settlement, validate_balance
from app.liveHub import LiveHub
from app.usageMeter import UsageMeter, AudioUsageBuffer, utc_month
from app.usageSettlement import UsageSettlement
from app.studioSettlementClient import StudioSettlementClient, SettlementError

OWNER = 'org:speaker'
MODEL = 'gpt-live-transcribe'
REF = 'f2b4d010-744b-4aa7-8c20-1976e9ca3e62'
BALANCE = {'currency': 'USD', 'total_credits_added': '10', 'total_credits_consumed': '0',
           'total_credits_adjusted': '0', 'available_credits': '10', 'total_transcription_seconds': '0',
           'total_billable_audio_seconds': '0', 'total_sessions': 0, 'revision': 1}


class Studio:
    def __init__(self):
        self.balance_row = BALANCE.copy()
        self.calls = []
        self.receipts = {}
        self.lose_ack = False
        self.conflict = False
        self.reads = []
        self.fail_reads = False
        self.prior = None

    def handle(self, req):
        if req.url.path.endswith('/query'):
            body = json.loads(req.content)
            self.reads.append((req.url.path, body))
            if 'Authorization' in req.headers:
                assert req.headers['Authorization'] == 'Bearer speaker-token'
                assert 'X-IntegriByte-Server-Key' not in req.headers
                assert 'owner_record_ref' not in body
            else:
                assert req.headers['X-IntegriByte-Server-Key'] == 'server-test-key'
                assert body['owner_record_ref'] == REF
                assert body['limit'] == 1
            if self.fail_reads:
                return httpx.Response(503)
            if req.url.path.endswith('/sermo_account_usage_history/query'):
                assert body['filters'][0]['field'] == 'session_key'
                assert body['filters'][0]['operator'] == 'eq'
                rows = [self.prior] if self.prior else []
            else:
                assert body['filters'] == []
                rows = [self.balance_row] if self.balance_row is not None else []
            return httpx.Response(200, json={'items': rows, 'count': len(rows), 'limit': body['limit'], 'offset': 0})
        assert req.url.path.endswith('/actions/sermo_settle_usage/execute')
        assert req.headers['X-IntegriByte-Server-Key'] == 'server-test-key'
        assert 'Authorization' not in req.headers
        data = json.loads(req.content)
        self.calls.append(data)
        key = data['operation_key']
        if key in self.receipts:
            assert self.calls[-1] == self.calls[-2]
            return httpx.Response(200, json={**self.receipts[key], 'status': 'duplicate'})
        if self.conflict or data['expected_revisions']['sermo_credit_balance'] != self.balance_row['revision']:
            return httpx.Response(409)
        self.balance_row = data['records']['sermo_credit_balance']
        receipt = {'status': 'stored', 'operation_key': key, 'record_revisions': {k: v['revision'] for k, v in data['records'].items()}}
        self.receipts[key] = receipt
        if self.lose_ack:
            raise httpx.ReadTimeout('lost acknowledgement', request=req)
        return httpx.Response(200, json=receipt)


def setup(tmp, studio):
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp, installation_key='installation', recording_ref=lambda _: REF)
    client = StudioSettlementClient('https://studio.example', 'installation', 'server-test-key', transport=httpx.MockTransport(studio.handle))
    return meter, UsageSettlement(meter, client, MODEL, Decimal('0.017'))


async def record(meter, service, *, finalize=True):
    balance = await service.authorize(OWNER, 'speaker-token', 'channel')
    buffer = AudioUsageBuffer(meter, 'channel')
    await buffer.start(OWNER)
    key = buffer.session_id
    await service.begin(OWNER, 'speaker-token', key, balance)
    await meter.add(OWNER, utc_month(), channel_id='channel', session_id=key, event_type='transcription_session', transcription_sessions=1)
    for i in range(22):
        await meter.record_turn(OWNER, 'channel', {'item_id': str(i), 'usage': {'seconds': 2}}, session_id=key)
    await buffer.add(OWNER, 1703936)
    if finalize:
        await buffer.finish_session()
        await service.finish(OWNER, key)
    return key


@pytest.mark.asyncio
async def test_actual_settlement_and_duplicate_after_restart(tmp_path):
    studio = Studio(); studio.lose_ack = True
    meter, service = setup(tmp_path, studio)
    key = await record(meter, service)
    await service.flush()
    assert studio.balance_row['available_credits'] == '9.987533333333'
    assert studio.balance_row['total_billable_audio_seconds'] == '44.000000000000'
    assert studio.balance_row['total_sessions'] == 1
    assert service._entries()[0]['state'] == 'prepared'
    _, restarted = setup(tmp_path, studio)
    await restarted.flush()
    assert studio.calls[0] == studio.calls[1]
    assert restarted._entries()[0]['state'] == 'stored'
    await restarted.flush()
    assert len(studio.calls) == 2 and studio.balance_row['total_sessions'] == 1
    assert studio.calls[0]['operation_key'].startswith(key + ':')


@pytest.mark.asyncio
async def test_recover_active_checkpoint(tmp_path):
    studio = Studio(); meter, service = setup(tmp_path, studio)
    await record(meter, service, finalize=False)
    _, restarted = setup(tmp_path, studio)
    await restarted.flush()
    history = studio.calls[0]['records']['sermo_usage_history']
    assert history['session_status'] == 'recovered' and not history['usage_complete']
    assert Decimal(history['credits_consumed']) > 0
    assert restarted._entries()[0]['state'] == 'stored'


@pytest.mark.asyncio
async def test_conflict_blocks_next_session(tmp_path):
    studio = Studio(); studio.conflict = True
    meter, service = setup(tmp_path, studio)
    await record(meter, service)
    await service.flush()
    assert service._entries()[0]['state'] == 'conflict'
    assert studio.balance_row['available_credits'] == '10'
    with pytest.raises(ValueError, match='previous recording'):
        await service.authorize(OWNER, 'speaker-token', 'channel')


@pytest.mark.asyncio
async def test_minimum_and_overdraft(tmp_path):
    studio = Studio(); studio.balance_row.update(total_credits_added='0.50', available_credits='0.50')
    meter, service = setup(tmp_path, studio)
    with pytest.raises(ValueError, match='30 minutes'):
        await service.authorize(OWNER, 'speaker-token', 'channel')
    studio.balance_row.update(total_credits_added='0.51', available_credits='0.51')
    balance = await service.authorize(OWNER, 'speaker-token', 'channel')
    key = await meter.start_session(OWNER, 'channel')
    await service.begin(OWNER, 'speaker-token', key, balance)
    assert not service.should_stop(key, balance, 0, 4800, 0)
    assert service.should_stop(key, balance, 48000 * 5400, 4800, 0)
    with pytest.raises(ValueError, match='previous recording'):
        await service.authorize(OWNER, 'speaker-token', 'channel2')


def test_invalid_balance_and_simulated_rejected():
    with pytest.raises(ValueError, match='invariant'):
        validate_balance({**BALANCE, 'available_credits': '9'})
    with pytest.raises(ValueError, match='not eligible'):
        build_settlement({'simulated': True}, BALANCE, MODEL)


def test_websocket_stop_to_studio_and_account(monkeypatch):
    studio = Studio()
    monkeypatch.setenv('SERMON_CREDIT_SETTLEMENT_ENABLED', 'true')
    monkeypatch.setenv('SERMON_STUDIO_SERVER_KEY', 'server-test-key')
    monkeypatch.setenv('SERMON_METER_TEST_MODE', 'false')
    monkeypatch.setattr('app.serverApp.StudioSettlementClient', lambda *args: StudioSettlementClient(*args, transport=httpx.MockTransport(studio.handle)))
    adapter = StudioAdapter('https://studio.example', 'installation', True, transport=httpx.MockTransport(lambda _: httpx.Response(201, json={'record_ref': REF})))
    config = Settings('', False, (), 'fake-provider-key', MODEL, 'gpt-5-mini', True, 4, 'https://studio.example', 'installation', True)
    def verify(token):
        assert token == 'speaker-token'
        return {'oid': 'org', 'sub': 'speaker', 'sid': 'session', 'exp': int(time.time()) + 300}
    app = create_app(settings=config, studio=adapter, studio_verifier=verify, transcriber_factory=MeterTestStream)
    auth = {'Authorization': 'Bearer speaker-token'}
    grants = [{'resource_type': 'workflow', 'resource_key': key, 'operation': 'submit', 'field_keys': list(fields)} for key, fields in REQUIRED.items()]
    with TestClient(app) as client:
        response = client.post('/api/channels', headers=auth, json={'title': 'Test', 'channel_key': 'channel_test_123456789', 'capabilities': grants})
        assert response.status_code == 201
        channel = response.json()['channel']['channel_id']
        with client.websocket_connect('/ws/channels/' + channel) as socket:
            socket.send_json({'type': 'hello', 'role': 'speaker', 'access_token': 'speaker-token'})
            while socket.receive_json()['type'] != 'snapshot':
                pass
            socket.send_json({'type': 'start_audio'})
            while socket.receive_json()['type'] != 'audio_started':
                pass
            for _ in range(10):
                socket.send_bytes(b'\0' * 4800)
            socket.send_json({'type': 'stop_audio'})
            while socket.receive_json()['type'] != 'audio_stopped':
                pass
        client.portal.call(app.state.credits.flush)
        assert len(studio.calls) == 1
        data = client.get('/api/account/usage', headers=auth).json()
        assert data['credit_balance_available'] is True
        assert data['credit_balance']['available_credits'] == '9.999716666667'
        assert 'revision' not in data['credit_balance']


@pytest.mark.asyncio
async def test_fresh_server_balance_after_restart_and_no_stale_fallback(tmp_path):
    studio = Studio(); meter, service = setup(tmp_path, studio)
    await record(meter, service)
    studio.fail_reads = True
    _, restarted = setup(tmp_path, studio)
    await restarted.flush()
    assert not studio.calls and restarted._entries()[0]['state'] == 'active'
    studio.fail_reads = False
    studio.balance_row.update(total_credits_added='12', available_credits='12', revision=2)
    await restarted.flush()
    assert studio.calls[0]['expected_revisions']['sermo_credit_balance'] == 2
    assert studio.balance_row['available_credits'] == '11.987533333333'


@pytest.mark.asyncio
async def test_prior_session_prevents_unprepared_duplicate(tmp_path):
    studio = Studio(); meter, service = setup(tmp_path, studio)
    key = await record(meter, service)
    studio.prior = {'session_key': key, 'revision': 33, 'credits_settled': '0.01'}
    await service.flush()
    assert not studio.calls and service._entries()[0]['state'] == 'conflict'


@pytest.mark.asyncio
async def test_missing_balance_distinct_from_zero(tmp_path):
    studio = Studio(); _, service = setup(tmp_path, studio)
    studio.balance_row = None
    with pytest.raises(SettlementError, match='No credit balance provisioned'):
        await service.authorize(OWNER, 'speaker-token', 'channel')
