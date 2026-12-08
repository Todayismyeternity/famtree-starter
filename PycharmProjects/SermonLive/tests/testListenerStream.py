"""Anonymous listeners receive the same live sequence without speaker credentials."""
from fastapi.testclient import TestClient

from app.serverApp import create_app
from testStudioIntegrationBoundary import settings, verified

AUTH = {'Authorization': 'Bearer verified-test-token'}


def receive_kind(socket, kind):
    for _ in range(12):
        message = socket.receive_json()
        if message['type'] == kind:
            return message
    raise AssertionError(f'Missing {kind} event')


def test_listener_snapshot_live_append_revision_and_reconnect():
    app = create_app(settings=settings(), studio_verifier=verified)
    with TestClient(app) as client:
        channel = client.post('/api/channels', headers=AUTH, json={'title': 'Live reading', 'source_language': 'en'}).json()['channel']
        key = channel['channel_id']
        path = f'/api/channels/{key}'
        assert client.post(path + '/segments', headers=AUTH, json={'source_text': 'First sentence.'}).status_code == 201
        public = client.get(path).json()
        assert public['translation_enabled'] is False
        assert [s['source_text'] for s in public['segments']] == ['First sentence.']
        with client.websocket_connect(f'/ws/channels/{key}') as listener:
            listener.send_json({'type': 'hello', 'role': 'listener', 'language': 'es'})
            snapshot = receive_kind(listener, 'snapshot')['channel']
            assert snapshot['translation_enabled'] is False
            assert snapshot['listeners'] == 1
            assert snapshot['segments'][0]['captions']['en']['text'] == 'First sentence.'
            with client.websocket_connect(f'/ws/channels/{key}') as speaker:
                speaker.send_json({'type': 'hello', 'role': 'speaker', 'access_token': 'verified-test-token'})
                receive_kind(speaker, 'snapshot')
                speaker.send_json({'type': 'source_text', 'text': 'Second sentence.'})
                second = receive_kind(listener, 'segment_added')['segment']
                assert second['sequence'] == 2
                assert second['source_text'] == 'Second sentence.'
                assert second['captions']['en']['text'] == 'Second sentence.'
                assert 'es' not in second['captions']
                listener.send_json({'type': 'select_language', 'language': 'fr'})
                for _ in range(4):
                    event = receive_kind(listener, 'presence')
                    if event['language_demand'] == {'fr': 1}:
                        break
                else:
                    raise AssertionError('Listener language did not update')
                assert client.post(path + '/segments/2/revisions', headers=AUTH,
                                   json={'language': 'en', 'text': 'Second sentence corrected.'}).status_code == 200
                corrected = receive_kind(listener, 'segment_updated')['segment']
                assert corrected['sequence'] == 2
                assert corrected['captions']['en']['text'] == 'Second sentence corrected.'
                assert corrected['captions']['en']['version'] == 2
                speaker.send_json({'type': 'source_text', 'text': 'Third sentence.'})
                assert receive_kind(listener, 'segment_added')['segment']['sequence'] == 3
        with client.websocket_connect(f'/ws/channels/{key}') as listener:
            listener.send_json({'type': 'hello', 'role': 'listener', 'language': 'fr'})
            snapshot = receive_kind(listener, 'snapshot')['channel']
            assert [s['sequence'] for s in snapshot['segments']] == [1, 2, 3]
            assert snapshot['segments'][1]['captions']['en']['version'] == 2
            assert client.post(path + '/status', headers=AUTH, json={'status': 'ended'}).status_code == 200
            assert receive_kind(listener, 'status')['status'] == 'ended'
