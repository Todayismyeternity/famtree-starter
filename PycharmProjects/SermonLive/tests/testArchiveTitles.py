import asyncio

from app.archiveSync import ArchiveSync, archive_title
from app.studioAdapter import REQUIRED


class Adapter:
    def __init__(self):
        self.calls = []

    async def submit(self, workflow, token, submit_id, title, payload):
        self.calls.append((workflow, submit_id, title, payload))
        return f'ref-{len(self.calls)}'


def test_named_final_archive_preserves_keys_and_payload():
    async def exercise():
        adapter = Adapter()
        sync = ArchiveSync(adapter, None)
        grants = [{'resource_type': 'workflow', 'operation': 'submit',
                   'resource_key': key, 'field_keys': list(fields)} for key, fields in REQUIRED.items()]
        await sync.create('room-key', 'token', grants, 'Faith and Hope', '', 'Speaker', 'en')
        sync.finalize('room-key', {'source_language': 'en', 'segments': [
            {'sequence': 1, 'source_text': 'Hello', 'captions': {'en': {'text': 'Hello'}, 'es': {'text': 'Hola'}}},
            {'sequence': 2, 'source_text': 'World', 'captions': {'en': {'text': 'World'}, 'es': {'text': 'Mundo'}}},
        ]})
        await sync.flush('room-key')
        assert [x[2] for x in adapter.calls] == ['Faith and Hope', 'Faith and Hope — English Transcript', 'Faith and Hope — Spanish Translation']
        assert [x[1] for x in adapter.calls] == ['room-key:channel', 'room-key:transcript:final', 'room-key:final:es:1']
        assert adapter.calls[1][3] == {'channel_record_ref': 'ref-1', 'sequence_number': 1, 'source_text': 'Hello World', 'source_language': 'en'}
        assert adapter.calls[2][3] == {'segment_record_ref': 'ref-2', 'language_code': 'es', 'revision_number': 1, 'caption_text': 'Hola Mundo'}
        assert sync.status('room-key')['state'] == 'saved'
        await sync.flush('room-key')
        assert len(adapter.calls) == 3
    asyncio.run(exercise())


def test_archive_title_length_and_fallback():
    title = archive_title('X'*250, 'es', translated=True)
    assert len(title) == 255
    assert title.endswith(' — Spanish Translation')
    assert archive_title(' ', 'en') == 'Untitled recording — English Transcript'
    assert archive_title('Example', 'fr') == 'Example — French Transcript'
