"""Private shadow observations; NOT the Studio wire schema or a debit authorization."""
from decimal import Decimal, InvalidOperation

from .usagePricing import LONG_CONTEXT_THRESHOLD

SCHEMA_VERSION = 1
PRICING_POLICY_VERSION = 'openai_standard_2026_12_03_v2'
STANDARD_SERVICE_TIERS = frozenset(('default', 'standard'))


def obj(value):
    return value if isinstance(value, dict) else {}


def text(value):
    return value if isinstance(value, str) and value.strip() else None


def counter(value):
    return value if type(value) is int and value >= 0 else None


def seconds(value):
    if type(value) not in (int, float):
        return None
    try:
        d = Decimal(str(value))
        return str(d) if d.is_finite() and d >= 0 else None
    except InvalidOperation:
        return None


def observe(kind, body, *, request_id=None, session=None, dispatch=None):
    body, session = obj(body), obj(session)
    usage = obj(body.get('usage'))
    details = obj(usage.get('input_tokens_details'))
    lifetime = obj(details.get('cache_write_tokens_details'))
    model = text(body.get('model')) or text(session.get('model'))
    tier = text(body.get('service_tier')) or text(session.get('service_tier'))
    region = text(body.get('processing_region')) or text(session.get('processing_region'))
    incoming, outgoing = counter(usage.get('input_tokens')), counter(usage.get('output_tokens'))
    reads, writes = counter(details.get('cached_tokens')), counter(details.get('cache_write_tokens'))
    w30, w12 = counter(lifetime.get('ttl_30m_tokens')), counter(lifetime.get('ttl_12h_tokens'))
    # No TTL inference from the request. Older implicit-read-only pricing has
    # no separate writes; zero is a policy interpretation, not a reported count.
    legacy = model in ('gpt-5-mini', 'gpt-5-mini-2025-08-07')
    legacy_reads_only = legacy and 'cache_write_tokens' not in details and 'cache_write_tokens_details' not in details
    split_ok = writes is not None and w30 is not None and w12 is not None and w30 + w12 == writes
    accounted_writes = writes if split_ok else 0 if legacy_reads_only else None
    uncached = None
    if incoming is not None and reads is not None and accounted_writes is not None and reads + accounted_writes <= incoming:
        uncached = incoming - reads - accounted_writes
    duration = seconds(usage.get('seconds'))
    response_id = text(body.get('id')) if kind == 'translation_request' else None
    item_id = text(body.get('item_id')) if kind == 'transcription_turn' else None
    session_id = text(session.get('session_id'))
    event_id = text(body.get('event_id'))
    request_id = text(request_id)
    # v2 defines Luna short/long using the entire provider input count.
    # Keep Terra's existing local classification until its v2 contract is confirmed.
    classification = None
    if kind == 'translation_request' and incoming is not None and model in ('gpt-6.1-terra', 'gpt-6-luna'):
        classification = 'long' if incoming > LONG_CONTEXT_THRESHOLD else ('short' if model == 'gpt-6-luna' else 'standard')
    # Preserve the raw metadata separately; this is only a local contract projection.
    contract_region = region if region and region.strip().lower() != 'unknown' else 'unknown'
    reasons = []
    if not model: reasons.append('actual_model_missing')
    if not tier: reasons.append('service_tier_missing')
    if contract_region == 'unknown': reasons.append('processing_region_missing')
    if model == 'gpt-6-luna' and tier and tier not in STANDARD_SERVICE_TIERS: reasons.append('unsupported_service_tier')
    if kind == 'translation_request':
        if not (request_id or response_id): reasons.append('provider_reference_missing')
        if uncached is None or outgoing is None: reasons.append('token_breakdown_missing_or_invalid')
        if model in ('gpt-6.1-terra', 'gpt-6-luna') and not split_ok: reasons.append('cache_write_lifetimes_missing_or_invalid')
        if classification is None and not legacy: reasons.append('context_classification_missing')
        if body.get('status') != 'completed': reasons.append('provider_completion_unconfirmed')
    else:
        if not (session_id and item_id): reasons.append('provider_reference_missing')
        if duration is None: reasons.append('provider_duration_missing')
        if body.get('type') != 'conversation.item.input_audio_transcription.completed': reasons.append('provider_completion_unconfirmed')
    provider_outcome = ('succeeded' if body.get('status') == 'completed' else 'failed' if body.get('status') == 'failed' else 'unknown') if kind == 'translation_request' else ('succeeded' if body.get('type') == 'conversation.item.input_audio_transcription.completed' else 'failed' if body.get('type') == 'conversation.item.input_audio_transcription.failed' else 'unknown')
    duration_basis = 'provider_item_duration' if kind == 'transcription_turn' and item_id and usage.get('type') == 'duration' and duration is not None else None
    return {'dispatch_context': obj(dispatch if dispatch is not None else session.get('dispatch_context')) or None,
            'provider_outcome': provider_outcome, 'duration_basis': duration_basis, 'kind': kind, 'provider_request_id': request_id, 'provider_response_id': response_id,
            'provider_session_id': session_id, 'provider_item_id': item_id, 'provider_event_id': event_id,
            'actual_model': model, 'service_tier': tier, 'processing_region': region, 'region': contract_region,
            'context_classification': classification, 'provider_audio_seconds': duration,
            'input_tokens': incoming, 'uncached_input_tokens': uncached, 'cache_read_tokens': reads,
            'cache_write_tokens': writes, 'cache_write_30m_tokens': w30, 'cache_write_12h_tokens': w12,
            'output_tokens': outgoing, 'usage_complete': not reasons, 'review_reasons': reasons}


def summarize(entries, *, expected_translations, expected_turns):
    reasons = set()
    seen = set()
    duplicates = 0
    for entry in entries:
        reasons.update(entry['review_reasons'])
        refs = [('request', entry['provider_request_id']), ('response', entry['provider_response_id']),
                ('event', entry['provider_event_id']), ('item', (entry['provider_session_id'], entry['provider_item_id']) if entry['provider_session_id'] and entry['provider_item_id'] else None)]
        keys = {(k, v) for k, v in refs if v is not None}
        if seen.intersection(keys): duplicates += 1
        seen.update(keys)
    translations = sum(e['kind'] == 'translation_request' for e in entries)
    turns = sum(e['kind'] == 'transcription_turn' for e in entries)
    if translations != expected_translations or turns != expected_turns: reasons.add('observation_count_mismatch')
    if duplicates: reasons.add('duplicate_provider_reference')
    if not entries: reasons.add('no_observations')
    return {'schema_version': SCHEMA_VERSION, 'pricing_policy_version': PRICING_POLICY_VERSION,
            'observations': len(entries), 'translation_observations': translations, 'transcription_observations': turns,
            'duplicate_observations': duplicates, 'review_reasons': sorted(reasons),
            'state': 'review_required' if reasons else 'candidate', 'transmitted': False, 'chargeable': False, 'financially_eligible': False}
