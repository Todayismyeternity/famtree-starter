"""Feature routers preserve the stable Sermo contract."""
from __future__ import annotations

from fastapi.testclient import TestClient

from app.config import Settings
from app.serverApp import LOCAL_TEST_SPEAKER_TOKEN, create_app
from app.channelStore import Store
from app.liveHub import LiveHub


def test_organized_features_keep_core_routes():
    config = Settings(redis_url='', require_redis=False, allowed_origins=('http://localhost:51713',),
                      openai_api_key='', transcribe_model='gpt-live-transcribe', translate_model='gpt-5-mini',
                      translate_enabled=False, max_translation_languages=4, studio_api_url='',
                      studio_installation_key='', studio_sync=False, local_test_mode=True)
    app = create_app(settings=config, store=Store(), hub=LiveHub('', False))
    paths = {getattr(route, 'path', '') for route in app.routes}
    assert {'/health', '/api/me', '/api/channels', '/api/channels/{channel_id}',
            '/api/channels/{channel_id}/segments',
            '/api/channels/{channel_id}/segments/{sequence}/revisions',
            '/api/channels/{channel_id}/status', '/ws/channels/{channel_id}',
            '/api/account/usage', '/api/donations/status'} <= paths
    with TestClient(app) as client:
        status = client.get('/api/donations/status')
        assert status.status_code == 200
        assert status.json()['payments_enabled'] is False
        assert client.get('/api/account/usage').status_code == 401
        authorized = client.get('/api/account/usage', headers={
            'Authorization': f'Bearer {LOCAL_TEST_SPEAKER_TOKEN}', 'Origin': 'http://localhost:51713'})
        assert authorized.status_code == 200
        assert authorized.json()['usage_available'] is True
        assert authorized.json()['storage_mode'] == 'local_diagnostics'
        assert authorized.json()['transcription_seconds'] == 0
