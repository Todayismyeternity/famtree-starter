from dataclasses import replace

import pytest
from fastapi.testclient import TestClient

from app.serverApp import create_app
from testUsageMeter import settings, verified, auth

from app.liveHub import LiveHub
from app.usageMeter import UsageMeter, utc_month
from app.usagePricing import estimate_provider_cost


def sample(**overrides):
    return {'usage_available': True, 'usage_complete': True, 'audio_bytes': 172800000,
            'translation_input_tokens': 1000000, 'translation_cached_input_tokens': 200000,
            'translation_output_tokens': 500000, **overrides}


def test_audio_hour_and_cached_tokens():
    cost = estimate_provider_cost(sample(), 'gpt-live-transcribe', 'gpt-5-mini')
    assert cost['transcription_usd'] == '1.02000000'
    assert cost['translation_usd'] == '1.20500000'
    assert cost['total_usd'] == '2.22500000'
    assert cost['status'] == 'estimated'


@pytest.mark.parametrize('overrides', [{'translation_usage_missing': 1}, {'translation_failed_requests': 1}, {'usage_complete': False}])
def test_partial_usage(overrides):
    cost = estimate_provider_cost(sample(**overrides), 'gpt-live-transcribe', 'gpt-5-mini')
    assert cost['status'] == 'partial'
    assert cost['total_usd'] == '2.22500000'


def test_unknown_model_and_unavailable_data():
    cost = estimate_provider_cost(sample(), 'unknown', 'gpt-5-mini')
    assert cost['status'] == 'partial' and cost['total_usd'] is None and cost['transcription_usd'] is None
    assert estimate_provider_cost(sample(usage_available=False), 'gpt-live-transcribe', 'gpt-5-mini')['status'] == 'unavailable'
    assert estimate_provider_cost(sample(translation_cached_input_tokens=1000001), 'gpt-live-transcribe', 'gpt-5-mini')['total_usd'] is None


@pytest.mark.asyncio
async def test_snapshot_visibility_and_existing_counters():
    hub = LiveHub('', False)
    meter = UsageMeter(hub, show_provider_costs=True)
    await meter.add('org:owner', utc_month(), audio_bytes=2880000)
    row = await meter.snapshot('org:owner')
    assert row['transcription_seconds'] == 60
    assert row['estimated_provider_cost']['total_usd'] == '0.017000000000'
    assert row['estimated_charges'] is None and row['billing_enabled'] is False
    assert (await meter.snapshot('org:other'))['estimated_provider_cost']['total_usd'] == '0.000000000000'
    hidden = UsageMeter(hub, show_provider_costs=False)
    assert 'estimated_provider_cost' not in await hidden.snapshot('org:owner')


def test_account_endpoint_uses_configured_models_and_visibility(monkeypatch):
    config = replace(settings(), transcribe_model='gpt-live-transcribe', translate_model='gpt-5-mini')
    monkeypatch.setenv('SERMON_SHOW_PROVIDER_COSTS', 'true')
    with TestClient(create_app(settings=config, studio_verifier=verified)) as client:
        assert client.get('/api/account/usage').status_code == 401
        row = client.get('/api/account/usage', headers=auth('owner')).json()
        assert row['estimated_provider_cost']['total_usd'] == '0.000000000000'
        assert row['estimated_charges'] is None
    monkeypatch.setenv('SERMON_SHOW_PROVIDER_COSTS', 'false')
    with TestClient(create_app(settings=config, studio_verifier=verified)) as client:
        assert 'estimated_provider_cost' not in client.get('/api/account/usage', headers=auth('owner')).json()
