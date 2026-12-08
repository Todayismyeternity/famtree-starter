from decimal import Decimal

import pytest

from app.settlementEvidence import observe, summarize
from app.usagePricing import luna_rates


def response(incoming=272000, *, tier='default', region=None):
    body = {'id': 'resp_fixture', 'model': 'gpt-6-luna', 'status': 'completed', 'service_tier': tier,
            'usage': {'input_tokens': incoming, 'output_tokens': 253,
                      'input_tokens_details': {'cached_tokens': 200, 'cache_write_tokens': 150,
                          'cache_write_tokens_details': {'ttl_30m_tokens': 100, 'ttl_12h_tokens': 50}}}}
    if region is not None:
        body['processing_region'] = region
    return body


@pytest.mark.parametrize('incoming,expected', [(272000, 'short'), (272001, 'long')])
def test_v2_context_includes_all_input_categories(incoming, expected):
    entry = observe('translation_request', response(incoming))
    assert entry['context_classification'] == expected
    assert sum(entry[k] for k in ('uncached_input_tokens', 'cache_read_tokens', 'cache_write_30m_tokens', 'cache_write_12h_tokens')) == incoming
    assert entry['region'] == 'unknown' and entry['processing_region'] is None
    summary = summarize([entry], expected_translations=1, expected_turns=0)
    assert summary['schema_version'] == 1
    assert summary['pricing_policy_version'] == 'openai_standard_2026_12_03_v2'
    assert summary['state'] == 'review_required'
    assert not summary['financially_eligible'] and not summary['chargeable'] and not summary['transmitted']


@pytest.mark.parametrize('tier', ['default', 'standard'])
def test_supported_tiers_and_genuine_region(tier):
    entry = observe('translation_request', response(tier=tier, region='global'))
    assert entry['region'] == entry['processing_region'] == 'global'
    assert entry['usage_complete']
    summary = summarize([entry], expected_translations=1, expected_turns=0)
    assert summary['state'] == 'candidate'  # local evidence only
    assert not summary['financially_eligible'] and not summary['chargeable']


@pytest.mark.parametrize('region', [None, '', 'unknown', 'UNKNOWN'])
def test_missing_or_unknown_region_requires_review(region):
    entry = observe('translation_request', response(region=region))
    assert entry['region'] == 'unknown' and 'processing_region_missing' in entry['review_reasons']
    assert not entry['usage_complete']


def test_unsupported_tier_is_not_standard():
    entry = observe('translation_request', response(tier='priority', region='global'))
    assert entry['service_tier'] == 'priority'
    assert 'unsupported_service_tier' in entry['review_reasons'] and not entry['usage_complete']


def test_invalid_breakdown_not_repaired():
    entry = observe('translation_request', response(349, region='global'))
    assert entry['uncached_input_tokens'] is None
    assert not entry['usage_complete']
    assert 'token_breakdown_missing_or_invalid' in entry['review_reasons']


def test_reference_cost():
    rates, _ = luna_rates(False)
    assert (1232 * rates[0] + 253 * rates[2]) / 1000000 == Decimal('0.0002497')
