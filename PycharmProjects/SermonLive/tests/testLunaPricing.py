from decimal import Decimal
from copy import deepcopy

import pytest

from app.liveHub import LiveHub
from app.usageMeter import UsageMeter, utc_month, translation_usage
from app.settlementEvidence import observe
from app.settlementReadiness import audit_room_settlement
from app.usagePricing import LUNA_SHORT_VERSION, LUNA_LONG_VERSION


def response(incoming=190):
    return {'id': 'resp_fixture', 'model': 'gpt-6-luna', 'status': 'completed', 'service_tier': 'default',
            'usage': {'input_tokens': incoming, 'output_tokens': 38, 'input_tokens_details': {'cached_tokens': 0,
                      'cache_write_tokens': 0, 'cache_write_tokens_details': {'ttl_30m_tokens': 0, 'ttl_12h_tokens': 0}}}}


@pytest.mark.parametrize('incoming,classification', [(272000, 'short'), (272001, 'long')])
def test_luna_context_and_missing_region(incoming, classification):
    e = observe('translation_request', response(incoming))
    assert e['context_classification'] == classification
    assert e['review_reasons'] == ['processing_region_missing']
    assert e['processing_region'] is None and e['region'] == 'unknown' and not e['usage_complete']


def test_missing_cache_split_not_inferred():
    r = response()
    del r['usage']['input_tokens_details']['cache_write_tokens_details']
    assert translation_usage(r)['translation_usage_missing'] == 1
    assert observe('translation_request', r)['uncached_input_tokens'] is None


@pytest.mark.asyncio
@pytest.mark.parametrize('incoming,version,expected', [(190, LUNA_SHORT_VERSION, '0.000038'), (272001, LUNA_LONG_VERSION, '0.0544287')])
async def test_luna_meter_and_shadow(incoming, version, expected):
    meter = UsageMeter(LiveHub('', False), text_model='gpt-6-luna', capture_evidence=True)
    key = await meter.start_session('org:owner', 'room')
    r = response(incoming)
    await meter.add('org:owner', utc_month(), channel_id='room', session_id=key, event_type='translation_request',
                    provider_model='gpt-6-luna', provider_observation=observe('translation_request', r),
                    translation_requests=1, translation_responses=1, **translation_usage(r))
    await meter.finish_session(key)
    row = meter.sessions[key]
    b = next(b for b in row['buckets'] if b['event_type'] == 'translation_request')
    assert b['pricing_version'] == version
    result = audit_room_settlement([row])
    assert result['state'] == 'candidate', result
    assert Decimal(result['translation_usd']) == Decimal(expected)
    assert not result['automatic_debit']
    bad = deepcopy(row)
    next(b for b in bad['buckets'] if b['event_type'] == 'translation_request')['pricing_version'] = 'wrong'
    assert audit_room_settlement([bad])['state'] == 'review_required'


@pytest.mark.asyncio
async def test_luna_cache_write_cost():
    meter = UsageMeter(LiveHub('', False), text_model='gpt-6-luna')
    key = await meter.start_session('org:owner', 'room')
    r = response(1000)
    r['usage']['input_tokens_details'] = {'cached_tokens': 200, 'cache_write_tokens': 150,
        'cache_write_tokens_details': {'ttl_30m_tokens': 100, 'ttl_12h_tokens': 50}}
    await meter.add('org:owner', utc_month(), channel_id='room', session_id=key, event_type='translation_request',
                    provider_model='gpt-6-luna', translation_requests=1, translation_responses=1, **translation_usage(r))
    await meter.finish_session(key)
    result = audit_room_settlement([meter.sessions[key]])
    assert result['state'] == 'candidate', result
    assert Decimal(result['translation_usd']) == Decimal('0.000111')
