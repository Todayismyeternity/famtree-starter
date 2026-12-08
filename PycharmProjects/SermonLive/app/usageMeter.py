"""Sermo usage diagnostics. Studio delivery is deliberately not enabled."""
from __future__ import annotations

import asyncio
from copy import deepcopy
import hashlib
import json
import logging
import os
from datetime import datetime, timezone
from decimal import Decimal, ROUND_HALF_UP
from pathlib import Path
from typing import Any
from uuid import uuid4

from .settlementEvidence import observe
from .usagePricing import AUDIO_RATES, TEXT_RATES, TEXT_CACHE_WRITE_RATES, RATE_DATE, LUNA_SHORT_VERSION, LUNA_LONG_VERSION, LONG_CONTEXT_THRESHOLD, luna_rates

COST_POLICY_VERSION = 'provider-duration-reconciliation-v1'

logger = logging.getLogger('uvicorn.error')
FIELDS = ('audio_bytes', 'translation_requests', 'translation_responses',
          'translation_input_tokens', 'translation_output_tokens', 'translation_cached_input_tokens',
          'translation_cache_write_30m_tokens', 'translation_cache_write_12h_tokens',
          'translation_usage_missing', 'translation_failed_requests', 'translation_unknown_outcomes',
          'transcription_sessions', 'transcription_session_failures', 'transcription_session_unknown_outcomes',
          'transcription_turns', 'transcription_turn_failures', 'transcription_turn_unknown_outcomes', 'transcription_usage_missing',
          'transcription_input_tokens', 'transcription_cached_input_tokens', 'transcription_output_tokens')


def utc_month() -> str:
    return datetime.now(timezone.utc).strftime('%Y-%m')


def timestamp() -> str:
    return datetime.now(timezone.utc).isoformat()


def decimal_string(value: Decimal) -> str:
    return format(value.quantize(Decimal('0.000000000001'), rounding=ROUND_HALF_UP), 'f')


def token_usage(body: Any) -> tuple[int, int | None, int] | None:
    usage = body.get('usage') if isinstance(body, dict) else None
    if not isinstance(usage, dict):
        return None
    incoming, outgoing = usage.get('input_tokens'), usage.get('output_tokens')
    details = usage.get('input_tokens_details')
    cached = details.get('cached_tokens') if isinstance(details, dict) else None
    if any(type(n) is not int or n < 0 for n in (incoming, outgoing)):
        return None
    if cached is not None and (type(cached) is not int or not 0 <= cached <= incoming):
        return None
    return incoming, cached, outgoing


def translation_usage(body: Any, model: str | None = None) -> dict[str, int]:
    tokens = token_usage(body)
    if tokens is None:
        return {'translation_usage_missing': 1}
    incoming, cached, outgoing = tokens
    counts = {'translation_input_tokens': incoming, 'translation_output_tokens': outgoing,
              **({'translation_cached_input_tokens': cached} if cached is not None else {'translation_usage_missing': 1})}
    if (model or body.get('model')) in TEXT_CACHE_WRITE_RATES:
        details = body['usage'].get('input_tokens_details')
        writes = details.get('cache_write_tokens') if isinstance(details, dict) else None
        breakdown = details.get('cache_write_tokens_details') if isinstance(details, dict) else None
        if type(writes) is not int or writes < 0 or cached is None or cached + writes > incoming:
            counts['translation_usage_missing'] = 1
            return counts
        # Sermo explicitly requests 30m TTL and no custom cache breakpoints.
        # If the provider supplies both lifetimes, use their exact breakdown.
        if breakdown is None and (model or body.get('model')) != 'gpt-6-luna':
            write30, write12 = writes, 0
        elif isinstance(breakdown, dict):
            write30, write12 = breakdown.get('ttl_30m_tokens'), breakdown.get('ttl_12h_tokens')
        else:
            write30, write12 = None, None
        if any(type(n) is not int or n < 0 for n in (write30, write12)) or write30 + write12 != writes:
            counts['translation_usage_missing'] = 1
            return counts
        counts.update(translation_cache_write_30m_tokens=write30, translation_cache_write_12h_tokens=write12)
    return counts


class UsageMeter:
    def __init__(self, hub: Any, *, audio_model: str = 'gpt-live-transcribe',
                 text_model: str = 'gpt-5-mini', show_provider_costs: bool = False,
                 journal_dir: Path | None = None, installation_key: str = '', recording_ref=None, simulated: bool = False, capture_evidence: bool = False):
        # Redis is still used for live fan-out, not for this diagnostic journal.
        self.audio_model, self.text_model = audio_model, text_model
        self.show_provider_costs = show_provider_costs
        self.journal_dir = journal_dir
        self.simulated = simulated
        self.capture_evidence = capture_evidence and not simulated
        self.provider_observations: dict[str, list[dict]] = {}
        self.installation_scope = hashlib.sha256(installation_key.encode()).hexdigest()
        self.recording_ref = recording_ref or (lambda channel: None)
        self.memory: dict[str, dict] = {}
        self.pending: dict[str, dict] = {}
        self.lock = asyncio.Lock()
        self.sessions: dict[str, dict] = {}
        self.segment_sessions: dict[tuple[str, int], str] = {}
        self.background_sessions: dict[tuple[str, str], str] = {}

    async def start_session(self, owner: str, channel_id: str | None, *, kind: str = 'microphone', period: str | None = None) -> str:
        async with self.lock:
            key = uuid4().hex
            org, sep, user = owner.partition(':')
            period = period or utc_month()
            row = {'schema_version': 2, 'event_key': key, 'event_type': 'usage_session',
                   'session_kind': kind, 'simulated': self.simulated, 'owner_key': self.owner_key(owner),
                   'organization_id': org if sep else None, 'public_user_id': user if sep else None,
                   'channel_key': channel_id, 'channel_record_ref': self.recording_ref(channel_id) if channel_id else None,
                   'period': period, 'period_start': period + '-01', 'provider': 'openai', 'started_at': timestamp(), 'stopped_at': None, 'updated_at': timestamp(),
                   'status': 'active', 'revision': 0, 'pending_translations': 0, 'buckets': [],
                   'currency': 'USD', 'credits_consumed': None, 'credit_status': 'not_configured',
                   'cost_policy_version': COST_POLICY_VERSION}
            self.sessions[key] = row
            await self._checkpoint_locked(row)
            return key

    def bind_segment(self, channel_id: str, sequence: int, session_id: str | None) -> None:
        if session_id is not None:
            self.segment_sessions[(channel_id, sequence)] = session_id

    def translation_queued(self, channel_id: str, sequence: int) -> str | None:
        key = self.segment_sessions.get((channel_id, sequence))
        if key is not None:
            row = self.sessions[key]
            row['pending_translations'] += 1
        return key

    async def translation_started(self, key: str, *, already_queued: bool = True) -> None:
        async with self.lock:
            row = self.sessions[key]
            if not already_queued:
                row['pending_translations'] += 1
            await self._checkpoint_locked(row)

    async def translation_finished(self, key: str | None, *, count: int = 1) -> None:
        if key is None or count == 0:
            return
        if type(count) is not int or count < 0:
            raise ValueError('Invalid translation completion count')
        async with self.lock:
            row = self.sessions[key]
            row['pending_translations'] = max(0, row['pending_translations'] - count)
            await self._checkpoint_locked(row)

    async def background_session(self, owner: str, channel_id: str) -> str:
        # Manual text or historical segments without a microphone association.
        # TranslationService serializes these requests per channel.
        lookup = (owner, channel_id)
        if lookup not in self.background_sessions:
            self.background_sessions[lookup] = await self.start_session(owner, channel_id, kind='background_translation')
        return self.background_sessions[lookup]

    async def finish_session(self, key: str) -> None:
        async with self.lock:
            row = self.sessions[key]
            if row['stopped_at'] is not None:
                return
            row['stopped_at'] = timestamp()
            await self._checkpoint_locked(row)

    @staticmethod
    def _reporting_buckets(row: dict) -> list[dict]:
        """Preserve raw buckets; reconcile each new session/month without double counting."""
        buckets = deepcopy(row['buckets'])
        if row.get('cost_policy_version') != COST_POLICY_VERSION:
            return buckets
        for period in {b['period'] for b in buckets}:
            audio = [b for b in buckets if b['period'] == period and b['event_type'] == 'transcription_audio']
            turns = [b for b in buckets if b['period'] == period and b['event_type'] == 'transcription_turn']
            reported = sum((Decimal(b['provider_audio_seconds']) for b in turns if b['provider_audio_seconds'] is not None), Decimal(0))
            duration_count = sum(b.get('provider_duration_count', 0) for b in turns)
            turn_count = sum(b['transcription_turns'] for b in turns)
            if not audio and duration_count:
                # Provider usage may arrive before the first local audio checkpoint.
                # Use the rate captured on the turn, without duplicating its counters.
                template = next(b for b in turns if b['provider_audio_seconds'] is not None)
                synthetic = {**template, **{field: 0 for field in FIELDS},
                             'event_type': 'transcription_audio', 'pricing_basis': 'audio_duration',
                             'provider_audio_seconds': None, 'provider_cost_usd': None,
                             'known_cost_events': 0, 'unknown_cost_events': 1, 'measurement_count': 0,
                             'request_count': 0, 'response_count': 0, 'failed_request_count': 0,
                             'unknown_outcome_count': 0, 'missing_usage_count': 0,
                             'audio_duration_seconds': '0', 'usage_complete': True}
                buckets.append(synthetic)
                audio = [synthetic]
            local = Decimal(sum(b['audio_bytes'] for b in audio)) / Decimal(48000)
            rates = {b['audio_rate_per_minute'] for b in audio} | {b['audio_rate_per_minute'] for b in turns if b['provider_audio_seconds'] is not None}
            for b in audio:
                b['base_provider_cost_usd'] = b['provider_cost_usd']
                b['estimated_billable_audio_seconds'] = decimal_string(Decimal(b['audio_bytes']) / Decimal(48000))
            if len(rates) == 1 and None not in rates and audio:
                # Complete provider usage supersedes local estimates after microphone stop.
                # During recording or missing metadata, retain a provisional estimate.
                provider_complete = (row['stopped_at'] is not None and turn_count > 0
                                     and duration_count == turn_count
                                     and all(b['usage_complete'] for b in turns))
                basis = reported if provider_complete else max(local, reported)
                base = basis * Decimal(next(iter(rates))) / Decimal(60)
                first = audio[0]
                for b in audio:
                    b.update(base_provider_cost_usd='0', provider_cost_usd='0', estimated_billable_audio_seconds='0')
                first.update(base_provider_cost_usd=decimal_string(base),
                             provider_cost_usd=decimal_string(base),
                             estimated_billable_audio_seconds=decimal_string(basis),
                             known_cost_events=max(1, first['known_cost_events']), unknown_cost_events=0,
                             duration_cost_basis='provider_reported' if provider_complete else 'provisional_local_or_reported',
                             cost_status='estimated' if provider_complete and first['usage_complete'] else 'partial')
            elif audio and (reported > local or len(rates) > 1):
                # Mixed/unknown rate snapshots cannot safely attribute extra provider time.
                for b in audio:
                    b['cost_status'] = 'partial' if b['provider_cost_usd'] is not None else 'unavailable'
        for b in buckets:
            if b['event_type'] == 'translation_request':
                b['base_provider_cost_usd'] = b['provider_cost_usd']
        return buckets

    async def _checkpoint_locked(self, row: dict) -> None:
        buckets = row['buckets']
        priced_buckets = self._reporting_buckets(row)
        totals = {field: sum(bucket.get(field, 0) for bucket in buckets) for field in FIELDS}
        costs = {kind: sum((Decimal(b['provider_cost_usd']) for b in priced_buckets if b['event_type'] == kind and b['provider_cost_usd'] is not None), Decimal(0))
                 for kind in ('transcription_audio', 'translation_request')}
        priced = [b for b in priced_buckets if b['pricing_basis'] != 'none']
        unknown = sum(b['unknown_cost_events'] for b in priced)
        known = sum(b['known_cost_events'] for b in priced)
        complete = all(b['usage_complete'] for b in buckets) and row['pending_translations'] == 0
        row.update(totals, cost_basis='provider_reported_when_complete_else_provisional',
                   duration_cost_bases=sorted({b.get('duration_cost_basis', 'provisional_local_or_reported') for b in priced if b['event_type'] == 'transcription_audio'}), pricing_versions=sorted({b['pricing_version'] for b in buckets}), measurement_count=sum(b['measurement_count'] for b in buckets),
                   audio_samples=totals['audio_bytes'] // 2,
                   estimated_billable_audio_seconds=decimal_string(sum((Decimal(b.get('estimated_billable_audio_seconds', '0')) for b in priced), Decimal(0))),
                   base_provider_cost_usd=decimal_string(sum((Decimal(b['base_provider_cost_usd']) for b in priced if b.get('base_provider_cost_usd') is not None), Decimal(0))) if known or not unknown else None,
                   request_count=sum(b['request_count'] for b in buckets), response_count=sum(b['response_count'] for b in buckets),
                   failed_request_count=sum(b['failed_request_count'] for b in buckets), unknown_outcome_count=sum(b['unknown_outcome_count'] for b in buckets),
                   missing_usage_count=sum(b['missing_usage_count'] for b in buckets),
                   audio_duration_seconds=decimal_string(Decimal(totals['audio_bytes']) / Decimal(48000)),
                   provider_audio_seconds=decimal_string(sum((Decimal(b['provider_audio_seconds']) for b in buckets if b['provider_audio_seconds'] is not None), Decimal(0))) if any(b['provider_audio_seconds'] is not None for b in buckets) else None,
                   transcription_cost_usd=decimal_string(costs['transcription_audio']) if any(b['event_type'] == 'transcription_audio' and b['known_cost_events'] for b in priced) or not any(b['event_type'] == 'transcription_audio' for b in priced) else None,
                   translation_cost_usd=decimal_string(costs['translation_request']) if any(b['event_type'] == 'translation_request' and b['known_cost_events'] for b in priced) or not any(b['event_type'] == 'translation_request' for b in priced) else None,
                   provider_cost_usd=decimal_string(sum(costs.values())) if known or not unknown else None,
                   cost_status='unavailable' if unknown and not known else 'estimated' if complete and not unknown and all(b['cost_status'] == 'estimated' for b in priced) else 'partial',
                   usage_complete=complete, unknown_cost_events=unknown,
                   status='active' if row['stopped_at'] is None else 'settling' if row['pending_translations'] else 'finalized',
                   revision=row['revision'] + 1, updated_at=timestamp())
        self.pending[row['event_key']] = deepcopy(row)
        await self._retry_locked()

    def _accumulate(self, session: dict, event: dict) -> None:
        dimensions = ('period', 'event_type', 'model', 'provider_model', 'target_language', 'pricing_version',
                      'pricing_basis', 'audio_rate_per_minute', 'input_rate_per_million', 'cached_rate_per_million', 'output_rate_per_million', 'cache_write_30m_rate_per_million', 'cache_write_12h_rate_per_million')
        bucket = next((b for b in session['buckets'] if all(b[k] == event[k] for k in dimensions)), None)
        if bucket is None:
            bucket = {k: event[k] for k in dimensions}
            bucket.update({field: 0 for field in FIELDS})
            bucket.update(provider_cost_usd=None, provider_audio_seconds=None, usage_complete=True,
                          cost_status='not_applicable', known_cost_events=0, unknown_cost_events=0, measurement_count=0,
                          request_count=0, response_count=0, failed_request_count=0, unknown_outcome_count=0, missing_usage_count=0)
            session['buckets'].append(bucket)
        for field in (*FIELDS, 'request_count', 'response_count', 'failed_request_count', 'unknown_outcome_count', 'missing_usage_count'):
            bucket[field] += event.get(field, 0)
        bucket['measurement_count'] += 1
        bucket['provider_duration_count'] = bucket.get('provider_duration_count', 0) + int(event['provider_audio_seconds'] is not None)
        bucket['usage_complete'] = bucket['usage_complete'] and event['usage_complete']
        for field in ('provider_cost_usd', 'provider_audio_seconds'):
            if event[field] is not None:
                bucket[field] = decimal_string(Decimal(bucket[field] or '0') + Decimal(event[field]))
        if event['pricing_basis'] != 'none':
            bucket['known_cost_events'] += int(event['provider_cost_usd'] is not None)
            bucket['unknown_cost_events'] += int(event['provider_cost_usd'] is None)
            bucket['cost_status'] = ('unavailable' if not bucket['known_cost_events'] else 'partial' if bucket['unknown_cost_events'] or not bucket['usage_complete'] else 'estimated')
        if bucket['event_type'] == 'transcription_audio' and bucket['audio_rate_per_minute'] is not None:
            bucket['provider_cost_usd'] = decimal_string(Decimal(bucket['audio_bytes']) * Decimal(bucket['audio_rate_per_minute']) / Decimal(2880000))
        bucket['audio_duration_seconds'] = decimal_string(Decimal(bucket['audio_bytes']) / Decimal(48000))


    def owner_key(self, owner: str) -> str:
        return hashlib.sha256(f'{self.installation_scope}:{owner}'.encode()).hexdigest()

    def _path(self, row: dict) -> Path:
        return self.journal_dir / row['owner_key'] / row['period'] / (row['event_key'] + '.json')

    def _persist(self, row: dict) -> None:
        key = row['event_key']
        if self.journal_dir is None:
            self.memory[key] = row
            return
        path = self._path(row)
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        if path.exists():
            old = json.loads(path.read_text(encoding='utf-8'))
            if old == row:
                return
            if (row.get('event_type') != 'usage_session' or old.get('event_type') != 'usage_session'
                    or old['revision'] >= row['revision'] or old['owner_key'] != row['owner_key']):
                raise ValueError('Usage event conflict')
        temp = path.with_name(f'.{key}.{uuid4().hex}.tmp')
        try:
            with temp.open('x', encoding='utf-8') as stream:
                json.dump(row, stream, ensure_ascii=False, indent=2, allow_nan=False)
                stream.write('\n')
                stream.flush()
                os.fsync(stream.fileno())
            # Single-worker runtime: serialized writes, atomic visibility to readers.
            os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)

    def _rows(self, owner_key: str, period: str) -> list[dict]:
        if self.journal_dir is None:
            records = [row for row in self.memory.values() if row['owner_key'] == owner_key]
        else:
            directory = self.journal_dir / owner_key
            records = [json.loads(path.read_text(encoding='utf-8')) for path in directory.glob('*/*.json')]
        result = []
        for row in records:
            if row.get('event_type') == 'usage_session':
                if not row['buckets'] and row['period'] == period:
                    result.append({'event_key': row['event_key'], 'event_type': 'usage_session', 'usage_complete': row['status'] == 'finalized', 'pricing_basis': 'none', 'provider_cost_usd': None})
                # A single session can span a month boundary. Preserve each month's measured totals.
                for bucket in self._reporting_buckets(row):
                    if bucket['period'] == period:
                        # A known failed startup with no transmitted audio is a failure,
                        # not missing consumption. Keep its diagnostic counters intact.
                        empty_failed_start = (bucket['event_type'] == 'transcription_session'
                            and bucket.get('transcription_sessions', 0) > 0
                            and bucket.get('transcription_sessions', 0) == bucket.get('transcription_session_failures', 0)
                            and not bucket.get('unknown_outcome_count') and not bucket.get('missing_usage_count')
                            and not row.get('audio_bytes') and not row.get('transcription_turns') and not row.get('translation_requests'))
                        result.append({**bucket, 'event_key': row['event_key'],
                                       'usage_complete': (bucket['usage_complete'] or empty_failed_start) and row['status'] == 'finalized'})
            elif row['period'] == period:
                result.append(row)
        return result

    async def _retry_locked(self) -> None:
        for key, row in list(self.pending.items()):
            try:
                await asyncio.to_thread(self._persist, row)
            except Exception as exc:
                logger.error('[sermo-usage] write_failed event=%s error=%s pending=%s', key, type(exc).__name__, len(self.pending))
                break
            self.pending.pop(key, None)
            if row['event_type'] == 'usage_session':
                log = logger.debug if row['status'] == 'active' else logger.info
                log('[sermo-usage] session_%s revision=%s seconds=%s translation_requests=%s estimated_usd=%s pending_translations=%s',
                            row['status'], row['revision'], row['audio_duration_seconds'], row['translation_requests'], row['provider_cost_usd'], row['pending_translations'])
            else:
                logger.info('[sermo-usage] stored type=%s audio_bytes=%s seconds=%s estimated_usd=%s', row['event_type'], row['audio_bytes'], row['audio_duration_seconds'], row['provider_cost_usd'])

    async def run(self) -> None:
        while True:
            await asyncio.sleep(5)
            await self.retry()

    async def retry(self) -> None:
        async with self.lock:
            await self._retry_locked()

    async def add(self, owner: str, period: str, *, channel_id: str | None = None,
                  event_type: str | None = None, occurred_at: str | None = None,
                  target_language: str | None = None, provider_request_id: str | None = None,
                  provider_model: str | None = None, operation_status: str | None = None,
                  provider_audio_seconds: str | None = None, session_id: str | None = None, provider_observation: dict | None = None, **values: int) -> None:
        if not owner or not values:
            return
        if datetime.strptime(period, '%Y-%m').strftime('%Y-%m') != period:
            raise ValueError('Invalid usage period')
        if any(field not in FIELDS or type(value) is not int or value < 0 for field, value in values.items()):
            raise ValueError('Invalid usage increment')
        kind = event_type or ('transcription_audio' if 'audio_bytes' in values else 'translation_request')
        model = self.text_model if kind == 'translation_request' else self.audio_model
        counts = {field: values.get(field, 0) for field in FIELDS}
        audio = counts['audio_bytes']
        incoming = values.get('translation_input_tokens' if kind == 'translation_request' else 'transcription_input_tokens')
        cached = values.get('translation_cached_input_tokens' if kind == 'translation_request' else 'transcription_cached_input_tokens')
        outgoing = values.get('translation_output_tokens' if kind == 'translation_request' else 'transcription_output_tokens')
        audio_rate = AUDIO_RATES.get(model) if kind == 'transcription_audio' or (kind == 'transcription_turn' and session_id is not None) else None
        text_rates = TEXT_RATES.get(provider_model or model) if kind == 'translation_request' else None
        cache_rates = TEXT_CACHE_WRITE_RATES.get(provider_model or model) if kind == 'translation_request' else None
        pricing_version = 'openai-2026-11-29-v2' if self.text_model == 'gpt-6.1-terra' else f'openai-{RATE_DATE}-v1'
        if kind == 'translation_request' and (provider_model or model) == 'gpt-6-luna':
            long_context = incoming is not None and incoming > LONG_CONTEXT_THRESHOLD
            text_rates, cache_rates = luna_rates(long_context)
            pricing_version = LUNA_LONG_VERSION if long_context else LUNA_SHORT_VERSION
        write30, write12 = (values.get('translation_cache_write_30m_tokens'), values.get('translation_cache_write_12h_tokens')) if cache_rates else (0, 0)
        cost, cost_status, basis = None, 'not_applicable', 'none'
        if kind == 'transcription_audio':
            basis = 'audio_duration'
            cost = Decimal(audio) * audio_rate / Decimal(2880000) if audio_rate is not None else None
            cost_status = 'estimated' if cost is not None else 'unavailable'
        elif kind == 'translation_request':
            basis = 'tokens'
            if text_rates and incoming is not None and cached is not None and outgoing is not None and write30 is not None and write12 is not None and cached + write30 + write12 <= incoming:
                write_cost = Decimal(write30) * cache_rates[0] + Decimal(write12) * cache_rates[1] if cache_rates else Decimal(0)
                cost = (Decimal(incoming - cached - write30 - write12) * text_rates[0] + Decimal(cached) * text_rates[1] + Decimal(outgoing) * text_rates[2] + write_cost) / Decimal(1000000)
                cost_status = 'partial' if counts['translation_usage_missing'] else 'estimated'
            else:
                cost_status = 'unavailable'
        complete = not any(counts[field] for field in ('translation_usage_missing', 'translation_failed_requests',
            'translation_unknown_outcomes', 'transcription_session_failures', 'transcription_session_unknown_outcomes',
            'transcription_turn_failures', 'transcription_turn_unknown_outcomes', 'transcription_usage_missing'))
        org, separator, user = owner.partition(':')
        row = {'schema_version': 1, 'event_key': uuid4().hex, 'event_type': kind,
               'simulated': self.simulated, 'owner_key': self.owner_key(owner), 'organization_id': org if separator else None,
               'public_user_id': user if separator else None, 'channel_key': channel_id,
               'channel_record_ref': self.recording_ref(channel_id) if channel_id else None,
               'occurred_at': occurred_at or timestamp(), 'period': period, 'period_start': period + '-01',
               'provider': 'openai', 'model': model, 'provider_model': provider_model,
               'provider_request_id': provider_request_id, 'target_language': target_language,
               'audio_samples': audio // 2, 'audio_duration_seconds': decimal_string(Decimal(audio) / Decimal(48000)),
               'input_tokens': incoming, 'cached_input_tokens': cached, 'output_tokens': outgoing,
               'provider_audio_seconds': provider_audio_seconds,
               'request_count': (counts['translation_requests'] if kind == 'translation_request' else counts['transcription_sessions'] + counts['transcription_turns']),
               'response_count': (counts['translation_responses'] if kind == 'translation_request' else counts['transcription_sessions'] + counts['transcription_turns'] - counts['transcription_session_failures'] - counts['transcription_turn_failures'] - counts['transcription_session_unknown_outcomes'] - counts['transcription_turn_unknown_outcomes']),
               'failed_request_count': counts['translation_failed_requests'] + counts['transcription_session_failures'] + counts['transcription_turn_failures'],
               'unknown_outcome_count': counts['translation_unknown_outcomes'] + counts['transcription_session_unknown_outcomes'] + counts['transcription_turn_unknown_outcomes'],
               'missing_usage_count': counts['translation_usage_missing'] + counts['transcription_usage_missing'],
               'usage_complete': complete, 'operation_status': operation_status or ('observed' if kind == 'transcription_audio' else 'succeeded'),
               'cache_write_30m_rate_per_million': decimal_string(cache_rates[0]) if cache_rates else None,
               'cache_write_12h_rate_per_million': decimal_string(cache_rates[1]) if cache_rates else None,
               'pricing_version': pricing_version, 'pricing_basis': basis, 'currency': 'USD',
               'audio_rate_per_minute': str(audio_rate) if audio_rate is not None else None,
               'input_rate_per_million': str(text_rates[0]) if text_rates else None,
               'cached_rate_per_million': str(text_rates[1]) if text_rates else None,
               'output_rate_per_million': str(text_rates[2]) if text_rates else None,
               'provider_cost_usd': decimal_string(cost) if cost is not None else None, 'cost_status': cost_status,
               **counts}
        # Keep unknown cached usage null in the event, rather than inventing measured zero.
        async with self.lock:
            if session_id is not None:
                session = self.sessions[session_id]
                if session['owner_key'] != row['owner_key'] or session['channel_key'] != channel_id:
                    raise ValueError('Usage session ownership mismatch')
                self._accumulate(session, row)
                await self._checkpoint_locked(session)
            else:
                self.pending[row['event_key']] = row
                await self._retry_locked()
            if self.capture_evidence and channel_id and provider_observation is not None:
                self.provider_observations.setdefault(channel_id, []).append(deepcopy(provider_observation))

    async def record_turn(self, owner: str, channel_id: str, event: dict, *, session_id: str | None = None) -> None:
        failed = event.get('type') == 'conversation.item.input_audio_transcription.failed'
        metadata = event.get('usage')
        counts = {'transcription_turns': 1, 'transcription_turn_failures': int(failed)}
        duration = None
        tokens = token_usage(event)
        if isinstance(metadata, dict):
            raw = metadata.get('seconds')
            if type(raw) in (int, float) and raw >= 0 and Decimal(str(raw)).is_finite():
                duration = decimal_string(Decimal(str(raw)))
        if tokens is not None:
            incoming, cached, outgoing = tokens
            counts.update(transcription_input_tokens=incoming, transcription_output_tokens=outgoing)
            if cached is not None:
                counts['transcription_cached_input_tokens'] = cached
        if duration is None and (tokens is None or tokens[1] is None):
            counts['transcription_usage_missing'] = 1
        await self.add(owner, utc_month(), channel_id=channel_id, event_type='transcription_turn',
                       provider_request_id=event.get('item_id') if isinstance(event.get('item_id'), str) else None,
                       provider_audio_seconds=duration, operation_status='failed' if failed else 'succeeded', session_id=session_id,
                       provider_observation=observe('transcription_turn', event, session=event.get('_sermo_provider_session')) if self.capture_evidence else None, **counts)

    async def snapshot(self, owner: str) -> dict[str, Any]:
        period, owner_key = utc_month(), self.owner_key(owner)
        result = {'period': period, 'timezone': 'UTC', 'storage_mode': 'local_diagnostics' if self.journal_dir else 'memory',
                  'billing_enabled': False, 'payments_enabled': False, 'subscription': None, 'estimated_charges': None,
                  'usage_available': False, 'usage_complete': False, 'simulated': self.simulated}
        async with self.lock:
            await self._retry_locked()
            try:
                if self.journal_dir:
                    await asyncio.to_thread(self.journal_dir.mkdir, parents=True, exist_ok=True, mode=0o700)
                rows = await asyncio.to_thread(self._rows, owner_key, period)
                pending = sum(row['owner_key'] == owner_key and (row['period'] == period or any(b['period'] == period for b in row.get('buckets', []))) for row in self.pending.values())
                totals = {field: sum(row.get(field, 0) for row in rows) for field in FIELDS}
                complete = pending == 0 and all(row['usage_complete'] for row in rows)
                costs = {kind: sum((Decimal(row['provider_cost_usd']) for row in rows if row['event_type'] == kind and row['provider_cost_usd'] is not None), Decimal(0))
                         for kind in ('transcription_audio', 'translation_request')}
                total = sum(costs.values())
                priced_rows = [row for row in rows if row['pricing_basis'] != 'none']
                cost_complete = complete and all(row['cost_status'] == 'estimated' for row in priced_rows)
                unknown = any(row['provider_cost_usd'] is None for row in priced_rows)
                cost = {'currency': 'USD', 'rate_date': RATE_DATE, 'basis': 'stored_event_rate_snapshots_and_session_cost_policy',
                        'status': 'estimated' if cost_complete else 'partial',
                        'transcription_usd': decimal_string(costs['transcription_audio']),
                        'translation_usd': decimal_string(costs['translation_request']),
                        'total_usd': decimal_string(total),
                        'base_total_usd': decimal_string(sum((Decimal(row.get('base_provider_cost_usd', row['provider_cost_usd'])) for row in priced_rows if row.get('base_provider_cost_usd', row['provider_cost_usd']) is not None), Decimal(0))), 'unknown_cost_events': sum(row.get('unknown_cost_events', int(row['provider_cost_usd'] is None)) for row in priced_rows)}
                for kind, field in [('transcription_audio', 'transcription_usd'), ('translation_request', 'translation_usd')]:
                    relevant = [row for row in priced_rows if row['event_type'] == kind]
                    if relevant and not any(row['provider_cost_usd'] is not None for row in relevant):
                        cost[field] = None
                if unknown and not any(row['provider_cost_usd'] is not None for row in priced_rows):
                    cost['status'] = 'unavailable'
                    cost['total_usd'] = None
                    cost['base_total_usd'] = None
                result.update(totals, usage_available=True, usage_complete=complete, pending_events=pending,
                              event_count=len({row['event_key'] for row in rows}), transcription_seconds=totals['audio_bytes'] / 48000,
                              estimated_billable_audio_seconds=decimal_string(sum((Decimal(row.get('estimated_billable_audio_seconds', row.get('audio_duration_seconds', '0'))) for row in rows if row['event_type'] == 'transcription_audio'), Decimal(0))))
                if self.show_provider_costs:
                    result['estimated_provider_cost'] = cost
                logger.info('[sermo-usage] monthly period=%s events=%s seconds=%.6f translation_requests=%s estimated_usd=%s complete=%s pending=%s',
                            period, result['event_count'], result['transcription_seconds'], totals['translation_requests'], cost['total_usd'], complete, pending)
            except Exception as exc:
                logger.error('[sermo-usage] read_failed error=%s', type(exc).__name__)
        return result


class AudioUsageBuffer:
    """Collect successfully forwarded PCM; flush on 5 seconds, month change or stop."""
    def __init__(self, meter: UsageMeter, channel_id: str | None = None):
        self.meter, self.channel_id = meter, channel_id
        self.owner: str | None = None
        self.period: str | None = None
        self.occurred_at: str | None = None
        self.bytes = 0
        self.session_bytes = 0
        self.session_id: str | None = None

    async def start(self, owner: str) -> None:
        if self.session_id is not None:
            return
        self.owner = owner
        self.period = utc_month()
        self.session_id = await self.meter.start_session(owner, self.channel_id, period=self.period)

    async def add(self, owner: str, size: int) -> None:
        if self.session_id is None:
            await self.start(owner)
        period = utc_month()
        if self.owner != owner:
            raise ValueError('Usage session owner changed')
        if self.period != period:
            await self.flush()
            self.owner, self.period = owner, period
        if not self.bytes:
            self.occurred_at = timestamp()
        self.bytes += size
        self.session_bytes += size
        if self.bytes >= 48000 * 5:
            await self.flush()

    async def flush(self) -> None:
        if self.owner and self.period and self.bytes:
            size, self.bytes = self.bytes, 0
            # Meter owns the event in its retry queue even if the filesystem write fails.
            await self.meter.add(self.owner, self.period, channel_id=self.channel_id,
                                 occurred_at=self.occurred_at, session_id=self.session_id, audio_bytes=size)

    async def finish_session(self) -> None:
        await self.flush()
        if self.session_id is not None:
            await self.meter.finish_session(self.session_id)
            self.session_id = None
        if self.owner and self.session_bytes:
            logger.info('[sermo-usage] microphone_stop forwarded_bytes=%s duration_seconds=%s',
                        self.session_bytes, decimal_string(Decimal(self.session_bytes) / Decimal(48000)))
            await self.meter.snapshot(self.owner)
        self.session_bytes = 0
