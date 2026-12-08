"""Private dispatch provenance only; never asserts a verified billing classification."""
from hashlib import sha256
from pathlib import Path
import os
import re

from websockets.asyncio.client import connect

TEXT_ENDPOINT = 'https://api.openai.com/v1/responses'
AUDIO_ENDPOINT = 'wss://api.openai.com/v1/realtime?intent=transcription'
TEXT_REQUESTED_TIER = 'default'


class DirectOpenAIConnect(connect):
    """Reject every redirect instead of forwarding authorization to another route."""
    def process_redirect(self, exc: Exception) -> Exception:
        return exc


def dispatch_context(*, endpoint: str, model: str, requested_tier: str | None, source_file: str) -> dict:
    project = os.getenv('SERMO_USAGE_PROJECT_REF', '')
    try:
        digest = sha256(Path(source_file).read_bytes()).hexdigest()
    except OSError:
        digest = None
    # This is the existing configured project claim, NOT verified credential
    # ownership. A source digest is not a trusted deployed revision attestation.
    return {'configured_endpoint': endpoint, 'requested_model': model,
            'requested_service_tier': requested_tier,
            'configured_project_ref': project if re.fullmatch(r'proj_[A-Za-z0-9_-]{1,160}', project) else None,
            'producer_source_sha256': digest, 'deployment_revision': None,
            'credential_binding_verified': False,
            'routing_policy': 'direct_tls_no_redirect', 'billing_classification_verified': False}
