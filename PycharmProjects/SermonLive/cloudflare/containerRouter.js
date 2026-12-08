import {DurableObject,WorkerEntrypoint} from 'cloudflare:workers';
import {RoomFinancialLifecycle,selectFinancialMode} from './roomFinancialLifecycle.js';
import {financialFailure,atFinancialStage} from './phase1bSettlementClient.js';
import {roomKeyPattern,route,json,error,ownerMatches,usagePayload} from './roomRouting.js';
import {verifyStudio,studioAuthReason} from './studioJwt.js';
import {accountUsage} from './accountUsage.js';
import {deletionFingerprint,readDeletionRejection,inspectRejectedDeletion,studioRequestId} from './deletionDiagnostics.js';
import {retainLifecycle,readLifecycle,deliverLifecycle,lifecycleIdentity,lifecycleStatus} from './recordingLifecycle.js';
import {checkpointEvidence,purgeEvidence} from './shadowEvidence.js';
import {probeEvidenceContract,probeSettlementContract,contractDiagnostics} from './usageEvidenceContract.js';
import {evidenceProjectForNewRoom,prepareEvidence,uploadEvidencePages,purgeWireEvidence,usageAckDiagnostics,readFinalObservations} from './usageEvidenceTransport.js';
const PORT=8099,POLL=15000,IDLE=900000,RETENTION=86400000;
const terminal=room=>room&&['closed','interrupted'].includes(room.status);
// One-recording incident recovery: replay only the already accepted immutable
// event after Studio's canonical JSONB hashing repair. No public recovery route.
const canonicalReplayChannel='VL5Rz44G6_nNfMXOi5WLDYxK1QxIURgx';
async function replayCanonicalEvidence(room,env){
 if(room.channel_key!==canonicalReplayChannel||room.financial_mode!=='sandbox'||room.financial_settlement_status==='settled')return {state:'not_applicable'};
 if(room.canonical_hash_replay_v1?.state==='acknowledged')return {state:'acknowledged'};
 if(room.status!=='closed'||room.delivery!=='sent'||room.compacted||typeof room.terminal_usage_body!=='string')return {state:'blocked',reason:'original_accepted_event_unavailable'};
 let event,url;
 try{
  event=JSON.parse(room.terminal_usage_body);
  if(event.schema_version!==1||event.generation!==1||event.channel_key!==room.channel_key||event.event_id!==`sermo:${room.channel_key}:1:final`||event.owner_id!==room.owner_id||event.organization_id!==room.organization_id||event.outcome!=='closed'||event.completeness!=='final'||event.settlement_evidence?.complete!==true||!Array.isArray(event.settlement_evidence.requests)||room.evidence_page_count!==0)return {state:'blocked',reason:'original_event_identity_or_inline_evidence_mismatch'};
  const base=new URL(env.SERMON_STUDIO_API_URL),installation=env.SERMON_STUDIO_INSTALLATION_KEY;url=new URL(env.SERMO_USAGE_URL);
  if(base.protocol!=='https:'||url.origin!==base.origin||base.username||base.password||url.username||url.password||url.search||url.hash||typeof installation!=='string'||!/^[-_A-Za-z0-9]+$/.test(installation)||url.pathname!==`/api/v1/app-runtime/${installation}/usage-events`||typeof env.SERMO_USAGE_TOKEN!=='string'||!env.SERMO_USAGE_TOKEN.startsWith('isu_'))return {state:'blocked',reason:'usage_route_or_credential_unavailable'};
 }catch{return {state:'blocked',reason:'original_event_or_configuration_invalid'};}
 try{
  const response=await fetch(url,{method:'POST',redirect:'manual',signal:AbortSignal.timeout(10000),headers:{'Content-Type':'application/json',Authorization:`Bearer ${env.SERMO_USAGE_TOKEN}`,'Idempotency-Key':event.event_id},body:room.terminal_usage_body});
  if(!response.ok){await response.body?.cancel();return {state:'retry',reason:'studio_replay_rejected',studio_http_status:response.status};}
  const ack=await response.json();
  if(ack.accepted!==true||ack.event_id!==event.event_id)return {state:'retry',reason:'studio_replay_ack_invalid',studio_http_status:response.status};
  return {state:'acknowledged',studio_http_status:response.status};
 }catch{return {state:'retry',reason:'studio_replay_transport_uncertain'};}
}
const origins=env=>(env.SERMON_ALLOWED_ORIGINS||'').split(',').map(x=>x.trim()).filter(Boolean);
async function claims(req,env){try{return await verifyStudio(req,env);}catch(e){console.warn('sermo studio auth rejected',studioAuthReason(e));return null;}}
const configured=e=>!!(e.OPENAI_API_KEY&&e.SERMON_STUDIO_INSTALLATION_KEY&&e.SERMON_STUDIO_API_URL?.startsWith('https://')&&origins(e).length);
function cors(req,res,env){if(res.status===101)return res;const h=new Headers(res.headers),o=req.headers.get('Origin');h.set('Cache-Control','no-store');if(o&&origins(env).includes(o)){h.set('Access-Control-Allow-Origin',o);h.append('Vary','Origin');h.set('Access-Control-Allow-Methods','GET, POST, OPTIONS');h.set('Access-Control-Allow-Headers','Authorization, Content-Type');}return new Response(res.body,{status:res.status,headers:h});}
async function readCreate(req){const reader=req.body?.getReader();if(!reader)throw Error('missing body');let n=0;const chunks=[];for(;;){const {done,value}=await reader.read();if(done)break;n+=value.byteLength;if(n>65536){await reader.cancel();throw Error('body too large');}chunks.push(value);}return JSON.parse(await new Blob(chunks).text());}
// Log only known field names and validation categories; never input values or raw response bodies.
const usageFields=new Set('body detail usage schema_version event_id channel_key organization_id owner_id generation started_at ended_at outcome completeness checkpoint_at transcription_model translation_model runtime_seconds audio_seconds_forwarded audio_seconds_committed transcription_sessions transcription_segments transcription_turns transcription_provider_seconds transcription_input_tokens transcription_output_tokens transcription_usage_responses translation_requests translation_successes translation_responses translation_errors translation_input_tokens translation_cached_input_tokens translation_output_tokens translation_usage_responses translation_language_requests peak_listeners listener_seconds meter_schema_version simulated usage_complete translation_usage_missing transcription_usage_missing unknown_outcome_count estimated_provider_cost_usd'.split(' '));
const validationTypes=new Set('missing extra_forbidden int_type int_parsing int_from_float float_type float_parsing decimal_type decimal_parsing decimal_max_digits decimal_max_places decimal_whole_digits finite_number greater_than greater_than_equal less_than less_than_equal bool_type bool_parsing string_type string_pattern_mismatch string_too_long string_too_short dict_type list_type literal_error uuid_type uuid_parsing datetime_type datetime_parsing datetime_from_date_parsing value_error assertion_error model_type json_invalid type_error.integer type_error.float type_error.none.not_allowed value_error.extra value_error.missing value_error.decimal.max_places'.split(' '));
async function usageRejectionDetails(response){
 try{
  const reader=response.body?.getReader();if(!reader)return {kind:'empty'};const decoder=new TextDecoder();let body='',size=0;
  for(;;){const {done,value}=await reader.read();if(done)break;size+=value.byteLength;if(size>32768){await reader.cancel();return {kind:'oversized'};}body+=decoder.decode(value,{stream:true});}body+=decoder.decode();
  const parsed=JSON.parse(body),detail=parsed?.detail,errors=Array.isArray(detail)?detail:Array.isArray(detail?.errors)?detail.errors:Array.isArray(parsed?.errors)?parsed.errors:null;
  if(errors)return {kind:'validation',count:errors.length,errors:errors.slice(0,20).map(e=>({field:Array.isArray(e?.loc)?e.loc.slice(0,12).map(x=>usageFields.has(x)?x:'[other]').join('.'):null,type:validationTypes.has(e?.type)?e.type:'other'}))};
  return {kind:typeof detail==='string'?'custom_detail':typeof detail==='object'&&detail!==null?'custom_object':'unknown'};
 }catch{return {kind:'unreadable'};}
}
export default {async fetch(req,env){
 const origin=req.headers.get('Origin');if(origin&&!origins(env).includes(origin))return error(403,'Origin not permitted');
 const path=new URL(req.url).pathname,method=req.method,respond=r=>cors(req,r,env);
 try{
 if(method==='OPTIONS')return respond(new Response(null,{status:204}));
 if(method==='GET'&&path==='/health')return respond(json({status:'ok',service:'sermo-router',mode:'cloudflare',fanout:'room-memory',configured:configured(env),usage_delivery_configured:!!(env.SERMO_USAGE_URL&&env.SERMO_USAGE_TOKEN),local_test_mode:false}));
 if(method==='GET'&&path==='/ws/diagnostics'&&req.headers.get('Upgrade')?.toLowerCase()==='websocket'){const [client,server]=Object.values(new WebSocketPair());server.accept();server.send(JSON.stringify({type:'socket_ready',service:'sermo-router',fanout:'room-memory'}));server.close(1000,'Ready');return new Response(null,{status:101,webSocket:client});}
 if(method==='GET'&&path==='/api/donations/status')return respond(json({donations_enabled:false,payments_enabled:false}));
 if(method==='POST'&&['/api/auth/login','/api/auth/signup'].includes(path))return respond(error(410,'Speaker authentication is managed by IntegriByte Studio'));
 if(method==='POST'&&path==='/api/account/credits/test-add')return respond(error(403,'Test credit grants are disabled in Cloudflare'));
 if(method==='GET'&&['/api/channels','/api/account/usage','/api/me'].includes(path)){
  const who=await claims(req,env);if(!who)return respond(error(401,'Studio speaker token invalid or expired'));
  if(path==='/api/account/usage')return respond(await accountUsage(req,env));
  if(path==='/api/channels')return respond(error(410,'Recording history is managed by IntegriByte Studio Views'));
  return respond(json({display_name:typeof who.display_name==='string'?who.display_name:null,email:typeof who.email==='string'?who.email:null,identity_provider:'studio',temporary:true}));
 }
 if(method==='POST'&&path==='/api/transcripts/delete'){
  if(!await claims(req,env))return respond(error(401,'Studio speaker token invalid or expired'));
  let body;try{body=await readCreate(req);}catch{return respond(error(400,'Invalid deletion request'));}
  if(typeof body?.record_key!=='string'||!roomKeyPattern.test(body.record_key))return respond(error(422,'Invalid recording key'));
  const headers=new Headers(req.headers);headers.delete('Content-Length');headers.set('Content-Type','application/json');
  return respond(await env.SERMO_ROOMS.getByName(body.record_key).fetch(new Request(req.url,{method,headers,body:JSON.stringify({record_key:body.record_key})})));
 }
 const target=route(method,path);if(!target)return respond(error(404,'Unknown Sermo route'));
 if(target.kind==='create'){
  if(!configured(env))return respond(error(503,'Sermo secrets or origins not configured'));
  if(!await claims(req,env))return respond(error(401,'Studio speaker token invalid or expired'));
  let body;try{body=await readCreate(req);}catch{return respond(error(400,'Invalid or oversized room request'));}
  if(typeof body?.channel_key!=='string'||!roomKeyPattern.test(body.channel_key))return respond(error(422,'Stable channel key required'));
  const headers=new Headers(req.headers);headers.delete('Content-Length');
  return respond(await env.SERMO_ROOMS.getByName(body.channel_key).fetch(new Request(req.url,{method,headers,body:JSON.stringify(body)})));
 }
 if(target.kind==='socket'&&req.headers.get('Upgrade')?.toLowerCase()!=='websocket')return respond(error(426,'WebSocket upgrade required'));
 return respond(await env.SERMO_ROOMS.getByName(target.key).fetch(req));
 }catch(e){console.error('sermo router failure',e?.name);return respond(error(503,'Sermo runtime temporarily unavailable'));}
}};
// Named entrypoint, not a public Worker route. The container's intercepted
// virtual hostname is scoped to its own Durable Object via immutable props.
export class FinancialRoomGateway extends WorkerEntrypoint{
 async fetch(req){
  try{const u=new URL(req.url);if(req.method!=='POST'||u.hostname!=='sermo-financial.internal'||u.pathname!=='/permit'||u.search)return error(404,'Unknown financial route');
   const payload=await readCreate(req),id=this.env.SERMO_ROOMS.idFromString(this.ctx.props.containerId);
   return json(await this.env.SERMO_ROOMS.get(id).financialRpc(payload));
  }catch(e){return error(503,'Financial authorization unavailable');}
 }
}
export class SermoRoom extends DurableObject{
 constructor(ctx,env){super(ctx,env);this.creating=null;this.maintenance=null;this.deleting=false;this.financialTail=Promise.resolve();if(ctx.container?.running)void ctx.blockConcurrencyWhile(()=>ctx.container.setInactivityTimeout(IDLE));}
 async forward(req){const url=new URL(req.url);url.protocol='http:';url.host='container';const forwarded=new Request(url,req);forwarded.headers.delete('host');return this.ctx.container.getTcpPort(PORT).fetch(forwarded);}
 async internal(path){const r=await this.ctx.container.getTcpPort(PORT).fetch(`http://container${path}`,{signal:AbortSignal.timeout(4000)});if(!r.ok){await r.body?.cancel();throw Error('runtime probe failed');}return r.json();}
 financialSerial(fn){const run=this.financialTail.then(fn);this.financialTail=run.catch(()=>{});return run;}
 financial(room){return new RoomFinancialLifecycle(this.ctx.storage,this.env,room);}
 async financialRpc(payload){return this.financialSerial(async()=>{
  const room=await this.ctx.storage.get('room');if(room?.deleted||room?.financial_mode!=='sandbox'||!['live','finalizing'].includes(room.status))throw Error('financial_room_unavailable');
  const f=this.financial(room),keys=Object.keys(payload??{}).sort().join(',');
  if(payload?.action==='authorize'&&keys==='action,operations'&&room.status==='live')return {permits:await f.authorize(payload.operations)};
  if(payload?.action==='extend_audio'&&keys==='action,expected_max_audio_seconds,operation_key'&&room.status==='live')return {permit:await f.extendAudio(payload.operation_key,payload.expected_max_audio_seconds)};
  if(payload?.action==='block'&&keys==='action'){await f.block();return {accepted:true};}
  if(payload?.action==='bind'&&keys==='action,final,operation_key,provider_id'&&typeof payload.final==='boolean')return f.bind(payload.operation_key,payload.provider_id,{final:payload.final});
  throw Error('invalid_financial_action');
 });}
 async start(key,projectRef=null,financialMode='shadow'){const c=this.ctx.container;if(!c.running){
 if(financialMode==='sandbox')await c.interceptOutboundHttp('sermo-financial.internal',this.ctx.exports.FinancialRoomGateway({props:{containerId:this.ctx.id.toString()}}));
 c.start({enableInternet:true,env:{SERMO_FINANCIAL_ROOM:financialMode==='sandbox'?'true':'false',OPENAI_API_KEY:this.env.OPENAI_API_KEY,SERMO_USAGE_PROJECT_REF:projectRef||'',SERMON_STUDIO_INSTALLATION_KEY:this.env.SERMON_STUDIO_INSTALLATION_KEY,SERMON_STUDIO_API_URL:this.env.SERMON_STUDIO_API_URL,SERMON_ALLOWED_ORIGINS:this.env.SERMON_ALLOWED_ORIGINS,SERMON_STUDIO_SYNC:'true',SERMON_CREDIT_SETTLEMENT_ENABLED:'false',SERMON_METER_TEST_MODE:'false',SERMO_ROOM_KEY:key,SERMON_REQUIRE_REDIS:'false',SERMON_REDIS_URL:'',SERMON_LOCAL_TEST_MODE:'false',SERMON_DOCKER_LOCAL_TEST_PROXY:'false',SERMON_ASR_CAPTURE_WAV:'false',SERMON_ASR_LOG_TEXT:'false',SERMON_TRANSLATE_ENABLED:'true',SERMON_TRANSCRIBE_MODEL:this.env.SERMON_TRANSCRIBE_MODEL||'gpt-live-transcribe',SERMON_TRANSLATE_MODEL:this.env.SERMON_TRANSLATE_MODEL||'gpt-5-mini'}});}
 await c.setInactivityTimeout(IDLE);const until=Date.now()+45000;while(Date.now()<until){try{const h=await this.internal('/health');if(h.status==='ok'&&h.mode==='cloudflare-room'&&h.openai_enabled&&h.studio_sync&&(financialMode!=='sandbox'||h.financial_dispatch_ready===true))return;}catch{}await scheduler.wait(300);}throw Error('room startup timed out');}
 async create(req){const who=await claims(req,this.env);if(!who)return error(401,'Studio speaker token invalid or expired');const b=await req.clone().json(),key=b?.channel_key;
 if(typeof key!=='string'||!roomKeyPattern.test(key)||typeof b.title!=='string'||!b.title.trim()||b.title.length>250||!['en','es','fr','pt','de','it','hi','ru','zh','ko','ja','vi','id'].includes(b.source_language))return error(422,'Invalid recording details');
 if(this.deleting)return error(409,'Recording deletion in progress; retry shortly.');if(this.creating)return error(409,'Room creation in progress; retry the same request');const work=this.createOnce(req,who,key);this.creating=work;try{return await work;}finally{this.creating=null;}}
 async createOnce(req,who,key){if(this.maintenance)await this.maintenance;let room=await this.ctx.storage.get('room');if(room&&!ownerMatches(room,who))return error(403,'Room unavailable');if(room&&(room.deleted||['closed','interrupted'].includes(room.status)))return error(409,'Room cannot be reopened in phase one');if(room&&['live','finalizing'].includes(room.status)){if(!this.ctx.container.running)return error(503,'Broadcast interrupted');return this.forward(req);}
 if(!room){
  const contract=await probeSettlementContract(this.env),project=evidenceProjectForNewRoom(this.env),audio=this.env.SERMON_TRANSCRIBE_MODEL||'gpt-live-transcribe',text=this.env.SERMON_TRANSLATE_MODEL||'gpt-5-mini';
  let mode;try{mode=selectFinancialMode(contract,project,audio,text);}catch(e){const failure=financialFailure(e,'mode_selection');console.warn('sermo financial capability unavailable',JSON.stringify({...failure,capability:contractDiagnostics(contract)}));return error(503,`Studio settlement configuration is unavailable (${failure.reason})`);}
  room={channel_key:key,owner_id:who.sub,organization_id:who.oid,status:'creating',started_at:new Date().toISOString(),last_speaker_at:Date.now(),transcription_model:audio,translation_model:text,evidence_contract_probe_pending:true,shadow_upload_project:project,financial_mode:mode};
  if(mode==='sandbox'){room.financial_profile_key=contract.pricing_profile_key;room.financial_profile_expires_at=contract.pricing_profile_expires_at;}
 }
 await this.ctx.storage.put('room',room);await this.ctx.storage.setAlarm(Date.now()+POLL);
 try{
  await this.start(key,room.shadow_upload_project,room.financial_mode);const r=await this.forward(req);
  if(r.ok){
   // Parent exists in Studio now, but no public room route is available until
   // the hold is committed and the durable room is marked live.
   if(room.financial_mode==='sandbox'){
    try{const h=await this.financialSerial(async()=>{const f=await atFinancialStage('client_configuration',()=>this.financial(room));return f.initialize();});room.started_at=h.created_at;console.log('sermo financial reservation held');}
    catch(e){const failure=financialFailure(e);console.warn('sermo financial reservation unavailable',JSON.stringify(failure));try{await r.body?.cancel();}catch{}const status=failure.studio_http_status===402?402:503;return error(status,status===402?'Insufficient available credits':`Could not reserve credits (${failure.stage}: ${failure.transport??failure.rejection?.code??failure.reason}${failure.studio_http_status?`; Studio HTTP ${failure.studio_http_status}`:''}); retry the same recording`);}
   }
   room.status='live';room.last_speaker_at=Date.now();await this.ctx.storage.put('room',room);console.log('sermo room live',room.financial_mode??'shadow');
  }return r;
 }catch(e){console.warn('sermo create failed',e?.name);return error(503,'Container startup failed; retry the same recording');}}
 async ensureRetention(room){
  if(room.financial_mode==='sandbox'){if(room.financial_settlement_status==='settled')await this.ctx.storage.deleteAlarm();return;}
  if(!terminal(room)||room.delivery!=='sent'||room.compacted||(room.evidence_page_count>0&&room.evidence_upload_state!=='pages_complete'))return;
  if(!Number.isFinite(room.cleanup_at)){room.cleanup_at=Date.now()+RETENTION;await this.ctx.storage.put('room',room);}
  await this.ctx.storage.setAlarm(Math.max(Date.now()+1,room.cleanup_at));
 }
 async deleteTranscript(req){
  const who=await claims(req,this.env);if(!who)return error(401,'Studio speaker token invalid or expired');
  let body;try{body=await readCreate(req);}catch{return error(400,'Invalid deletion request');}
  const key=body?.record_key;if(typeof key!=='string'||!roomKeyPattern.test(key))return error(422,'Invalid recording key');
  if(this.deleting||this.creating)return error(409,'Recording is busy. Retry shortly.');
  this.deleting=true;
  try{
   if(this.maintenance)await this.maintenance;
   const room=await this.ctx.storage.get('room');
   // Local identity, when retained, must agree with the verified Studio JWT.
   // Historical records without a room are resolved by the owner-scoped action.
   if(room&&(room.channel_key!==key||!ownerMatches(room,who)))return error(403,'Not a recording owner');
   if(this.ctx.container.running)return error(409,'Finish the recording and archive before deleting.');
   if(room?.deleted)return json({status:'duplicate',deleted:true});
   await this.financialTail;
   // No new provider work can start while deletion owns this room. Delivery,
   // archive projections and settlement flags are cached hints, not receipts.
   // Studio's existing atomic deletion action checks final archival, ownership
   // and outstanding financial obligations against authoritative persisted data.
   const trace=await deletionFingerprint(key);
   console.log('sermo transcript deletion eligibility delegated',JSON.stringify({trace,local_room_present:!!room,local_delivery_sent:room?.delivery==='sent',local_settlement_confirmed:room?.financial_settlement_status==='settled',local_receipt_present:!!room?.financial_settlement_receipt,local_receipt_settled:room?.financial_settlement_receipt?.settlement_status==='settled',local_archive_saved:['saved','empty'].includes(room?.archive?.state)}));
   const serverKey=this.env.SERMON_STUDIO_SERVER_KEY;
   if(!serverKey)return error(503,'Studio transcript deletion is not configured');
   const base=new URL(this.env.SERMON_STUDIO_API_URL);
   if(base.protocol!=='https:'||base.username||base.password)return error(503,'Studio transcript deletion is not configured');
   const url=new URL(`/api/v1/app-runtime/${encodeURIComponent(this.env.SERMON_STUDIO_INSTALLATION_KEY)}/actions/sermo_delete_transcript/execute`,base);
   let res;try{res=await fetch(url,{method:'POST',redirect:'manual',signal:AbortSignal.timeout(15000),headers:{Authorization:req.headers.get('Authorization'),'X-IntegriByte-Server-Key':serverKey,'Content-Type':'application/json'},body:JSON.stringify({schema_version:1,record_key:key})});}catch{console.warn('sermo studio deletion response',JSON.stringify({trace,http_status:null,state:'transport_uncertain'}));return error(502,'Studio deletion was not confirmed. Retry the same recording.');}
   if(res.status!==200){
    const status=res.status,rejection=await readDeletionRejection(res);
    console.warn('sermo studio deletion response',JSON.stringify({trace,http_status:status,studio_request_id:studioRequestId(res),...rejection}));
    if(status===409){const inspection=await inspectRejectedDeletion(base,this.env.SERMON_STUDIO_INSTALLATION_KEY,req.headers.get('Authorization'),key);console.warn('sermo studio deletion verification',JSON.stringify({trace,...inspection}));}
    const reasons={recording_completion_unverified:'Studio has not verified recording completion or archive status.',recording_settlement_reconciliation_required:'Studio requires settlement reconciliation before deletion.',terminal_usage_unverified:'Studio has not verified terminal usage for this recording.'};
    const reason=rejection.blocked??rejection.code;
    return error([401,403,409,503].includes(status)?status:502,Object.hasOwn(reasons,reason)?reasons[reason]:'Studio transcript deletion rejected.');
   }
   let receipt;try{receipt=await res.json();}catch{console.warn('sermo studio deletion response',JSON.stringify({trace,http_status:200,studio_request_id:studioRequestId(res),receipt_status:'invalid'}));return error(502,'Studio deletion was not confirmed.');}
   if(!(receipt?.deleted===true&&['deleted','duplicate'].includes(receipt.status))){console.warn('sermo studio deletion response',JSON.stringify({trace,http_status:200,studio_request_id:studioRequestId(res),receipt_status:'invalid'}));return error(502,'Studio deletion was not confirmed.');}
   console.log('sermo studio deletion response',JSON.stringify({trace,http_status:200,studio_request_id:studioRequestId(res),receipt_status:receipt.status,deleted:true}));
   // Record the authoritative deletion receipt separately. Do not invent a
   // settlement receipt or rewrite the original delivery/evidence state.
   const retained=room??{channel_key:key,owner_id:who.sub,organization_id:who.oid,status:'closed',compacted:true};
   retained.deleted=true;
   retained.transcript_deletion_receipt={status:receipt.status,deleted:true,confirmed_at:new Date().toISOString(),eligibility_source:'studio_action'};
   delete retained.archive;
   await this.ctx.storage.put('room',retained);
   // The successful action proves deletion eligibility. Stop obsolete delivery
   // retries, not the financial journal itself. Keep receipts and usage evidence.
   await this.ctx.storage.deleteAlarm();
   console.log('sermo transcript deletion confirmed',receipt.status);return json({status:receipt.status,deleted:true});
  }finally{this.deleting=false;}
 }
 // The room's private checkpoint is the only source of the immutable final intent.
 // Do not store the owner's JWT or pass the trusted action credential to Python.
 async retainRecordingLifecycle(room,snapshot){
  if(snapshot?.status!=='ended')return null;
  if(!snapshot.frontend_recording_lifecycle){console.warn('sermo recording lifecycle checkpoint missing');return null;}
  try{const entry=await retainLifecycle(this.ctx.storage,lifecycleIdentity(room,this.env),snapshot);if(entry)console.log('sermo recording lifecycle retained',JSON.stringify({state:entry.state}));else console.log('sermo recording lifecycle not provided');return entry;}
  catch{console.warn('sermo recording lifecycle checkpoint rejected');return null;}
 }
 async recordingLifecycle(room,req,{attempt=false,probe=false}={}){
  try{
   const id=lifecycleIdentity(room,this.env);
   if(probe&&this.ctx.container.running){try{await this.retainRecordingLifecycle(room,await this.internal('/internal/room-runtime'));}catch{console.warn('sermo recording lifecycle probe unavailable');}}
   let entry=await readLifecycle(this.ctx.storage,id);
   if(!entry)return null;
   if(attempt&&['pending','auth_required'].includes(entry.state)){
    // The calling route already verified the JWT and exact room owner. Studio
    // independently enforces the current action and field grants.
    const authorization=req.headers.get('Authorization')||'';
    console.log('sermo recording lifecycle request',JSON.stringify({payload_json:entry.request.payload_json,expected_values:entry.request.expected_values,credential_present:!!this.env.SERMON_STUDIO_SERVER_KEY}));
    entry=await deliverLifecycle(this.ctx.storage,{...id,ownerToken:authorization.startsWith('Bearer ')?authorization.slice(7).trim():'',serverKey:this.env.SERMON_STUDIO_SERVER_KEY,studioOrigin:this.env.SERMON_STUDIO_API_URL});
    console.log('sermo recording lifecycle response',JSON.stringify(lifecycleStatus(entry)));
   }
   return lifecycleStatus(entry);
  }catch{console.warn('sermo recording lifecycle delivery unavailable');return {state:'pending',reason:'journal_or_configuration_unavailable'};}
 }
 async withRecordingLifecycle(response,status){
  if(!status||!response.ok)return response;
  try{const body=await response.clone().json();if(!body||typeof body!=='object'||Array.isArray(body))return response;const headers=new Headers(response.headers);headers.delete('Content-Length');headers.delete('Content-Encoding');headers.set('Content-Type','application/json');return new Response(JSON.stringify({...body,recording_lifecycle:status}),{status:response.status,headers});}catch{return response;}
 }
 async fetch(req){if(req.method==='POST'&&new URL(req.url).pathname==='/api/transcripts/delete')return this.deleteTranscript(req);const t=route(req.method,new URL(req.url).pathname);if(!t)return error(404,'Unknown room route');if(t.kind==='create')return this.create(req);const room=await this.ctx.storage.get('room');if(!room||room.channel_key!==t.key)return error(404,'Channel unavailable');
 if(['archive','usage','mutation'].includes(t.kind)){const who=await claims(req,this.env);if(!who)return error(401,'Studio speaker token invalid or expired');if(!ownerMatches(room,who))return error(403,'Not a channel owner');}
 if(!room.deleted&&terminal(room)&&room.delivery==='sent'&&!(room.evidence_page_count>0&&room.evidence_upload_state!=='pages_complete')&&!room.compacted&&!room.cleanup_at&&!this.maintenance&&!this.deleting)await this.ctx.storage.setAlarm(Date.now()+1);
 if(room.deleted&&t.kind!=='usage')return error(410,'Recording deleted');
 if(room.compacted&&['archive','usage'].includes(t.kind))return error(410,'Runtime metadata expired; use Studio history');
 if(t.kind==='usage')return json({status:room.status,usage:room.usage??null,checkpoint_at:room.checkpoint_at??null,delivery:room.delivery??'pending',cost_summary:room.status==='closed'?room.cost_summary??null:null});
  if(room.status==='closed'){if(t.kind==='archive'){const status=await this.recordingLifecycle(room,req,{attempt:req.method==='POST'});return this.withRecordingLifecycle(json(room.archive),status);}return error(410,'Broadcast ended');}
 if(room.status==='interrupted')return error(503,'Broadcast interrupted; automatic recovery is not enabled');if(room.status==='creating')return error(503,'Broadcast is starting');if(!this.ctx.container.running)return error(503,'Broadcast interrupted');try{
   let ending=false;if(t.kind==='mutation'&&new URL(req.url).pathname.endsWith('/status')){try{ending=(await readCreate(req.clone()))?.status==='ended';}catch{}}
   const response=await this.forward(req);
   if(!response.ok)return response;
   if(ending){const status=await this.recordingLifecycle(room,req,{attempt:true,probe:true});return this.withRecordingLifecycle(response,status);}
   if(t.kind==='archive'){const status=await this.recordingLifecycle(room,req,{attempt:req.method==='POST',probe:req.method==='POST'});return this.withRecordingLifecycle(response,status);}
   return response;
  }catch{return error(503,'Broadcast connection interrupted');}}
 async alarm(){if(this.creating||this.deleting){await this.ctx.storage.setAlarm(Date.now()+POLL);return;}if(this.maintenance)return;const w=this.tick();this.maintenance=w;try{await w;}catch(e){console.error('sermo maintenance failure',e?.name);await this.ctx.storage.setAlarm(Date.now()+POLL);}finally{this.maintenance=null;}}
 async tick(){const room=await this.ctx.storage.get('room');if(!room)return;const c=this.ctx.container;
 if(room.deleted&&room.transcript_deletion_receipt?.deleted===true){
  // Preserve all retained financial evidence and audit state after confirmed
  // deletion; do not generate or replay usage against a deleted parent.
  await this.ctx.storage.deleteAlarm();return;
 }
 if(room.financial_mode==='sandbox'&&room.status==='creating'){
  if(Date.now()-room.last_speaker_at<IDLE){await this.ctx.storage.setAlarm(Date.now()+POLL);return;}
  room.status='interrupted';room.ended_at=new Date().toISOString();await this.ctx.storage.put('room',room);
 }
 if(!['closed','interrupted'].includes(room.status)){
  if(!c.running){if(room.status==='creating'&&Date.now()-room.last_speaker_at<IDLE){await this.ctx.storage.setAlarm(Date.now()+POLL);return;}room.status='interrupted';room.ended_at=new Date().toISOString();}
  else{let s;try{s=await this.internal('/internal/room-runtime');if(s.channel_key!==room.channel_key)throw Error('room mismatch');delete room.probe_failed_at;}catch(e){room.probe_failed_at??=Date.now();if(Date.now()-room.probe_failed_at<300000){await this.ctx.storage.put('room',room);await this.ctx.storage.setAlarm(Date.now()+POLL);return;}room.status='interrupted';room.ended_at=new Date().toISOString();await this.ctx.storage.put('room',room);if(c.running)await c.destroy();await this.ctx.storage.setAlarm(Date.now()+POLL);return;}room.usage=s.usage;room.checkpoint_at=new Date().toISOString();room.archive=s.archive;room.cost_summary=s.cost_summary??null;
    if(s.status==='ended')await this.retainRecordingLifecycle(room,s);
   if(s.shadow_evidence_checkpoint!=null){
    let evidence;try{evidence=await checkpointEvidence(this.ctx.storage,s.shadow_evidence_checkpoint,path=>this.internal(path));}catch{evidence={state:'review_required',defer:false,reason:'storage_unavailable'};}
    if(evidence.state==='review_required'||s.shadow_evidence_checkpoint.final)console.log('sermo private shadow checkpoint',JSON.stringify(evidence));
    // Drain a final backlog in bounded pages; retry transient failures at most twice.
    // Never hold an ended container indefinitely or wait for Studio financial operations.
    if(s.shadow_evidence_checkpoint.final===true&&s.status==='ended'&&['saved','empty'].includes(s.archive.state)){
     const retryable=['page_unavailable','storage_unavailable'].includes(evidence.reason);
     room.shadow_drain_started_at??=Date.now();
     room.shadow_retry_count=retryable?(room.shadow_retry_count??0)+1:0;
     if(evidence.defer||(retryable&&room.shadow_retry_count<=2)){
      room.status='finalizing';room.finalizing_at??=Date.now();
      if(Date.now()-room.shadow_drain_started_at<300000){await this.ctx.storage.put('room',room);await this.ctx.storage.setAlarm(Date.now()+POLL);return;}
      console.warn('sermo shadow evidence retention incomplete at finalization deadline');
     }
    }
   }
   if(s.speaker_connections>0||s.active_audio)room.last_speaker_at=Date.now();if(s.status==='ended'){room.status='finalizing';room.finalizing_at??=Date.now();if(['saved','empty'].includes(s.archive.state)){room.status='closed';room.ended_at=new Date().toISOString();}else if(Date.now()-room.finalizing_at>=3600000){room.status='interrupted';room.ended_at=new Date().toISOString();}}else if(['live','paused'].includes(s.status))room.status='live';if(['live','creating'].includes(room.status)&&Date.now()-room.last_speaker_at>IDLE){room.status='interrupted';room.ended_at=new Date().toISOString();}}
  await this.ctx.storage.put('room',room);
  if(room.financial_mode==='sandbox'&&!terminal(room))await this.financialSerial(async()=>{const f=this.financial(room);await f.flush();if(room.status==='live')await f.maintain();});
 }
 if(terminal(room)){
  if(c.running){await c.destroy();console.log('sermo container destroy requested');}
  if(c.running){await this.ctx.storage.setAlarm(Date.now()+POLL);return;}
  if(room.compacted){await this.ctx.storage.deleteAlarm();return;}
  // Keep the accepted event and its idempotency key byte-for-byte unchanged.
  // Persist the replay ACK before entering the existing settlement retry path.
  if(room.channel_key===canonicalReplayChannel&&room.financial_mode==='sandbox'&&room.financial_settlement_status!=='settled'&&room.canonical_hash_replay_v1?.state!=='acknowledged'){
   const replay=await replayCanonicalEvidence(room,this.env);
   room.canonical_hash_replay_v1={...replay,attempts:(room.canonical_hash_replay_v1?.attempts??0)+1};
   if(replay.state!=='acknowledged'){
    room.financial_settlement_status='pending_reconciliation';
    await this.ctx.storage.put('room',room);console.warn('sermo canonical evidence replay pending',JSON.stringify(replay));
    await this.ctx.storage.setAlarm(Date.now()+Math.min(3600000,60000*2**Math.min(6,room.canonical_hash_replay_v1.attempts-1)));return;
   }
   await this.ctx.storage.put('room',room);console.log('sermo canonical evidence replay acknowledged',JSON.stringify(replay));
  }
  if(room.financial_mode==='sandbox'){
   if(room.financial_settlement_status==='settled'){await this.ctx.storage.deleteAlarm();return;}
   const f=this.financial(room),completion=await this.financialSerial(async()=>{
    // Recover a lost completion notification from the exact retained provider
    // observations. The operation key is local-only, never sent in v1 evidence.
    if(room.status==='closed'&&!room.financial_bindings_recovered){
     try{await f.recoverBindings(await readFinalObservations(this.ctx.storage));room.financial_bindings_recovered=true;}catch{console.warn('sermo financial binding recovery incomplete');}
    }
    return f.flush({terminal:true});
   });
   room.financial_zero_dispatch=completion.zeroDispatch;room.financial_uncertain_operations=completion.uncertain;room.financial_pending_completions=completion.pending;
   await this.ctx.storage.put('room',room);
  }
  if(room.delivery!=='sent'){
   if(!this.env.SERMO_USAGE_URL||!this.env.SERMO_USAGE_TOKEN)room.delivery='awaiting_configuration';
   else{try{const url=new URL(this.env.SERMO_USAGE_URL);if(url.protocol!=='https:'||url.origin!==new URL(this.env.SERMON_STUDIO_API_URL).origin)throw Error('invalid usage URL');if(room.terminal_usage_body===undefined){const event=usagePayload(room);const frozen=await prepareEvidence(this.ctx.storage,room,event,this.env,()=>probeEvidenceContract(this.env));if(room.financial_mode==='sandbox'&&room.status==='closed'&&!frozen?.body){room.financial_settlement_status='pending_reconciliation';room.financial_review_reason=frozen?.reason??'final_evidence_unavailable';await this.ctx.storage.put('room',room);console.warn('sermo financial final evidence pending',room.financial_review_reason);await this.ctx.storage.setAlarm(Date.now()+300000);return;}if(frozen?.reason==='contract_not_ready'&&(room.evidence_prepare_retries??0)<3){room.evidence_prepare_retries=(room.evidence_prepare_retries??0)+1;await this.ctx.storage.put('room',room);await this.ctx.storage.setAlarm(Date.now()+60000*room.evidence_prepare_retries);return;}room.terminal_usage_body=frozen?.body??JSON.stringify(event);if(frozen){room.evidence_upload_state=frozen.state;room.evidence_page_count=frozen.count??0;room.evidence_page_cursor=0;console.log('sermo shadow evidence transport',JSON.stringify({state:frozen.state,page_count:frozen.count??0,complete:frozen.complete??false,reason:frozen.reason??null,...(frozen.diagnostics??{})}));}await this.ctx.storage.put('room',room);}const p=JSON.parse(room.terminal_usage_body);const r=await fetch(url,{method:'POST',redirect:'manual',signal:AbortSignal.timeout(10000),headers:{'Content-Type':'application/json',Authorization:`Bearer ${this.env.SERMO_USAGE_TOKEN}`,'Idempotency-Key':p.event_id},body:room.terminal_usage_body});if(r.ok){const ack=await r.json();if(ack.event_id!==p.event_id||ack.accepted!==true)throw Error('invalid acknowledgment');room.delivery='sent';delete room.delivery_http_status;console.log('sermo studio usage acknowledgment',JSON.stringify(usageAckDiagnostics(ack)));}else{console.warn('sermo studio usage HTTP status',r.status);room.delivery_http_status=r.status;if([409,422].includes(r.status)){console.warn('sermo studio usage requires reconciliation',r.status,JSON.stringify(await usageRejectionDetails(r)));}else{await r.body?.cancel();}room.delivery='retry';}}catch{room.delivery='retry';delete room.delivery_http_status;}}
   await this.ctx.storage.put('room',room);
  }
  // An accepted event is not a debit. Only upload frozen pages after its ACK.
  if(room.delivery==='sent'&&room.evidence_page_count>0&&room.evidence_upload_state!=='pages_complete'){
   let result;try{result=await uploadEvidencePages(this.ctx.storage,room,this.env);}catch{result={state:'review_required',reason:'frozen_page_unavailable'};}
   room.evidence_upload_state=result.state;room.evidence_page_retry_count=result.state==='retry'?(room.evidence_page_retry_count??0)+1:0;await this.ctx.storage.put('room',room);
   console.log('sermo shadow evidence pages',JSON.stringify(result));
   if(result.state!=='pages_complete'){await this.ctx.storage.setAlarm(Date.now()+(result.state==='review_required'?3600000:result.state==='retry'?Math.max(result.retry_after_ms??0,Math.min(3600000,60000*2**Math.min(6,room.evidence_page_retry_count-1))):POLL));return;}
  }
  // One read-only capability probe per newly created, successfully delivered room.
  if(room.delivery==='sent'&&room.evidence_contract_probe_pending===true){
   room.evidence_contract_probe_pending=false;await this.ctx.storage.put('room',room);
   const probe=await probeEvidenceContract(this.env);console.log('sermo usage evidence contract',JSON.stringify(contractDiagnostics(probe)));
   const settlement=await probeSettlementContract(this.env);console.log('sermo settlement contract',JSON.stringify({...contractDiagnostics(settlement),room_financial_mode:room.financial_mode??'legacy_shadow',financial_authorization_integrated:true}));
  }
  if(room.financial_mode==='sandbox'&&room.delivery==='sent'){
   try{const receipt=await this.financialSerial(()=>this.financial(room).settle());room.financial_settlement_status=receipt.settlement_status;room.financial_settlement_receipt=receipt;
    if(receipt.settlement_status==='settled'){await this.ctx.storage.put('room',room);await this.ctx.storage.deleteAlarm();console.log('sermo financial settlement committed');return;}
   }catch{room.financial_settlement_status='pending_reconciliation';}
   room.financial_settlement_retries=(room.financial_settlement_retries??0)+1;await this.ctx.storage.put('room',room);console.log('sermo financial settlement pending');await this.ctx.storage.setAlarm(Date.now()+Math.min(3600000,15000*2**Math.min(8,room.financial_settlement_retries-1)));return;
  }
  if(room.delivery!=='sent')await this.ctx.storage.setAlarm(Date.now()+(room.delivery==='awaiting_configuration'?3600000:room.delivery_http_status===409?900000:room.delivery_http_status===422?300000:60000));
  else if(Number.isFinite(room.cleanup_at)&&Date.now()>=room.cleanup_at){
   // Private pilot evidence follows the existing runtime retention window.
   if(!await purgeEvidence(this.ctx.storage)||(room.shadow_upload_project&&!await purgeWireEvidence(this.ctx.storage))){await this.ctx.storage.setAlarm(Date.now()+POLL);return;}
   // Keep only an anti-replay/owner marker. No usage payload, transcript metadata or timers.
   await this.ctx.storage.put('room',{channel_key:room.channel_key,owner_id:room.owner_id,organization_id:room.organization_id,status:room.status,delivery:'sent',compacted:true,deleted:room.deleted===true});
   await this.ctx.storage.deleteAlarm();console.log('sermo room metadata compacted');
  }else await this.ensureRetention(room);
  console.log('sermo terminal room',room.status,room.delivery);return;
 }
 await this.ctx.storage.setAlarm(Date.now()+POLL);
 }
}
