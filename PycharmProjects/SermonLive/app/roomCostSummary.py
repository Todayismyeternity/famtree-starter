"""Owner-facing, non-chargeable estimates. This is not a settlement receipt."""
from decimal import Decimal, InvalidOperation

from .settlementReadiness import amount
from .usageMeter import decimal_string


def build_room_cost_summary(rows, audit, *, simulated=False):
    summary = {'schema_version': 1, 'currency': 'USD', 'state': 'unavailable',
               'transcription_usd': None, 'translation_usd': None, 'estimated_total_usd': None,
               'settlement_state': 'shadow_only', 'credits_deducted_usd': '0', 'chargeable': False}
    if simulated or not rows or any(row.get('simulated') is not False or row.get('event_type') != 'usage_session' for row in rows):
        return summary
    if audit and audit.get('state') == 'candidate':
        summary.update(state='estimated', transcription_usd=audit['transcription_usd'],
                       translation_usd=audit['translation_usd'], estimated_total_usd=audit['provider_cost_usd'])
        return summary
    # A rejected independent audit cannot become a verified charge. Display
    # only known, internally consistent meter estimates, explicitly as partial.
    if audit and set(audit.get('reasons', [])) & {'meter_cost_mismatch', 'duplicate_or_missing_session',
            'translation_rate_not_recognized', 'audio_rate_not_recognized', 'cache_rate_not_recognized',
            'translation_usage_inconsistent', 'unexpected_cache_writes', 'unknown_usage_kind'}:
        return summary
    keys = ('transcription_cost_usd', 'translation_cost_usd', 'provider_cost_usd')
    def total(key):
        try:
            return sum((amount(row.get(key)) for row in rows), Decimal(0))
        except (ValueError, TypeError, InvalidOperation, ArithmeticError):
            return None
    a, b, reported = (total(key) for key in keys)
    if a is not None and b is not None and reported is not None:
        # Allow only rounding at the meter's 12-decimal resolution.
        if abs(a + b - reported) > Decimal('0.000000000002') * len(rows):
            return summary
        summary['estimated_total_usd'] = decimal_string(a + b)
    if a is not None or b is not None:
        summary.update(state='partial_estimate', transcription_usd=decimal_string(a) if a is not None else None,
                       translation_usd=decimal_string(b) if b is not None else None)
    return summary
