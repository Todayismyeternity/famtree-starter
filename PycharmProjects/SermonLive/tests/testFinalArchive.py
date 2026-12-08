from app.archiveSync import Archive, ArchiveSync
from app.channelStore import Store


def test_final_snapshot_complete_languages_and_empty_recording():
    sync = ArchiveSync(None, Store())
    sync.channels['one'] = Archive('test', {}, 'ref')
    snapshot = {'source_language':'en', 'segments':[
        {'sequence':2,'source_text':'World','captions':{'en':{'text':'World'},'es':{'text':'mundo'}}},
        {'sequence':1,'source_text':'Hello','captions':{'en':{'text':'Hello'},'es':{'text':'Hola'},'fr':{'text':'Bonjour'}}}]}
    sync.finalize('one', snapshot)
    archive = sync.channels['one']
    assert archive.source_text == 'Hello World'
    assert archive.caption_texts == {'es':'Hola mundo'}
    assert archive.omitted_languages == ['fr']
    assert sync.status('one')['pending'] == 2
    snapshot['segments'][0]['source_text'] = 'changed'
    sync.finalize('one', snapshot)
    assert archive.source_text == 'Hello World'
    sync.channels['empty'] = Archive('test', {}, 'ref')
    sync.finalize('empty', {'source_language':'en','segments':[]})
    assert sync.status('empty')['state'] == 'empty'
    assert sync.status('empty')['pending'] == 0
