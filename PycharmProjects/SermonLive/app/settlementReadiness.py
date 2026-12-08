"""Read-only provider-cost audit for a closed room. Never authorizes a debit.

Uses the meter's stored rate snapshots and provider counters, not forwarded PCM
or an account-level estimate. Unknown metadata is a review item, not free usage.
"""
from decimal import Decimal, InvalidOperation

from .usagePricing import AUDIO_RATES, TEXT_RATES, TEXT_CACHE_WRITE_RATES, LUNA_SHORT_VERSION, LUNA_LONG_VERSION, luna_rates
from .usageMeter import decimal_string

ZERO = Decimal(0)
EPSILON = Decimal('0.000000000001')
POLICY = 'openai-at-cost-shadow-2026-12-03-v1'


def amount(value):
    if isinstance(value, bool) or not isinstance(value, (str, int, Decimal)):
        raise ValueError('invalid_decimal')
    number = Decimal(value)
    if not number.is_finite() or not ZERO <= number < Decimal('1000000000'):
        raise ValueError('invalid_decimal')
    return number


def count(row, key):
    value = row.get(key)
    if type(value) is not int or value < 0:
        raise ValueError('invalid_counter')
    return value


def audit_room_settlement(rows, *, simulated=False):
    reasons = set()
    audio_total = text_total = meter_total = ZERO
    if simulated:
        reasons.add('simulated_usage')
    if not rows:
        reasons.add('no_usage_evidence')
    seen = set()
    for row in rows:
        try:
            if row.get('event_key') in seen or not row.get('event_key'):
                raise ValueError('duplicate_or_missing_session')
            seen.add(row['event_key'])
            if row.get('simulated') is not False:
                raise ValueError('simulated_or_unknown_session')
            if row.get('event_type') != 'usage_session' or row.get('status') != 'finalized':
                raise ValueError('session_not_finalized')
            if row.get('usage_complete') is not True or row.get('pending_translations') != 0:
                raise ValueError('usage_incomplete')
            if row.get('cost_status') != 'estimated':
                raise ValueError('cost_incomplete')
            if any(count(row, key) for key in ('unknown_outcome_count', 'missing_usage_count', 'failed_request_count', 'unknown_cost_events')):
                raise ValueError('unresolved_provider_usage')
            buckets = row.get('buckets')
            if not isinstance(buckets, list):
                raise ValueError('missing_rate_evidence')
            audio = text = ZERO
            measurements = 0
            periods = {}
            for b in buckets:
                if b.get('usage_complete') is not True or not b.get('pricing_version'):
                    raise ValueError('incomplete_rate_evidence')
                measurements += count(b, 'measurement_count')
                kind = b.get('event_type')
                if kind in ('transcription_audio', 'transcription_turn'):
                    rate = amount(b.get('audio_rate_per_minute'))
                    if AUDIO_RATES.get(b.get('model')) != rate:
                        raise ValueError('audio_rate_not_recognized')
                    period = b.get('period')
                    if not period:
                        raise ValueError('missing_usage_period')
                    entry = periods.setdefault(period, {'rate': rate, 'bytes': 0, 'turns': 0, 'durations': 0, 'seconds': ZERO})
                    if entry['rate'] != rate:
                        raise ValueError('mixed_audio_rates')
                    if kind == 'transcription_audio':
                        entry['bytes'] += count(b, 'audio_bytes')
                    else:
                        entry['turns'] += count(b, 'transcription_turns')
                        entry['durations'] += count(b, 'provider_duration_count')
                        if b.get('provider_audio_seconds') is not None:
                            entry['seconds'] += amount(b['provider_audio_seconds'])
                elif kind == 'translation_request':
                    model = b.get('provider_model')
                    rates = tuple(amount(b.get(k)) for k in ('input_rate_per_million', 'cached_rate_per_million', 'output_rate_per_million'))
                    expected_rates, write_rates = TEXT_RATES.get(model), TEXT_CACHE_WRITE_RATES.get(model)
                    if model == 'gpt-6-luna':
                        version = b.get('pricing_version')
                        if version not in (LUNA_SHORT_VERSION, LUNA_LONG_VERSION):
                            raise ValueError('translation_rate_not_recognized')
                        expected_rates, write_rates = luna_rates(version == LUNA_LONG_VERSION)
                    if expected_rates != rates:
                        raise ValueError('translation_rate_not_recognized')
                    incoming, cached, outgoing, write30, write12 = (count(b, k) for k in ('translation_input_tokens', 'translation_cached_input_tokens', 'translation_output_tokens', 'translation_cache_write_30m_tokens', 'translation_cache_write_12h_tokens'))
                    if cached + write30 + write12 > incoming or count(b, 'translation_requests') != count(b, 'translation_responses'):
                        raise ValueError('translation_usage_inconsistent')
                    if write_rates:
                        if tuple(amount(b.get(k)) for k in ('cache_write_30m_rate_per_million', 'cache_write_12h_rate_per_million')) != write_rates:
                            raise ValueError('cache_rate_not_recognized')
                    elif write30 or write12:
                        raise ValueError('unexpected_cache_writes')
                    writes = write30 * write_rates[0] + write12 * write_rates[1] if write_rates else ZERO
                    text += ((incoming - cached - write30 - write12) * rates[0] + cached * rates[1] + outgoing * rates[2] + writes) / 1000000
                elif kind != 'transcription_session':
                    raise ValueError('unknown_usage_kind')
            for entry in periods.values():
                if entry['turns'] != entry['durations'] or (entry['bytes'] and not entry['turns']):
                    raise ValueError('provider_duration_unavailable')
                audio += entry['seconds'] * entry['rate'] / 60
            expected = amount(row.get('provider_cost_usd'))
            # The meter rounds individual events to 12 decimal places. Allow only
            # accumulated rounding noise, never a percentage-based discrepancy.
            tolerance = EPSILON * (measurements + len(buckets) + 1)
            if abs(audio - amount(row.get('transcription_cost_usd'))) > tolerance or abs(text - amount(row.get('translation_cost_usd'))) > tolerance or abs(audio + text - expected) > tolerance:
                raise ValueError('meter_cost_mismatch')
            audio_total += audio
            text_total += text
            meter_total += expected
        except (ValueError, InvalidOperation, TypeError, KeyError, ArithmeticError) as exc:
            # Only our fixed reason codes may leave this module.
            reason = str(exc) if isinstance(exc, ValueError) and str(exc).replace('_', '').isalnum() and len(str(exc)) < 80 else 'invalid_usage_evidence'
            reasons.add(reason)
    return {'policy': POLICY, 'state': 'review_required' if reasons else 'candidate',
            'reasons': sorted(reasons), 'session_count': len(rows), 'currency': 'USD',
            'transcription_usd': None if reasons else decimal_string(audio_total),
            'translation_usd': None if reasons else decimal_string(text_total),
            'provider_cost_usd': None if reasons else decimal_string(audio_total + text_total),
            'meter_cost_usd': None if reasons else decimal_string(meter_total),
            'automatic_debit': False}
