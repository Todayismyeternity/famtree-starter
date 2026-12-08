"""Process-local archive delivery with stable retry IDs and parent ordering.

Studio remains the only permanent data store. Pending state is not crash durable.
"""
from __future__ import annotations

import asyncio
import logging
import time
from dataclasses import dataclass, field
from typing import Any

from .studioAdapter import StudioAdapter, StudioWriteError, StudioPersistenceNotConfigured, approved_fields
from .metadataTrace import DESCRIPTIVE, TIMING, emit, metadata_shape

logger = logging.getLogger(__name__)

LANGUAGE_NAMES = {
    'en': 'English', 'es': 'Spanish', 'fr': 'French', 'pt': 'Portuguese',
    'de': 'German', 'it': 'Italian', 'hi': 'Hindi', 'ru': 'Russian',
    'zh': 'Chinese', 'ko': 'Korean', 'ja': 'Japanese', 'vi': 'Vietnamese',
    'id': 'Indonesian',
}


def archive_title(recording_title: str, language: str, *, translated: bool = False) -> str:
    name = LANGUAGE_NAMES.get(language, language or 'Unknown language')
    label = 'Translation' if translated else 'Transcript'
    suffix = f' — {name} {label}'
    title = recording_title.strip() or 'Untitled recording'
    return title[:max(0, 255 - len(suffix))].rstrip() + suffix


@dataclass
class Archive:
    token: str
    fields: dict[str, set[str]]
    channel_ref: str
    finalized: bool = False
    source_text: str = ''
    source_language: str = ''
    caption_texts: dict[str, str] = field(default_factory=dict)
    omitted_languages: list[str] = field(default_factory=list)
    transcript_ref: str | None = None
    captions: set[str] = field(default_factory=set)
    error: str | None = None
    failures: int = 0
    retry_at: float = 0.0
    lock: asyncio.Lock = field(default_factory=asyncio.Lock)
    recording_title: str = ''


class ArchiveSync:
    def __init__(self, adapter: StudioAdapter, store: Any):
        self.adapter = adapter
        self.store = store
        self.channels: dict[str, Archive] = {}
        self.create_lock = asyncio.Lock()
        self.deleted_channels: set[str] = set()

    async def create(self, channel_key: str, token: str, capabilities: Any,
                     title: str, passage: str, speaker: str, language: str, metadata: dict[str, str] | None = None) -> None:
        fields = approved_fields(capabilities)
        payload = {'channel_key': channel_key, 'sermon_title': title, 'source_language': language}
        for key, value in {'scripture_reference': passage, 'speaker_display_name': speaker,
                           'recording_enabled': True}.items():
            if key in fields['sermon_channels']:
                payload[key] = value
        metadata = metadata or {}
        allowed = {'sermon_series', 'sermon_category', 'description', 'church_name', 'location_name'}
        if not metadata.keys() <= allowed:
            raise StudioPersistenceNotConfigured('Unsupported recording metadata fields.')
        approved = fields['sermon_channels']
        emit('submit_grants', channel_key, supplied=metadata_shape(metadata),
             approved=sorted(set((*DESCRIPTIVE, *TIMING)) & approved),
             missing=sorted(set((*DESCRIPTIVE, *TIMING)) - approved))
        missing = metadata.keys() - approved
        if missing:
            logger.warning('Studio recording metadata submit grants missing: %s', ', '.join(sorted(missing)))
            raise StudioPersistenceNotConfigured('Some recording details cannot be saved with your current permissions. Sign in again or contact support.')
        payload.update(metadata)
        ref = await self.adapter.submit('sermon_channels', token, f'{channel_key}:channel', title, payload)
        self.channels[channel_key] = Archive(token, fields, ref, recording_title=title)

    def finalize(self, channel_key: str, snapshot: dict[str, Any]) -> None:
        archive = self.channels.get(channel_key)
        if archive is None or archive.finalized:
            return
        segments = sorted(snapshot['segments'], key=lambda segment: segment['sequence'])
        archive.source_language = snapshot['source_language']
        archive.source_text = ' '.join(s['source_text'].strip() for s in segments if s['source_text'].strip())
        languages = {lang for segment in segments for lang in segment['captions']}
        for lang in sorted(languages):
            parts = [s['captions'].get(lang, {}).get('text', '').strip() for s in segments]
            if not all(parts):
                archive.omitted_languages.append(lang)
                continue
            text = ' '.join(parts)
            if lang != archive.source_language or text != archive.source_text:
                archive.caption_texts[lang] = text
        archive.finalized = True
        archive.retry_at = 0.0

    def status(self, channel_key: str) -> dict:
        archive = self.channels.get(channel_key)
        if archive is None:
            return {'enabled': False, 'pending': 0, 'error': None, 'state': 'disabled'}
        pending = (int(bool(archive.source_text) and archive.transcript_ref is None)
                   + len(archive.caption_texts.keys() - archive.captions)) if archive.finalized else 0
        state = ('recording' if not archive.finalized else 'failed' if archive.error else
                 'saving' if pending else 'saved' if archive.source_text else 'empty')
        return {'enabled': True, 'pending': pending, 'error': archive.error, 'state': state,
                'omitted_languages': archive.omitted_languages}

    async def flush(self, channel_key: str) -> None:
        archive = self.channels.get(channel_key)
        if archive is None or not archive.finalized or not archive.source_text:
            return
        async with archive.lock:
            # A queued worker may have captured this archive before deletion.
            if self.channels.get(channel_key) is not archive:
                return
            try:
                if archive.transcript_ref is None:
                    archive.transcript_ref = await self.adapter.submit(
                        'sermon_transcript_segments', archive.token, f'{channel_key}:transcript:final',
                        archive_title(archive.recording_title, archive.source_language), {'channel_record_ref': archive.channel_ref,
                        'sequence_number': 1, 'source_text': archive.source_text,
                        'source_language': archive.source_language})
                for lang, text in archive.caption_texts.items():
                    if lang in archive.captions:
                        continue
                    payload = {'segment_record_ref': archive.transcript_ref, 'language_code': lang,
                               'revision_number': 1, 'caption_text': text}
                    if 'revision_reason' in archive.fields['sermon_caption_versions']:
                        payload['revision_reason'] = 'Final recording snapshot'
                    await self.adapter.submit('sermon_caption_versions', archive.token,
                        f'{channel_key}:final:{lang}:1',
                        archive_title(archive.recording_title, lang, translated=lang != archive.source_language), payload)
                    archive.captions.add(lang)
                archive.error = None
                archive.failures = 0
                archive.retry_at = 0.0
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                archive.error = str(exc) if isinstance(exc, StudioWriteError) else 'Studio archive delivery failed; retry with a valid speaker session.'
                archive.failures += 1
                archive.retry_at = time.monotonic() + min(60, 2 ** min(archive.failures, 6))
                logger.warning('Studio archive delivery failed: %s', type(exc).__name__)

    async def run(self) -> None:
        while True:
            await asyncio.sleep(2)
            await asyncio.gather(*(self.flush(key) for key in list(self.channels)
                                   if self.channels[key].retry_at <= time.monotonic() and self.status(key)['pending'] > 0))
