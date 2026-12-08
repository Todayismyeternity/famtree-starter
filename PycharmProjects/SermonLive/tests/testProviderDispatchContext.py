import json
from pathlib import Path
from app.providerDispatchContext import AUDIO_ENDPOINT, TEXT_ENDPOINT, DirectOpenAIConnect, dispatch_context
from app.settlementEvidence import observe
from app.translationService import TranslationService


def test_provenance_never_confuses_claim_with_verified_binding(monkeypatch):
    monkeypatch.setenv('SERMO_USAGE_PROJECT_REF', 'proj_fixture')
    monkeypatch.setenv('OPENAI_API_KEY', 'do-not-retain')
    ctx = dispatch_context(endpoint=TEXT_ENDPOINT, model='gpt-6-luna', requested_tier='default', source_file=__file__)
    assert ctx['configured_project_ref'] == 'proj_fixture'
    assert len(ctx['producer_source_sha256']) == 64
    assert ctx['deployment_revision'] is None and not ctx['credential_binding_verified']
    assert 'do-not-retain' not in json.dumps(ctx)
    row = observe('translation_request', {'model': 'gpt-6-luna'}, dispatch=ctx)
    assert row['service_tier'] is None and row['region'] == 'unknown'
    assert row['dispatch_context'] == ctx and not row['usage_complete']


def test_audio_tier_never_inferred_and_redirect_not_followed():
    ctx = dispatch_context(endpoint=AUDIO_ENDPOINT, model='gpt-live-transcribe', requested_tier=None, source_file=__file__)
    row = observe('transcription_turn', {'type':'conversation.item.input_audio_transcription.completed','item_id':'item_fixture','usage':{'type':'duration','seconds':1}}, session={'model':'gpt-live-transcribe','session_id':'sess_fixture','dispatch_context':ctx})
    assert row['dispatch_context']['requested_service_tier'] is None
    assert row['service_tier'] is None and row['region'] == 'unknown'
    assert row['provider_audio_seconds'] == '1' and row['duration_basis']=='provider_item_duration'
    error=RuntimeError('redirect rejected')
    assert DirectOpenAIConnect.process_redirect(None, error) is error


def test_bad_project_claim_and_missing_source_not_invented(monkeypatch):
    monkeypatch.setenv('SERMO_USAGE_PROJECT_REF', 'not-a-project')
    ctx=dispatch_context(endpoint=TEXT_ENDPOINT, model='gpt-6-luna', requested_tier='default', source_file='/nonexistent/provider.py')
    assert ctx['configured_project_ref'] is None and ctx['producer_source_sha256'] is None
