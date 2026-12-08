"""Prepaid test policy and exact-decimal settlement calculations."""
from __future__ import annotations

from decimal import Decimal, InvalidOperation
import re
from .usageMeter import decimal_string, timestamp
from .usagePricing import TEXT_RATES

MONEY_FIELDS = ('total_credits_added', 'total_credits_consumed', 'total_credits_adjusted', 'available_credits',
                'total_transcription_seconds', 'total_billable_audio_seconds')


def number(value) -> Decimal:
    if isinstance(value, (bool, float)) or not isinstance(value, (str, int, Decimal)):
        raise ValueError('Expected exact decimal value')
    try:
        result = Decimal(value)
    except InvalidOperation as exc:
        raise ValueError('Invalid decimal value') from exc
    if not result.is_finite() or abs(result) >= Decimal('1000000000000') or result != result.quantize(Decimal('0.000000000001')):
        raise ValueError('Invalid decimal precision or range')
    return result


def balance_counter(raw, key: str) -> int:
    """Normalize exact integer values projected as Studio decimal strings."""
    error = f'Invalid balance counter: {key}'
    if isinstance(raw, str):
        text = raw.strip()
        # PostgreSQL/Decimal zero may arrive as 0E-12; accept equivalent exact
        # representations, never infer a value from blank or invalid input.
        if not text or len(text) > 128 or not re.fullmatch(r'[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?', text):
            raise ValueError(error + ' (invalid numeric string)')
        try:
            raw = Decimal(text)
        except InvalidOperation as exc:
            raise ValueError(error + ' (invalid decimal)') from exc
    if isinstance(raw, Decimal):
        if not raw.is_finite() or not 0 <= raw <= 2**63 - 1 or raw != raw.to_integral_value():
            raise ValueError(error + ' (not a nonnegative signed-64-bit integer)')
        raw = int(raw)
    if type(raw) is not int or not 0 <= raw <= 2**63 - 1:
        raise ValueError(error + ' (invalid type or range)')
    return raw


def validate_balance(row: dict) -> dict:
    if row.get('currency') != 'USD':
        raise ValueError('Expected USD credit account')
    data = {}
    for key in MONEY_FIELDS:
        if key not in row:
            raise ValueError(f'Missing balance field: {key}')
        try:
            data[key] = decimal_string(number(row[key]))
        except (ValueError, InvalidOperation) as exc:
            raise ValueError(f'Invalid balance decimal: {key}') from exc
    for key in ('revision', 'total_sessions'):
        data[key] = balance_counter(row.get(key), key)
    if data['revision'] < 1 or any(number(data[k]) < 0 for k in ('total_credits_added', 'total_credits_consumed', 'total_transcription_seconds', 'total_billable_audio_seconds')):
        raise ValueError('Invalid credit account values')
    if number(data['available_credits']) != number(data['total_credits_added']) + number(data['total_credits_adjusted']) - number(data['total_credits_consumed']):
        raise ValueError('Credit balance invariant failed')
    return data | {'currency': 'USD', 'last_settled_at': row.get('last_settled_at')}


def build_settlement(row: dict, balance: dict, model: str, *, recovered: bool = False) -> dict:
    balance = validate_balance(balance)
    if row.get('simulated') is not False or row.get('session_kind') != 'microphone' or not row.get('channel_record_ref'):
        raise ValueError('Session not eligible for Studio settlement')
    for bucket in row.get('buckets', []):
        if bucket.get('event_type') == 'translation_request':
            if bucket.get('model') not in TEXT_RATES:
                raise ValueError('Unpriced translation model')
        elif bucket.get('model') != model:
            raise ValueError('Session model differs from configured transcription model')
    if row.get('pending_translations') and not recovered:
        raise ValueError('Translation settlement still pending')
    if row.get('status') != 'finalized' and not recovered:
        raise ValueError('Session not finalized')
    if row.get('provider_cost_usd') is None:
        raise ValueError('Provider cost unavailable')
    # Unknown charges are never fabricated. Persist the known subtotal as
    # partial; recovery/financial review retains the complete diagnostic row.
    parts = [row.get('transcription_cost_usd'), row.get('translation_cost_usd')]
    if any(v is None for v in parts) and row.get('cost_status') != 'partial':
        raise ValueError('Incomplete provider costs')
    amounts = [number(v) for v in parts if v is not None]
    charge = sum(amounts, Decimal(0))
    if not amounts or min(amounts) < 0 or charge != number(row['provider_cost_usd']):
        raise ValueError('Unavailable or inconsistent provider cost')
    charge = number(row['provider_cost_usd'])
    key, rev = row['event_key'], row['revision']
    if type(rev) is not int or rev < 1:
        raise ValueError('Invalid session revision')
    seconds, billable = number(row['audio_duration_seconds']), number(row['estimated_billable_audio_seconds'])
    if min(seconds, billable) < 0:
        raise ValueError('Invalid duration')
    operation = f'{key}:{rev}'
    before = number(balance['available_credits'])
    after = before - charge
    settled_at = timestamp()
    failed = not row.get('audio_bytes') and not charge and row.get('transcription_session_failures', 0) > 0
    status = 'recovered' if recovered else 'failed' if failed else 'finalized'
    complete = row['usage_complete'] and not recovered
    fields = ('channel_record_ref', 'started_at', 'stopped_at', 'period', 'provider', 'audio_bytes', 'audio_duration_seconds',
              'provider_audio_seconds', 'estimated_billable_audio_seconds', 'transcription_sessions', 'transcription_turns',
              'failed_request_count', 'missing_usage_count', 'currency', 'cost_policy_version', 'provider_cost_usd', 'cost_status')
    history = {k: row[k] for k in fields}
    versions = row.get('pricing_versions', [])
    if len(versions) != 1:
        raise ValueError('Expected one session pricing version')
    history.update(session_key=key, revision=rev, session_status=status, simulated=False, usage_complete=complete,
                   settled_at=settled_at, transcription_model=model, pricing_version=versions[0], credit_pricing_version='sermo-test-at-cost-v1',
                   credits_consumed=decimal_string(charge), credits_settled=decimal_string(charge), balance_before=decimal_string(before),
                   balance_after=decimal_string(after), settlement_status='settled', last_settlement_key=operation,
                   usage_payload_json=row)
    # A failed startup is diagnostic, not a completed billable session.
    new = {**balance, 'available_credits': decimal_string(after),
           'total_credits_consumed': decimal_string(number(balance['total_credits_consumed']) + charge),
           'total_transcription_seconds': decimal_string(number(balance['total_transcription_seconds']) + seconds),
           'total_billable_audio_seconds': decimal_string(number(balance['total_billable_audio_seconds']) + billable),
           'total_sessions': balance['total_sessions'] + int(not failed), 'revision': balance['revision'] + 1,
           'last_settlement_key': operation, 'last_settled_at': settled_at}
    return {'schema_version': 1, 'operation_key': operation, 'parent_record_ref': row['channel_record_ref'],
            'expected_revisions': {'sermo_usage_history': 0, 'sermo_credit_balance': balance['revision']},
            'records': {'sermo_usage_history': history, 'sermo_credit_balance': new}}
