import json
from decimal import Decimal

import httpx
import pytest

from app.creditService import validate_balance
from app.testCreditTopUp import TestCreditTopUp as TopUp, build_topup, topup_amount
from app.studioSettlementClient import StudioSettlementClient, SettlementError
from app.usageSettlement import UsageSettlement
from app.usageMeter import UsageMeter
from app.liveHub import LiveHub


class Studio:
    def __init__(self):
        self.balance = None
        self.receipts = {}
        self.lost = False

    def handle(self, request):
        data = json.loads(request.content)
        assert request.headers['Authorization'] == 'Bearer speaker'
        if request.url.path.endswith('/query'):
            rows = [self.balance] if self.balance is not None else []
            return httpx.Response(200, json={'items': rows, 'count': len(rows)})
        assert request.url.path.endswith('/actions/sermo_add_test_credits/execute')
        assert request.headers['X-IntegriByte-Server-Key'] == 'secret'
        assert 'parent_record_ref' not in data
        key = data['operation_key']
        if key in self.receipts:
            saved, receipt = self.receipts[key]
            assert saved == data
            return httpx.Response(200, json={**receipt, 'status': 'duplicate'})
        if data['expected_revisions']['sermo_credit_balance'] != (self.balance or {}).get('revision', 0):
            return httpx.Response(409)
        self.balance = validate_balance(data['records']['sermo_credit_balance'])
        receipt = {'status': 'stored', 'operation_key': key, 'record_revisions': {'sermo_credit_balance': self.balance['revision']}}
        self.receipts[key] = data, receipt
        if self.lost:
            raise httpx.ReadTimeout('lost acknowledgement', request=request)
        return httpx.Response(200, json=receipt)


def service(tmp_path, studio):
    meter = UsageMeter(LiveHub('', False), journal_dir=tmp_path, installation_key='install', recording_ref=lambda _: 'parent')
    client = StudioSettlementClient('https://studio.example', 'install', 'secret', transport=httpx.MockTransport(studio.handle))
    return TopUp(UsageSettlement(meter, client, 'gpt-live-transcribe', Decimal('.017')))


@pytest.mark.asyncio
async def test_create_add_duplicate(tmp_path):
    studio = Studio(); topup = service(tmp_path, studio)
    assert await topup.add('org:speaker', 'speaker', '10', 'a'*32) == {'status': 'stored'}
    assert studio.balance['available_credits'] == '10.000000000000'
    assert await topup.add('org:speaker', 'speaker', '10.00', 'a'*32) == {'status': 'duplicate'}
    await topup.add('org:speaker', 'speaker', '5.25', 'b'*32)
    assert studio.balance['available_credits'] == '15.250000000000'
    assert studio.balance['revision'] == 2
    assert studio.balance['total_sessions'] == 0


@pytest.mark.asyncio
async def test_lost_ack_recovery(tmp_path):
    studio = Studio(); studio.lost = True; topup = service(tmp_path, studio)
    with pytest.raises(httpx.ReadTimeout):
        await topup.add('org:speaker', 'speaker', '10', 'a'*32)
    restarted = service(tmp_path, studio)
    assert restarted.pending('org:speaker') == {'request_id': 'a'*32, 'amount': '10.00'}
    with pytest.raises(SettlementError):
        await restarted.add('org:speaker', 'speaker', '5', 'b'*32)
    with pytest.raises(ValueError, match='outstanding test credit'):
        await restarted.credits.authorize('org:speaker', 'speaker', 'channel')
    assert await restarted.add('org:speaker', 'speaker', '10.00', 'a'*32) == {'status': 'duplicate'}
    assert studio.balance['available_credits'] == '10.000000000000'
    assert restarted.pending('org:speaker') is None


def test_preserve_negative_balance_and_usage():
    old = build_topup(None, Decimal('10'), 'initial')['records']['sermo_credit_balance']
    old.update(total_credits_consumed='11', available_credits='-1', total_sessions=2, total_transcription_seconds='50', total_billable_audio_seconds='60')
    new = build_topup(old, Decimal('5'), 'next')['records']['sermo_credit_balance']
    assert new['available_credits'] == '4.000000000000'
    assert new['total_credits_added'] == '15.000000000000'
    assert new['total_credits_consumed'] == '11.000000000000'
    assert new['total_sessions'] == 2


@pytest.mark.parametrize('value', ['0','-1','NaN','1000.01','1.001','1e2'])
def test_invalid_amount(value):
    with pytest.raises(ValueError):
        topup_amount(value)


def test_account_route_local_gate_and_missing_balance(tmp_path, monkeypatch):
    from fastapi import FastAPI, Header, HTTPException
    from fastapi.testclient import TestClient
    from app.features.account.routes import register_account_routes
    class Usage:
        async def snapshot(self, owner):
            return {'usage_available': True}
    async def require_speaker(authorization: str | None = Header(default=None)):
        if authorization != 'Bearer speaker':
            raise HTTPException(401)
        return 'org:speaker'
    studio = Studio(); topup = service(tmp_path, studio)
    monkeypatch.setenv('SERMON_TEST_CREDIT_TOPUPS', 'true')
    app = FastAPI()
    register_account_routes(app, state=None, require_speaker=require_speaker, usage=Usage(), credits=topup.credits)
    path = '/api/account/credits/test-add'
    auth = {'Authorization': 'Bearer speaker'}
    payload = {'amount': '10', 'request_id': 'a'*32}
    with TestClient(app, base_url='http://127.0.0.1', client=('127.0.0.1', 1234)) as client:
        assert client.post(path, json=payload).status_code == 401
        status = client.get('/api/account/usage', headers=auth).json()
        assert status['credit_balance_missing'] and status['test_credit_topups_enabled']
        assert client.post(path, headers=auth, json=payload).status_code == 200
        assert client.get('/api/account/usage', headers=auth).json()['credit_balance']['available_credits'] == '10.000000000000'
    with TestClient(app, base_url='http://public.example', client=('192.0.2.1', 1234)) as client:
        assert client.post(path, headers=auth, json=payload).status_code == 403
    monkeypatch.setenv('SERMON_TEST_CREDIT_TOPUPS', 'false')
    disabled = FastAPI()
    register_account_routes(disabled, state=None, require_speaker=require_speaker, usage=Usage(), credits=topup.credits)
    with TestClient(disabled, base_url='http://127.0.0.1', client=('127.0.0.1', 1234)) as client:
        assert client.post(path, headers=auth, json=payload).status_code == 403
