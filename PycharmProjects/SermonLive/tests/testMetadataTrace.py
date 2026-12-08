import json
import logging
from uuid import uuid4

import httpx
from fastapi.testclient import TestClient
from app.metadataTrace import DESCRIPTIVE, TIMING, trace_key
from app.serverApp import create_app
from app.studioAdapter import StudioAdapter
from testStudioIntegrationBoundary import settings, verified, grants


def test_trace_reports_actual_mock_request_and_response_without_secrets(caplog):
    key = 'trace_fixture_123456789012345'
    secret_ref = str(uuid4())
    metadata = {'sermon_series': 'PRIVATE SERIES', 'sermon_category': 'bible_study',
                'description': 'PRIVATE DESCRIPTION', 'church_name': 'PRIVATE CHURCH', 'location_name': 'PRIVATE LOCATION'}
    received = []
    def submit(request):
        received.append(json.loads(request.content))
        return httpx.Response(201, json={'record_ref': secret_ref, 'status': 'created', 'detail': 'PRIVATE UPSTREAM'})
    allowed = grants()
    for grant in allowed:
        if grant['resource_key'] == 'sermon_channels':
            grant['field_keys'] += [*DESCRIPTIVE, *TIMING]
    adapter = StudioAdapter('https://api.integribyte.io', 'test-installation', True, transport=httpx.MockTransport(submit))
    with caplog.at_level(logging.INFO, logger='uvicorn.error'):
        with TestClient(create_app(settings=settings(True), studio_verifier=verified, studio=adapter)) as client:
            body = {'channel_key': key, 'title': 'PRIVATE TITLE', 'capabilities': allowed, **metadata}
            headers = {'Authorization': 'Bearer verified-test-token'}
            assert client.post('/api/channels', json=body, headers=headers).status_code == 201
            # No second upstream call for a local idempotent retry.
            assert client.post('/api/channels', json=body, headers=headers).status_code == 201
    assert len(received) == 1
    assert all(received[0]['payload_json'][k] == v for k, v in metadata.items())
    entries = [json.loads(r.message.split('[sermo-metadata] ', 1)[1]) for r in caplog.records if '[sermo-metadata] ' in r.message]
    stages = {e['stage']: e for e in entries}
    assert {'backend_received', 'submit_grants', 'studio_request', 'studio_response', 'backend_created', 'backend_reused_existing'} <= stages.keys()
    assert all(e['trace'] == trace_key(key) for e in entries)
    assert stages['studio_response']['http_status'] == 201
    assert stages['studio_response']['response']['record_ref_valid'] is True
    assert stages['studio_response']['response']['status'] == 'created'
    assert stages['submit_grants']['missing'] == []
    assert set(metadata) <= stages['studio_request']['body']['payload_json'].keys()
    trace = json.dumps(entries)
    for value in (key, secret_ref, 'verified-test-token', 'PRIVATE', 'test-installation'):
        assert value not in trace
    # Print only synthetic, redacted request evidence when run with pytest -s.
    print(json.dumps(entries, indent=2))
