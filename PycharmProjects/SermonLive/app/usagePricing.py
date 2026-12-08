"""Indicative USD provider costs, not customer billing or provider invoices.

Legacy rates verified on 2026-11-26; Terra rates verified on 2026-11-29. Phase 1 counters
are monthly aggregates without model or rate history; estimates assume the
configured models were used for the entire period. No automatic repricing
of customer bills or subscription enforcement is performed here.
"""
from decimal import Decimal, ROUND_HALF_UP
from typing import Any

RATE_DATE = '2026-11-26'
AUDIO_RATES = {'gpt-live-transcribe': Decimal('0.017')}
TEXT_CACHE_WRITE_RATES = {'gpt-6.1-terra': (Decimal('1.25'), Decimal('2.50')),
                          'gpt-6-luna': (Decimal('0.125'), Decimal('0.25'))}
TEXT_RATES = {
    'gpt-6-luna': (Decimal('0.10'), Decimal('0.01'), Decimal('0.50')),
    'gpt-6.1-terra': (Decimal('1.00'), Decimal('0.05'), Decimal('5.00')),
    'gpt-5-mini': (Decimal('0.25'), Decimal('0.025'), Decimal('2.00')),
    'gpt-5-mini-2025-08-07': (Decimal('0.25'), Decimal('0.025'), Decimal('2.00')),
}


LUNA_SHORT_VERSION = 'openai-2026-12-03-luna-standard-v1'
LUNA_LONG_VERSION = 'openai-2026-12-03-luna-long-v1'
LONG_CONTEXT_THRESHOLD = 272000


def luna_rates(long_context: bool):
    rates = TEXT_RATES['gpt-6-luna']
    writes = TEXT_CACHE_WRITE_RATES['gpt-6-luna']
    if long_context:
        rates = (rates[0] * 2, rates[1] * 2, rates[2] * Decimal('1.5'))
        writes = tuple(rate * 2 for rate in writes)
    return rates, writes


def _usd(value: Decimal | None) -> str | None:
    return None if value is None else format(value.quantize(Decimal('0.00000001'), rounding=ROUND_HALF_UP), 'f')


def estimate_provider_cost(usage: dict[str, Any], audio_model: str, text_model: str) -> dict[str, Any]:
    result = {'currency': 'USD', 'rate_date': '2026-12-03' if text_model == 'gpt-6-luna' else RATE_DATE, 'basis': 'current_model_rates_on_monthly_totals',
              'status': 'unavailable', 'transcription_usd': None, 'translation_usd': None, 'total_usd': None}
    if usage.get('usage_available') is not True:
        return result
    audio_rate = AUDIO_RATES.get(audio_model)
    text_rates = TEXT_RATES.get(text_model)
    try:
        keys = ('audio_bytes', 'translation_input_tokens', 'translation_cached_input_tokens', 'translation_output_tokens')
        audio, incoming, cached, outgoing = (usage[key] for key in keys)
        if any(type(n) is not int or n < 0 for n in (audio, incoming, cached, outgoing)) or cached > incoming:
            return result
        audio_cost = Decimal(audio) * audio_rate / Decimal(2880000) if audio_rate is not None else None
        cache_rates = TEXT_CACHE_WRITE_RATES.get(text_model)
        write30, write12 = (usage.get('translation_cache_write_30m_tokens'), usage.get('translation_cache_write_12h_tokens')) if cache_rates else (0, 0)
        valid_writes = all(type(n) is int and n >= 0 for n in (write30, write12)) and cached + write30 + write12 <= incoming
        text_cost = ((Decimal(incoming - cached - write30 - write12) * text_rates[0] + Decimal(cached) * text_rates[1]
                      + Decimal(outgoing) * text_rates[2] + (Decimal(write30) * cache_rates[0] + Decimal(write12) * cache_rates[1] if cache_rates else 0)) / Decimal(1000000)) if text_rates is not None and valid_writes else None
        complete = (usage.get('usage_complete') is True and not usage.get('translation_usage_missing')
                    and not usage.get('translation_failed_requests'))
        total = audio_cost + text_cost if audio_cost is not None and text_cost is not None else None
        return result | {'transcription_usd': _usd(audio_cost), 'translation_usd': _usd(text_cost),
                         'total_usd': _usd(total), 'status': ('estimated' if complete and total is not None else
                         'partial' if audio_cost is not None or text_cost is not None else 'unavailable')}
    except (KeyError, TypeError, ValueError, ArithmeticError):
        return result
