"""Ephemeral localhost pilot state. Durable records belong to IntegriByte Studio."""
from __future__ import annotations

import secrets
import copy
import threading
from datetime import datetime, timezone
from typing import Any

from .frontendLifecycle import build_request


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat()


class Store:
    """One-process in-memory test accounts, channels and caption revisions.

    Deliberately no SQLite/Postgres tables: any durable speaker/channel archive
    must use an approved Studio API rather than a competing local database.
    """
    def __init__(self):
        self.lock = threading.RLock()
        self.users: dict[str, dict[str, Any]] = {}
        self.channels: dict[str, dict[str, Any]] = {}
        self.active_audio: set[str] = set()
        self.closing: set[str] = set()

    def ensure_verified_speaker(self, email: str, display_name: str) -> None:
        """Only called after validating a Studio token; no passwords/sessions."""
        email = email.strip().casefold()
        if not email or '@' not in email:
            raise ValueError('Verified Studio identity is missing an email')
        with self.lock:
            if email not in self.users:
                self.users[email] = {'email': email,
                                     'display_name': display_name.strip() or email.split('@')[0],
                                     'studio_verified': True, 'created_at': utc_now()}

    def ensure_studio_speaker(self, owner: str) -> None:
        # Owner is derived exclusively from verified organization and public user claims.
        with self.lock:
            self.users.setdefault(owner, {'display_name': 'Speaker', 'email': None,
                                          'studio_verified': True, 'created_at': utc_now()})

    def create_channel(self, speaker_email: str, title: str, passage: str,
                       speaker: str, source_language: str, channel_id: str | None = None,
                       studio_synced: bool = False, metadata: dict[str, str] | None = None) -> dict[str, Any]:
        with self.lock:
            if speaker_email not in self.users:
                raise ValueError('Speaker not found')
            channel_id = channel_id or secrets.token_urlsafe(14)
            if channel_id in self.channels:
                raise ValueError('Duplicate channel')
            self.channels[channel_id] = {
                'channel_id': channel_id, 'owner_email': speaker_email,
                'title': title, 'passage': passage, 'speaker': speaker,
                'source_language': source_language, 'status': 'live',
                'created_at': utc_now(), 'segments': [], 'studio_synced': studio_synced,
                '_recording_metadata': dict(metadata or {}), '_recorded_pcm_bytes': 0,
            }
            return self.channel(channel_id)

    def recording_metadata(self, channel_id: str) -> dict[str, Any]:
        with self.lock:
            record = self.channels.get(channel_id)
            if record is None:
                return {}
            details = dict(record.get('_recording_metadata', {}))
            if 'recording_started_at' in details:
                details['recording_duration_seconds'] = record['_recorded_pcm_bytes'] // 48000
            intent = record.get('_frontend_lifecycle', {})
            if 'request' in intent:
                details.update(intent['request']['payload_json'])
            return details

    def retain_frontend_lifecycle(self, channel_id: str, values: Any) -> bool:
        """Freeze one final owner-submitted intent; never replace it on retry."""
        with self.lock:
            record = self.channels.get(channel_id)
            if not record or record['status'] != 'ended':
                return False
            if not record['studio_synced']:
                record['_frontend_lifecycle'] = {'state': 'not_applicable'}
                return True
            prior = record.get('_frontend_lifecycle', {})
            if 'request' in prior:
                if values is None:
                    return True  # legacy retry does not replace the retained request
                try:
                    return build_request(channel_id, values) == prior['request']
                except (ValueError, TypeError, OverflowError):
                    return False
            if values is None:
                record['_frontend_lifecycle'] = {'state': 'not_provided'}
                return True
            try:
                request = build_request(channel_id, values)
            except (ValueError, TypeError, OverflowError):
                record['_frontend_lifecycle'] = {'state': 'invalid', 'reason': 'invalid_frontend_timing'}
                return True
            record['_frontend_lifecycle'] = {'state': 'pending', 'request': request}
            return True

    def frontend_lifecycle(self, channel_id: str) -> dict:
        with self.lock:
            record = self.channels.get(channel_id)
            return copy.deepcopy(record.get('_frontend_lifecycle', {'state': 'not_provided'})) if record else {'state': 'not_provided'}

    def frontend_lifecycle_status(self, channel_id: str) -> dict:
        return {key: value for key, value in self.frontend_lifecycle(channel_id).items() if key != 'request'}

    def record_lifecycle_outcome(self, channel_id: str, request: dict, outcome: dict) -> dict:
        with self.lock:
            record = self.channels.get(channel_id)
            if not record:
                return {'state': 'unavailable'}
            prior = record.get('_frontend_lifecycle', {})
            if prior.get('request') != request:
                return self.frontend_lifecycle_status(channel_id)
            if prior['state'] != 'committed' and (prior['state'] != 'blocked' or outcome['state'] == 'committed'):
                record['_frontend_lifecycle'] = {'request': prior['request'], **outcome}
            return self.frontend_lifecycle_status(channel_id)

    def record_audio_frame(self, channel_id: str, byte_count: int) -> None:
        """Measure accepted PCM16/24 kHz mono capture, not billing or wall time."""
        if type(byte_count) is not int or byte_count <= 0 or byte_count % 2:
            raise ValueError('Invalid recorded PCM frame size')
        with self.lock:
            record = self.channels.get(channel_id)
            if record is None or channel_id not in self.active_audio or record['status'] != 'live':
                return
            record['_recording_metadata'].setdefault('recording_started_at', utc_now())
            record['_recorded_pcm_bytes'] += byte_count

    def channel_owner(self, channel_id: str) -> str | None:
        with self.lock:
            record = self.channels.get(channel_id)
            return record['owner_email'] if record else None

    def owned_by(self, channel_id: str, speaker_email: str) -> bool:
        with self.lock:
            record = self.channels.get(channel_id)
            return record is not None and record['owner_email'] == speaker_email

    def channel(self, channel_id: str) -> dict[str, Any] | None:
        with self.lock:
            record = self.channels.get(channel_id)
            if record is None:
                return None
            return {key: value for key, value in record.items() if key != 'owner_email' and not key.startswith('_')} | {
                'segments': [self._copy_segment(segment) for segment in record['segments']],
                'listeners': 0,
                'languages': [],
            }

    @staticmethod
    def _copy_segment(segment: dict[str, Any]) -> dict[str, Any]:
        return {'sequence': segment['sequence'], 'source_text': segment['source_text'],
                'created_at': segment['created_at'],
                'captions': {lang: {'text': cap['text'], 'version': cap['version'],
                                    'history': [dict(version) for version in cap['history']]}
                             for lang, cap in segment['captions'].items()}}

    def speaker_channels(self, speaker_email: str) -> list[dict[str, Any]]:
        with self.lock:
            rows = [self.channel(cid) for cid, c in self.channels.items() if c['owner_email'] == speaker_email]
            return sorted(rows, key=lambda c: c['created_at'], reverse=True)

    def append_segment(self, channel_id: str, source_text: str, source_language: str) -> dict[str, Any]:
        with self.lock:
            record = self.channels.get(channel_id)
            if record is None or record['status'] != 'live' or channel_id in self.closing:
                raise ValueError('Channel not live')
            sequence = len(record['segments']) + 1
            text = source_text.strip()
            if not text or len(text) > 6000:
                raise ValueError('Source text must be between 1 and 6000 characters')
            now = utc_now()
            record['segments'].append({'sequence': sequence, 'source_text': text,
                'created_at': now, 'captions': {source_language: {
                    'text': text, 'version': 1, 'history': [
                        {'version': 1, 'text': text, 'reason': 'Original transcription', 'created_at': now}]}}})
            return self._copy_segment(record['segments'][-1])

    def revise_caption(self, channel_id: str, sequence: int, language: str,
                       text: str, reason: str, allow_first: bool = False) -> dict[str, Any]:
        with self.lock:
            record = self.channels.get(channel_id)
            if record is None or sequence < 1 or sequence > len(record['segments']):
                raise ValueError('Segment not found')
            target = record['segments'][sequence - 1]
            prior = target['captions'].get(language)
            if prior is None and not allow_first:
                raise ValueError('No earlier caption')
            next_version = prior['version'] + 1 if prior else 1
            item = {'version': next_version, 'text': text.strip(),
                    'reason': reason.strip(), 'created_at': utc_now()}
            if not item['text']:
                raise ValueError('Empty caption')
            if prior:
                prior.update(text=item['text'], version=next_version)
                prior['history'].append(item)
            else:
                target['captions'][language] = {
                    'text': item['text'], 'version': 1, 'history': [item]}
            return self._copy_segment(target)

    def begin_audio(self, channel_id: str) -> bool:
        with self.lock:
            record = self.channels.get(channel_id)
            if not record or record['status'] != 'live' or channel_id in self.active_audio or channel_id in self.closing:
                return False
            self.active_audio.add(channel_id)
            return True

    def finish_audio(self, channel_id: str) -> None:
        with self.lock:
            self.active_audio.discard(channel_id)

    def set_status(self, channel_id: str, status: str) -> dict[str, Any]:
        if status not in {'live', 'paused', 'ended'}:
            raise ValueError('Unsupported status')
        with self.lock:
            if channel_id not in self.channels:
                raise ValueError('Channel not found')
            if self.channels[channel_id]['status'] == 'ended':
                if status == 'ended':
                    return self.channel(channel_id)
                raise ValueError('Channel already ended')
            if status != 'live' and channel_id in self.active_audio:
                raise ValueError('Microphone is still finishing. Stop speaking and retry End transcription.')
            if status == 'ended':
                details = self.channels[channel_id]['_recording_metadata']
                if 'recording_started_at' in details:
                    details.setdefault('recording_ended_at', utc_now())
            self.channels[channel_id]['status'] = status
            return self.channel(channel_id)
