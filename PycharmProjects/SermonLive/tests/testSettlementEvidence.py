import asyncio
import json
import httpx
import pytest
from app.settlementEvidence import observe, summarize
from app.usageMeter import UsageMeter, utc_month
from app.roomUsage import RoomUsage
from app.openAiStream import TranscriptionStream
from app.translationService import TranslationService
from app.channelStore import Store
from app.liveHub import LiveHub


def response():
    return {'id':'resp_genuine_fixture','model':'gpt-6.1-terra','status':'completed','service_tier':'default','processing_region':'global',
            'usage':{'input_tokens':100,'output_tokens':20,'input_tokens_details':{'cached_tokens':10,'cache_write_tokens':30,'cache_write_tokens_details':{'ttl_30m_tokens':20,'ttl_12h_tokens':10}}}}


def test_exact_breakdown_and_duplicate():
    e=observe('translation_request',response(),request_id='req_fixture')
    assert e['uncached_input_tokens']==60 and e['usage_complete']
    assert e['provider_request_id']=='req_fixture' and e['provider_response_id']=='resp_genuine_fixture'
    s=summarize([e,e],expected_translations=2,expected_turns=0)
    assert s['duplicate_observations']==1 and not s['chargeable'] and not s['transmitted']


def test_missing_lifetime_and_region_not_inferred():
    r=response(); del r['processing_region']; del r['usage']['input_tokens_details']['cache_write_tokens_details']
    e=observe('translation_request',r)
    assert e['cache_write_30m_tokens'] is None and e['uncached_input_tokens'] is None and e['processing_region'] is None
    assert not e['usage_complete']


def test_context_threshold_and_invalid_breakdown():
    r=response(); r['usage']['input_tokens']=272001
    assert observe('translation_request',r)['context_classification']=='long'
    r['usage']['input_tokens']=20
    assert observe('translation_request',r)['uncached_input_tokens'] is None


@pytest.mark.asyncio
async def test_realtime_reference_and_room_wire_unchanged(caplog):
    hub=LiveHub('',False); meter=UsageMeter(hub,capture_evidence=True)
    sid=await meter.start_session('org:user','room')
    async def noop(*args): pass
    stream=TranscriptionStream('fake','configured-model','en',noop,noop,noop)
    stream.provider_session={'session_id':'sess_fixture','model':'actual-model'}
    async def receive(e): await meter.record_turn('org:user','room',e,session_id=sid)
    stream.on_usage=receive
    e={'type':'conversation.item.input_audio_transcription.completed','event_id':'event_fixture','item_id':'item_fixture','usage':{'seconds':1.25}}
    await stream._meter_turn(e); await stream._meter_turn(e)
    entries=meter.provider_observations['room']; assert len(entries)==1
    assert entries[0]['actual_model']=='actual-model' and entries[0]['provider_item_id']=='item_fixture'
    assert entries[0]['provider_request_id'] is None and entries[0]['provider_audio_seconds']=='1.25'
    await meter.finish_session(sid)
    caplog.set_level('INFO')
    room=RoomUsage(meter,'room'); data=await room.snapshot(final=True)
    assert data['transcription_turns']==1 and 'settlement_evidence' not in data and 'item_fixture' not in json.dumps(data)
    assert '[sermo-provider-evidence]' in caplog.text and 'item_fixture' not in caplog.text
    for tag in ('[sermo-settlement-shadow]', '[sermo-provider-evidence]'):
        logged = next(r.message for r in caplog.records if r.message.startswith(tag))
        summary = json.loads(logged[len(tag):].strip())
        assert summary['chargeable'] is False and summary['financially_eligible'] is False


@pytest.mark.asyncio
async def test_translation_captures_response_header_with_actual_service():
    store,hub=Store(),LiveHub('',False); owner='org:user'; store.ensure_studio_speaker(owner)
    channel=store.create_channel(owner,'Title','','Speaker','en')['channel_id']
    meter=UsageMeter(hub,capture_evidence=True,text_model='gpt-6.1-terra')
    service=TranslationService(store,hub,'fake','gpt-6.1-terra',True,2,usage=meter)
    r=response(); r['output']=[{'content':[{'type':'output_text','text':'{"translations":[{"sequence":1,"text":"Hola"}]}'}]}]
    r.pop('processing_region'); r.pop('service_tier')
    def handle(req):
        assert str(req.url) == 'https://api.openai.com/v1/responses'
        assert json.loads(req.content)['service_tier'] == 'default'
        return httpx.Response(200,json=r,headers={'x-request-id':'req_fixture'})
    service._client=httpx.AsyncClient(transport=httpx.MockTransport(handle))
    try:
        service.submit(channel,store.append_segment(channel,'Hello','en'),'en','es')
        await asyncio.gather(*list(service.tasks))
        row = meter.provider_observations[channel][0]
        assert row['provider_request_id']=='req_fixture'
        assert row['service_tier'] is None and row['region']=='unknown'
        assert row['dispatch_context']['requested_service_tier']=='default'
        assert row['dispatch_context']['credential_binding_verified'] is False
        assert row['dispatch_context']['billing_classification_verified'] is False
        assert not row['usage_complete']
        assert store.channel(channel)['segments'][0]['captions']['es']['text']=='Hola'
    finally: await service.close()


def test_simulated_capture_disabled():
    assert not UsageMeter(None,capture_evidence=True,simulated=True).capture_evidence


def test_wire_observation_records_outcome_and_explicit_duration_basis():
    session = {'session_id': 'sess_fixture', 'model': 'gpt-live-transcribe', 'service_tier': 'default', 'processing_region': 'global'}
    event = {'type': 'conversation.item.input_audio_transcription.completed', 'item_id': 'item_fixture', 'usage': {'type': 'duration', 'seconds': 1.25}}
    row = observe('transcription_turn', event, session=session)
    assert row['provider_outcome'] == 'succeeded' and row['duration_basis'] == 'provider_item_duration'
    assert row['provider_audio_seconds'] == '1.25'
    del event['usage']['type']
    assert observe('transcription_turn', event, session=session)['duration_basis'] is None
    event['type'] = 'conversation.item.input_audio_transcription.failed'
    assert observe('transcription_turn', event, session=session)['provider_outcome'] == 'failed'
    assert observe('translation_request', response())['provider_outcome'] == 'succeeded'
    assert observe('translation_request', None)['provider_outcome'] == 'unknown'
