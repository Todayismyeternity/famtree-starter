import json
import logging
from types import SimpleNamespace

import httpx
import pytest
from fastapi import FastAPI, Header, HTTPException
from fastapi.testclient import TestClient

from app.creditService import validate_balance
from app.features.account.routes import register_account_routes
from app.studioSettlementClient import StudioSettlementClient


ROW = {'currency': 'USD', 'available_credits': '10.000000000000', 'total_credits_added': '10.000000000000',
       'total_credits_consumed': '0.000000000000', 'total_credits_adjusted': '0.000000000000',
       'total_transcription_seconds': '0.000000000000', 'total_billable_audio_seconds': '0.000000000000',
       'total_sessions': 0, 'revision': 1, 'last_settled_at': None, 'last_settlement_key': 'internal-key'}


class Usage:
    async def snapshot(self, owner):
        return {'usage_available': False}


async def require_speaker(authorization: str | None = Header(default=None)):
    if authorization != 'Bearer private-speaker-token':
        raise HTTPException(401)
    return 'org:speaker'


def read_account(raw, monkeypatch, caplog):
    monkeypatch.setenv('SERMON_TEST_CREDIT_TOPUPS', 'false')
    def handle(request):
        assert request.url.path.endswith('/views/sermo_account_credit_balance/query')
        assert request.headers['Authorization'] == 'Bearer private-speaker-token'
        return httpx.Response(200, content=raw, headers={'Content-Type': 'application/json'})
    studio = StudioSettlementClient('https://studio.example', 'install', 'private-server-key', transport=httpx.MockTransport(handle))
    app = FastAPI()
    register_account_routes(app, state=None, require_speaker=require_speaker, usage=Usage(), credits=SimpleNamespace(client=studio))
    with caplog.at_level(logging.INFO, logger='uvicorn.error'), TestClient(app) as client:
        response = client.get('/api/account/usage', headers={'Authorization': 'Bearer private-speaker-token'})
    assert response.status_code == 200
    assert not any(secret in caplog.text for secret in ('private-speaker-token', 'private-server-key', 'internal-key', 'org:speaker'))
    return response.json()


def envelope(rows):
    return json.dumps({'items': rows, 'count': len(rows), 'limit': 2, 'offset': 0})


@pytest.mark.parametrize('row', [ROW, {**ROW, 'revision': '1.000000000000', 'total_sessions': '0'}])
def test_flat_exact_balance_independent_of_usage(row, monkeypatch, caplog):
    result = read_account(envelope([row]), monkeypatch, caplog)
    assert result['credit_balance_available'] is True and result['credit_balance_missing'] is False
    assert result['usage_available'] is False
    assert result['credit_balance']['available_credits'] == '10.000000000000'
    assert result['credit_balance']['total_credits_consumed'] == '0.000000000000'
    assert 'revision' not in result['credit_balance'] and 'last_settlement_key' not in result['credit_balance']
    assert 'stage=studio_row' in caplog.text and 'stage=account_response' in caplog.text


def test_raw_json_decimals_not_floats(monkeypatch, caplog):
    row = {**ROW, 'available_credits': '999999999999.987654321098', 'total_credits_added': '999999999999.987654321098'}
    raw = envelope([row]).replace('"999999999999.987654321098"', '999999999999.987654321098').replace('"revision": 1', '"revision": 1.0')
    result = read_account(raw, monkeypatch, caplog)
    assert result['credit_balance']['available_credits'] == '999999999999.987654321098'
    assert "'available_credits': 'Decimal'" in caplog.text


@pytest.mark.parametrize('field,value', [('total_sessions', '1.5'), ('revision', True), ('available_credits', None), ('available_credits', '9')])
def test_bad_balance_not_zero(field, value, monkeypatch, caplog):
    result = read_account(envelope([{**ROW, field: value}]), monkeypatch, caplog)
    assert result['credit_balance_available'] is False and result['credit_balance_missing'] is False
    assert 'credit_balance' not in result
    assert result['credit_balance_error'] == 'balance_validation'
    assert 'stage=balance_validation available=false' in caplog.text


def test_missing_required_field_reported(monkeypatch, caplog):
    row = ROW.copy(); del row['total_credits_adjusted']
    result = read_account(envelope([row]), monkeypatch, caplog)
    assert not result['credit_balance_available'] and not result['credit_balance_missing']
    assert 'Missing balance field: total_credits_adjusted' in caplog.text


def test_missing_record_distinct_from_unavailable(monkeypatch, caplog):
    result = read_account(envelope([]), monkeypatch, caplog)
    assert not result['credit_balance_available'] and result['credit_balance_missing']
    assert 'credit_balance' not in result


def test_multiple_records_never_selected(monkeypatch, caplog):
    result = read_account(envelope([ROW, ROW]), monkeypatch, caplog)
    assert not result['credit_balance_available'] and not result['credit_balance_missing']
    assert result['credit_balance_error'] == 'studio_query'


def test_float_remains_rejected():
    with pytest.raises(ValueError, match='available_credits'):
        validate_balance({**ROW, 'available_credits': 10.0})


@pytest.mark.parametrize('sessions,revision', [
    ('0E-12', '1E+0'), ('0.000000000000000000', '1.000000000000000000'),
    (' 0 ', ' 1 '), ('0e+0', '+1'), ('-0E-12', '10E-1'),
])
def test_studio_exact_counter_projection(sessions, revision, monkeypatch, caplog):
    row = {**ROW, 'total_sessions': sessions, 'revision': revision}
    assert validate_balance(row)['total_sessions'] == 0
    assert validate_balance(row)['revision'] == 1
    result = read_account(envelope([row]), monkeypatch, caplog)
    assert result['credit_balance_available'] is True
    assert result['credit_balance']['available_credits'] == '10.000000000000'
    assert result['credit_balance']['total_credits_consumed'] == '0.000000000000'


@pytest.mark.parametrize('value', ['', ' ', 'null', None, True, 0.0, '0E-invalid', 'NaN', 'Infinity',
                                  '-1', '1E-12', '9223372036854775808', '1_000', '1,000', '1E+9999999999'])
def test_invalid_counter_still_rejected(value):
    with pytest.raises(ValueError, match='Invalid balance counter: total_sessions'):
        validate_balance({**ROW, 'total_sessions': value})


def test_counter_limits_and_nonzero_sessions():
    assert validate_balance({**ROW, 'total_sessions': '22.0000000000000000', 'revision': '2E+0'})['total_sessions'] == 22
    assert validate_balance({**ROW, 'total_sessions': '9223372036854775807.0'})['total_sessions'] == 2**63 - 1
    with pytest.raises(ValueError, match='Invalid credit account values'):
        validate_balance({**ROW, 'revision': '0E-12'})


@pytest.mark.parametrize('raw,expected', [('', "value='' length=0"), ('None', "value='None' length=4"),
                                          ('0E-12', "value='0E-12' length=5"), ('0\ninvalid', r"value='0\ninvalid' length=9")])
def test_counter_projection_diagnostic(raw, expected, monkeypatch, caplog):
    result = read_account(envelope([{**ROW, 'total_sessions': raw}]), monkeypatch, caplog)
    assert 'stage=counter_projection field=total_sessions present=True ' + expected in caplog.text
    assert 'stage=counter_projection field=revision present=True value=1' in caplog.text
    assert result['credit_balance_available'] is (raw == '0E-12')
