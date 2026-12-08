"""Offline metering must not call providers, write Studio archives or mix usage."""
import json
import os
import time
from decimal import Decimal
from pathlib import Path

import httpx
from fastapi.testclient import TestClient

from app.config import Settings
from app.serverApp import create_app
from app.studioAdapter import StudioAdapter


def test_offline_microphone_and_translation(monkeypatch):
    monkeypatch.setenv('SERMON_METER_TEST_MODE', 'true')
    monkeypatch.setenv('SERMON_SHOW_PROVIDER_COSTS', 'true')
    def no_network(*args, **kwargs):
        raise AssertionError('External provider or Studio archive call attempted')
    monkeypatch.setattr('app.openAiStream.connect', no_network)
    adapter = StudioAdapter('https://api.integribyte.io', 'test-installation', True,
                            transport=httpx.MockTransport(no_network))
    monkeypatch.setattr(httpx.AsyncClient, 'post', no_network)
    config = Settings(redis_url='', require_redis=False, allowed_origins=(), openai_api_key='',
                      transcribe_model='gpt-live-transcribe', translate_model='gpt-5-mini',
                      translate_enabled=True, max_translation_languages=4,
                      studio_api_url='https://api.integribyte.io', studio_installation_key='test-installation',
                      studio_sync=True)
    def verified(token):
        assert token == 'test-token'
        return {'sub': 'speaker', 'oid': 'org', 'sid': 'session', 'exp': int(time.time()) + 300}
    auth = {'Authorization': 'Bearer test-token'}
    app = create_app(settings=config, studio_verifier=verified, studio=adapter)
    with TestClient(app) as client:
        assert client.get('/health').json()['meter_test_mode'] is True
        assert client.get('/health').json()['openai_enabled'] is False
        assert client.get('/api/account/usage').status_code == 401
        channel = client.post('/api/channels', headers=auth, json={'title':'Meter test'}).json()['channel']
        assert not channel['studio_synced']
        channel_id = channel['channel_id']
        path = '/ws/channels/' + channel_id
        with client.websocket_connect(path) as listener:
            listener.send_json({'type':'hello','role':'listener','language':'es'})
            while listener.receive_json()['type'] != 'snapshot':
                pass
            with client.websocket_connect(path) as speaker:
                speaker.send_json({'type':'hello','role':'speaker','access_token':'test-token'})
                while speaker.receive_json()['type'] != 'snapshot':
                    pass
                speaker.send_json({'type':'start_audio'})
                while speaker.receive_json()['type'] != 'audio_started':
                    pass
                for _ in range(10):
                    speaker.send_bytes(b'\x00\x00' * 2400)
                speaker.send_json({'type':'commit_audio'})
                while True:
                    event = listener.receive_json()
                    if event['type'] == 'segment_updated':
                        assert 'METER TEST' in event['segment']['captions']['es']['text']
                        break
                speaker.send_json({'type':'stop_audio'})
                while speaker.receive_json()['type'] != 'audio_stopped':
                    pass
        usage = client.get('/api/account/usage', headers=auth).json()
        assert usage['simulated'] is True and usage['transcription_seconds'] == 1
        assert usage['translation_requests'] == 1 and usage['translation_input_tokens'] == 600
        assert usage['translation_output_tokens'] == 200
        original = Path(os.environ['SERMON_USAGE_DIAGNOSTICS_DIR'])
        assert not list(original.rglob('*.json'))
        row, = list(original.with_name(original.name + 'Test').rglob('*.json'))
        data = json.loads(row.read_text())
        assert data['simulated'] and data['status'] == 'finalized' and data['audio_bytes'] == 48000
        assert Decimal(data['provider_cost_usd']) == Decimal('0.000810833333')
        assert data['credits_consumed'] is None
