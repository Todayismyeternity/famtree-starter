"""Authenticated Studio Workflow record submission."""
from __future__ import annotations

from typing import Any
from uuid import UUID
from urllib.parse import quote

import httpx
import logging
import json

from .metadataTrace import emit, safe_submission, safe_response
from .deletionDiagnostics import fingerprint, response_rejection, inspect_rejected_deletion, studio_request_id

logger = logging.getLogger(__name__)


class StudioPersistenceNotConfigured(RuntimeError):
    pass


class StudioWriteError(RuntimeError):
    pass


class StudioDeletionRejected(StudioWriteError):
    def __init__(self, status: int, message: str):
        super().__init__(message)
        self.status = status


REQUIRED = {
    'sermon_channels': {'channel_key', 'sermon_title', 'source_language'},
    'sermon_transcript_segments': {'channel_record_ref', 'sequence_number', 'source_text', 'source_language'},
    'sermon_caption_versions': {'segment_record_ref', 'language_code', 'revision_number', 'caption_text'},
}


def approved_fields(capabilities: Any) -> dict[str, set[str]]:
    entries = capabilities.get('grants') if isinstance(capabilities, dict) else capabilities
    if not isinstance(entries, list):
        raise StudioPersistenceNotConfigured('Sign in again to obtain Studio submission capabilities.')
    result: dict[str, set[str]] = {}
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        key = entry.get('resource_key')
        fields = entry.get('field_keys')
        if (entry.get('resource_type') == 'workflow' and entry.get('operation') == 'submit'
                and isinstance(key, str) and key in REQUIRED and isinstance(fields, list)):
            result.setdefault(key, set()).update(x for x in fields if isinstance(x, str))
    for key, required in REQUIRED.items():
        if not required <= result.get(key, set()):
            raise StudioPersistenceNotConfigured(f'Studio submit grant missing required fields for {key}.')
    return result


class StudioAdapter:
    def __init__(self, base_url: str, installation_key: str, enabled: bool, *, transport=None):
        self.base_url = base_url.rstrip('/')
        self.installation_key = installation_key
        self.enabled = enabled
        self.transport = transport
        if enabled and not installation_key:
            raise ValueError('SERMON_STUDIO_INSTALLATION_KEY required with SERMON_STUDIO_SYNC=true')
        if enabled and not self.base_url.startswith('https://'):
            raise ValueError('Studio persistence requires HTTPS')

    async def submit(self, workflow: str, token: str, submit_id: str, title: str,
                     payload: dict[str, Any]) -> str:
        if not self.enabled or workflow not in REQUIRED or not token:
            raise StudioPersistenceNotConfigured('Studio submission is disabled or unauthenticated.')
        if not REQUIRED[workflow] <= payload.keys():
            raise StudioWriteError('Incomplete workflow payload.')
        url = (f'{self.base_url}/api/v1/app-runtime/{quote(self.installation_key, safe="")}'
               f'/workflows/{workflow}/records')
        body = {'title': title[:255], 'client_submit_id': submit_id, 'payload_json': payload}
        channel_key = payload.get('channel_key')
        is_channel = workflow == 'sermon_channels'
        if is_channel:
            emit('studio_request', channel_key, method='POST', endpoint='/workflows/sermon_channels/records', body=safe_submission(body))
        try:
            async with httpx.AsyncClient(timeout=12, transport=self.transport) as client:
                response = await client.post(url, headers={'Authorization': f'Bearer {token}'}, json=body)
        except Exception as exc:
            if is_channel:
                emit('studio_transport_error', channel_key, error_type=type(exc).__name__)
            raise
        if is_channel:
            emit('studio_response', channel_key, http_status=response.status_code, response=safe_response(response))
        if not 200 <= response.status_code < 300:
            logger.warning('[studio-write] workflow=%s upstream_status=%s reason=rejected', workflow, response.status_code)
            raise StudioWriteError(f'Studio rejected {workflow} (HTTP {response.status_code}). Check Studio logs and grants.')
        try:
            ref = response.json()['record_ref']
            return str(UUID(ref))
        except (KeyError, ValueError, TypeError, AttributeError) as exc:
            logger.warning('[studio-write] workflow=%s upstream_status=%s reason=missing_record_ref', workflow, response.status_code)
            raise StudioWriteError('Studio response missing a valid record_ref; deploy the reference patch.') from exc

    async def delete_transcript(self, token: str, server_key: str, channel_key: str) -> dict[str, Any]:
        if not self.enabled or not token or not server_key:
            raise StudioPersistenceNotConfigured('Studio transcript deletion is not configured.')
        url = (f'{self.base_url}/api/v1/app-runtime/{quote(self.installation_key, safe="")}'
               '/actions/sermo_delete_transcript/execute')
        trace = fingerprint(channel_key)
        logger.info('[sermo-delete] studio request %s', json.dumps({'trace': trace, 'credential_present': True}))
        try:
            async with httpx.AsyncClient(timeout=15, transport=self.transport, follow_redirects=False) as client:
                response = await client.post(url, headers={'Authorization': f'Bearer {token}',
                    'X-IntegriByte-Server-Key': server_key, 'Content-Type': 'application/json'},
                    json={'schema_version': 1, 'record_key': channel_key})
        except httpx.HTTPError:
            logger.warning('[sermo-delete] studio response %s', json.dumps({'trace': trace, 'http_status': None, 'state': 'transport_uncertain'}))
            raise
        if response.status_code != 200:
            rejection = response_rejection(response)
            logger.warning('[sermo-delete] studio response %s', json.dumps({'trace': trace, 'http_status': response.status_code, 'studio_request_id': studio_request_id(response), **rejection}))
            if response.status_code == 409:
                inspection = await inspect_rejected_deletion(url.rsplit('/actions/', 1)[0], token, channel_key, self.transport)
                logger.warning('[sermo-delete] studio verification %s', json.dumps({'trace': trace, **inspection}))
            reason = rejection['blocked'] or rejection['code']
            message = reason if reason != 'unrecognized_studio_rejection' else 'Studio transcript deletion rejected.'
            raise StudioDeletionRejected(response.status_code if response.status_code in (401, 403, 409, 503) else 502, message)
        try:
            receipt = response.json()
        except (ValueError, TypeError) as exc:
            logger.warning('[sermo-delete] studio response %s', json.dumps({'trace': trace, 'http_status': 200, 'receipt_status': 'invalid'}))
            raise StudioWriteError('Studio deletion was not confirmed. Retry the same recording.') from exc
        if not isinstance(receipt, dict) or not (receipt.get('status') in ('duplicate', 'deleted') and receipt.get('deleted') is True):
            logger.warning('[sermo-delete] studio response %s', json.dumps({'trace': trace, 'http_status': 200, 'receipt_status': 'invalid'}))
            raise StudioWriteError('Studio deletion was not confirmed. Retry the same recording.')
        logger.info('[sermo-delete] studio response %s', json.dumps({'trace': trace, 'http_status': 200, 'studio_request_id': studio_request_id(response), 'receipt_status': receipt['status'], 'deleted': True}))
        return {'status': receipt['status'], 'deleted': True}
