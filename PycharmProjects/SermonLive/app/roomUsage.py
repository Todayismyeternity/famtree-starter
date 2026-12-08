"""Read-only Cloudflare checkpoint of the existing usage journal; never charges credits."""
from __future__ import annotations

import time
import logging
import json
from copy import deepcopy
from decimal import Decimal
from uuid import uuid4

from .settlementEvidence import SCHEMA_VERSION, PRICING_POLICY_VERSION, summarize
from .settlementReadiness import audit_room_settlement
from .roomCostSummary import build_room_cost_summary

logger = logging.getLogger("uvicorn.error")


class RoomUsage:
    def __init__(self, meter, channel_key: str):
        self.meter = meter
        self.channel_key = channel_key
        self.started = self.last_presence = time.monotonic()
        self.listener_count = self.peak_listeners = 0
        self.listener_seconds = 0.0
        self.frozen = None
        self.evidence_epoch = uuid4().hex
        self.evidence_checkpoint = None
        self.cost_summary = None

    def presence(self, count: int) -> None:
        now = time.monotonic()
        self.listener_seconds += self.listener_count * (now - self.last_presence)
        self.last_presence = now
        self.listener_count = count
        self.peak_listeners = max(self.peak_listeners, count)

    async def snapshot(self, final: bool = False) -> dict:
        if self.frozen is not None:
            return deepcopy(self.frozen)
        async with self.meter.lock:
            # All cloud pilot events use the existing meter's in-memory journal.
            # Merge session revisions by key, never count both buckets and totals.
            rows = {**self.meter.memory, **self.meter.pending, **self.meter.sessions}
            rows = [deepcopy(row) for row in rows.values() if row.get('channel_key') == self.channel_key]
            entries = getattr(self.meter, 'provider_observations', {}).get(self.channel_key, [])
            observations = deepcopy(entries) if final else []
            if getattr(self.meter, 'capture_evidence', False):
                self.evidence_checkpoint = {
                    'schema_version': SCHEMA_VERSION, 'pricing_policy_version': PRICING_POLICY_VERSION,
                    'epoch': self.evidence_epoch, 'count': len(entries), 'final': final,
                    'chargeable': False,
                }
        def total(field):
            return sum(row.get(field, 0) or 0 for row in rows)
        def duration(field):
            values = [Decimal(str(row[field])) for row in rows if row.get(field) is not None]
            return float(sum(values)) if values else None
        languages = {}
        for row in rows:
            for bucket in row.get('buckets', [row]):
                lang = bucket.get('target_language')
                if lang and bucket.get('translation_requests'):
                    languages[lang] = languages.get(lang, 0) + bucket['translation_requests']
        now = time.monotonic()
        result = {
            'runtime_seconds': round(now - self.started, 3),
            'audio_seconds_forwarded': total('audio_bytes') / 48000,
            'audio_seconds_committed': None,  # not independently measured by the existing journal
            'transcription_sessions': total('transcription_sessions'),
            'transcription_segments': None,  # provider turns are not necessarily saved captions
            'transcription_turns': total('transcription_turns'),
            'transcription_provider_seconds': duration('provider_audio_seconds'),
            'transcription_input_tokens': total('transcription_input_tokens'),
            'transcription_output_tokens': total('transcription_output_tokens'),
            'transcription_usage_responses': None,
            'translation_requests': total('translation_requests'),
            'translation_successes': None,  # a provider response can still fail caption validation
            'translation_responses': total('translation_responses'),
            'translation_errors': total('translation_failed_requests'),
            'translation_input_tokens': total('translation_input_tokens'),
            'translation_cached_input_tokens': total('translation_cached_input_tokens'),
            'translation_output_tokens': total('translation_output_tokens'),
            'translation_usage_responses': None,
            'translation_language_requests': languages,
            'peak_listeners': self.peak_listeners,
            'listener_seconds': round(self.listener_seconds + self.listener_count * (now - self.last_presence), 3),
            'meter_schema_version': 2,
            'simulated': self.meter.simulated,
            'usage_complete': bool(final and all(row.get('usage_complete', False) and (row.get('event_type') != 'usage_session' or row.get('status') == 'finalized') for row in rows)),
            'translation_usage_missing': total('translation_usage_missing'),
            'transcription_usage_missing': total('transcription_usage_missing'),
            'unknown_outcome_count': total('unknown_outcome_count'),
            'estimated_provider_cost_usd': None if any(row.get('provider_cost_usd') is None for row in rows) else str(sum((Decimal(row['provider_cost_usd']) for row in rows), Decimal(0))),
        }
        if final:
            # Shadow audit only: preserve the deployed Studio usage schema.
            audit = None
            try:
                audit = audit_room_settlement(rows, simulated=self.meter.simulated)
                # This is an arithmetic cross-check, not Studio's eligibility decision.
                audit.update({'chargeable': False, 'financially_eligible': False, 'audit_scope': 'local_arithmetic'})
                logger.info("[sermo-settlement-shadow] %s", json.dumps(audit, sort_keys=True))
            except Exception as exc:
                logger.warning("[sermo-settlement-shadow] audit unavailable error=%s", type(exc).__name__)
            try:
                self.cost_summary = build_room_cost_summary(rows, audit, simulated=self.meter.simulated)
            except Exception as exc:
                logger.warning("[sermo-room-cost] summary unavailable error=%s", type(exc).__name__)
            if getattr(self.meter, 'capture_evidence', False):
                try:
                    summary = summarize(observations, expected_translations=total('translation_requests'), expected_turns=total('transcription_turns'))
                    logger.info('[sermo-provider-evidence] %s', json.dumps(summary, sort_keys=True))
                except Exception as exc:
                    logger.warning('[sermo-provider-evidence] audit unavailable error=%s', type(exc).__name__)
            self.frozen = deepcopy(result)
        return result

    async def evidence_page(self, epoch: str, offset: int, end: int) -> dict:
        """Private append-only observations, limited by the last usage checkpoint."""
        async with self.meter.lock:
            checkpoint = self.evidence_checkpoint
            if (not getattr(self.meter, 'capture_evidence', False) or not checkpoint
                    or epoch != self.evidence_epoch or not 0 <= offset < end <= checkpoint['count']
                    or end - offset > 64):
                raise ValueError('Invalid evidence checkpoint range')
            entries = self.meter.provider_observations.get(self.channel_key, [])
            if len(entries) < end:
                raise ValueError('Evidence history unavailable')
            return {'epoch': epoch, 'offset': offset, 'end': end, 'entries': deepcopy(entries[offset:end])}
