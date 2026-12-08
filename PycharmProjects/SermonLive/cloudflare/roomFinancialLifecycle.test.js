import {test} from 'node:test';
import assert from 'node:assert/strict';
import {registerHooks} from 'node:module';
import {readFileSync} from 'node:fs';
import {RoomFinancialLifecycle,operationBudget,selectFinancialMode} from './roomFinancialLifecycle.js';
import {prepareEvidence} from './usageEvidenceTransport.js';
registerHooks({resolve(specifier,context,next){if(specifier==='cloudflare:workers')return {url:'data:text/javascript,export class WorkerEntrypoint {}; export class DurableObject {constructor(ctx,env){this.ctx=ctx;this.env=env;}}',shortCircuit:true};return next(specifier,context);}});
const {default:worker,SermoRoom}=await import('./containerRouter.js');
const key='financial_room_fixture_123456789',policy='openai_standard_2026_12_03_v2',profileKey='approved-fixture',classification='openai_direct_global_2026_12_06_v1';
const now=Date.now();const iso=t=>new Date(t).toISOString();
const profile={pricing_classification_supported:true,classification_policy_version:classification,pricing_profile_verified:true,pricing_profile_key:profileKey,pricing_profile_expires_at:iso(now+86400000),physical_region_required_with_verified_profile:false,translation_actual_standard_tier_required:true,translation_requested_service_tier:'default',approved_text_models:['gpt-6-luna','gpt-6.1-terra'],approved_audio_model:'gpt-live-transcribe',pricing_profile_required_for_financial_reservations:true,duration_audio_observed_tier_required:false,raw_provider_observations_preserved:true,historical_events_chargeable:false};
const contract={...profile,schema_version:1,financial_reservations_supported:true,enabled:true,payment_mode:'sandbox',currency:'usd',pricing_version:policy,money_decimal_places:12,lease_min_seconds:30,lease_max_seconds:900,max_reservation_usd:'1000.000000000000',operation_authorization_required:true,batch_operations_supported:true,audio_extension_supported:true,max_batch_operations:128,requires_final_provider_evidence:true,live_money_supported:false};
const evidenceContract={...profile,pricing_versions:[policy],paged_evidence:true,chargeable:false,financial_reservations_supported:false};
const env={SERMON_STUDIO_API_URL:'https://studio.example',SERMON_STUDIO_INSTALLATION_KEY:'fixture-installation',SERMO_USAGE_TOKEN:'isu_fixture',SERMO_USAGE_URL:'https://studio.example/api/v1/app-runtime/fixture-installation/usage-events',SERMO_USAGE_PROJECT_REF:'proj_fixture',SERMO_SHADOW_EVIDENCE_UPLOAD_ENABLED:'true',SERMON_TRANSCRIBE_MODEL:'gpt-live-transcribe',SERMON_TRANSLATE_MODEL:'gpt-6-luna',OPENAI_API_KEY:'fake',SERMON_ALLOWED_ORIGINS:'https://sermo.example'};
const room={financial_mode:'sandbox',financial_profile_key:profileKey,financial_profile_expires_at:profile.pricing_profile_expires_at,channel_key:key,owner_id:'owner',organization_id:'org',status:'live',started_at:iso(now),last_speaker_at:now,transcription_model:'gpt-live-transcribe',translation_model:'gpt-6-luna',shadow_upload_project:'proj_fixture'};
const audio={operation_key:'audio-1',kind:'audio',model:'gpt-live-transcribe',max_audio_seconds:120};
const text=(lang='es')=>({operation_key:'text-'+lang,kind:'text',model:'gpt-6-luna',language:lang,max_input_tokens:10000,max_output_tokens:1000});
const money=n=>`${n/1000000000000n}.${String(n%1000000000000n).padStart(12,'0')}`;
class Memory{
 map=new Map();tail=Promise.resolve();alarm=null;
 async get(k){return structuredClone(this.map.get(k));}
 async put(k,v){for(const [a,b] of typeof k==='string'?[[k,v]]:Object.entries(k))this.map.set(a,structuredClone(b));}
 async list({prefix,limit}){return new Map([...this.map].filter(([k])=>k.startsWith(prefix)).slice(0,limit).map(([k,v])=>[k,structuredClone(v)]));}
 async setAlarm(t){this.alarm=t;}async deleteAlarm(){this.alarm=null;}
 async delete(keys){for(const k of Array.isArray(keys)?keys:[keys])this.map.delete(k);}
 transaction(fn){const run=this.tail.then(async()=>{const copy=structuredClone(this.map);const result=await fn({get:async k=>structuredClone(copy.get(k)),put:async(k,v)=>copy.set(k,structuredClone(v))});this.map=copy;return result;});this.tail=run.catch(()=>{});return run;}
}
function fixture(hook=()=>undefined){
 const storage=new Memory(),calls=[],ops=new Map();let hold,clock=now,settles=0;
 const fetcher=async(url,init)=>{
  const path=new URL(url).pathname,body=init.body===undefined?undefined:JSON.parse(init.body);calls.push({path,body,method:init.method});
  const override=await hook(path,body,hold);if(override!==undefined)return override instanceof Response?override:Response.json(override);
  if(path.endsWith('/settlement-contract'))return Response.json(contract);
  if(path.endsWith('/usage-evidence-contract'))return Response.json(evidenceContract);
  if(path.endsWith('/usage-events'))return Response.json({accepted:true,event_id:body.event_id});
  if(path.endsWith('/1')){hold={state:'held',payment_mode:'sandbox',currency:'usd',revision:body.expected_revision+1,reserved_usd:body.reservation_usd,unreserved_balance_usd:'9.000000000000',created_at:hold?.created_at??iso(clock),lease_expires_at:iso(clock+body.lease_seconds*1000),pricing_version:policy,pricing_profile_key:profileKey,classification_policy_version:classification};return Response.json(hold);}
  const permit=op=>{ops.set(op.operation_key,op);return {state:'authorized',dispatch_allowed:true,budget_usd:money(operationBudget(op)),lease_expires_at:hold.lease_expires_at,pricing_profile_key:profileKey};};
  if(path.endsWith('/authorize'))return Response.json(permit(body));
  if(path.endsWith('/authorize-batch'))return Response.json({operations:body.operations.map(op=>({operation_key:op.operation_key,...permit(op)}))});
  if(path.endsWith('/extend-audio')){const op={...ops.get(body.operation_key),max_audio_seconds:body.max_audio_seconds};return Response.json({...permit(op),dispatch_allowed:false,continuation_allowed:true,max_audio_seconds:op.max_audio_seconds});}
  if(path.endsWith('/complete-operation'))return Response.json({state:body.outcome});
  if(path.endsWith('/settle')){settles++;return Response.json({settlement_status:'settled',payment_mode:'sandbox',currency:'usd',pricing_version:policy,pricing_profile_key:profileKey,classification_policy_version:classification,transcription_cost_usd:'0.017000000000',translation_cost_usd:'0.001000000000',total_credits_deducted_usd:'0.018000000000',remaining_balance_usd:'9.982000000000',unreserved_balance_usd:'9.982000000000',released_reservation_usd:'0.032000000000',balance_revision:2,settled_at:iso(clock),reason:null});}
  throw Error('unexpected path '+path);
 };
 return {storage,calls,fetcher,make:()=>new RoomFinancialLifecycle(storage,env,room,{fetcher,now:()=>clock}),advance:ms=>clock+=ms,settles:()=>settles};
}
const mode={compatible:true,studio_enabled:true,ready:true,pricing_profile_verified:true};
test('only explicit compatible Studio disable is shadow; enabled but unverified never silently falls back',()=>{
 assert.equal(selectFinancialMode({...mode,studio_enabled:false},null,'x','y'),'shadow');assert.equal(selectFinancialMode(mode,'proj_fixture',audio.model,text().model),'sandbox');
 for(const c of [{},{...mode,compatible:false},{...mode,ready:false},{...mode,pricing_profile_verified:false},{...mode,studio_enabled:null}])assert.throws(()=>selectFinancialMode(c,'proj_fixture',audio.model,text().model));
 assert.throws(()=>selectFinancialMode(mode,null,audio.model,text().model));assert.throws(()=>selectFinancialMode(mode,'proj_fixture',audio.model,'gpt-5-mini'));
});
test('pinned exact authorization ceilings, no optimistic cache or floating point',()=>{assert.equal(money(operationBudget(audio)),'0.034000000000');assert.equal(money(operationBudget(text())),'0.003000000000');assert.equal(money(operationBudget({...text(),max_input_tokens:300000})),'0.150750000000');});
test('initial hold, atomic batch, extension, completion and durable retry',async()=>{
 const s=fixture(),f=s.make();await f.initialize();assert.equal((await s.storage.get(f.journal.holdKey)).receipt.reserved_usd,'0.050000000000');
 const [a]=await f.authorize([audio]);assert.equal(a.operation.operation_key,audio.operation_key);
 await f.bind(audio.operation_key,'sess_actual',{final:false});assert.equal((await f.flush()).pending,0);
 const t=await f.authorize([text(),text('fr'),text('de')]);assert.equal(t.length,3);assert.equal(s.calls.filter(c=>c.path.endsWith('/authorize-batch')).length,1);
 for(const [i,p] of t.entries())await f.bind(p.operation.operation_key,`req_actual_${i}`,{final:true});
 s.advance(80000);const extension=await s.make().extendAudio(audio.operation_key,120);assert.equal(extension.operation.max_audio_seconds,240);assert.equal(extension.pricing_profile_key,profileKey);assert.equal(s.calls.filter(c=>c.path.endsWith('/authorize')&&c.body.kind==='audio').length,1);
 await f.bind(audio.operation_key,'sess_actual',{final:true});assert.deepEqual(await s.make().flush({terminal:true}),{pending:0,uncertain:0,zeroDispatch:false});assert.equal(s.calls.filter(c=>c.path.endsWith('/complete-operation')).length,4);
 assert.equal((await s.make().settle()).settlement_status,'settled');
});
test('insufficient renewal keeps original hold and blocks new dispatch',async()=>{
 const s=fixture((p,b,h)=>p.endsWith('/1')&&h?new Response(null,{status:402}):undefined),f=s.make();await f.initialize();await f.authorize([audio]);await assert.rejects(f.extendAudio(audio.operation_key,120));assert.equal((await s.storage.get(f.journal.holdKey)).pending,undefined);assert.equal((await s.storage.get(f.journal.holdKey)).receipt.revision,1);await assert.rejects(f.authorize([text()]),/recording_operation_limit/);assert.equal(s.calls.filter(c=>c.path.endsWith('/extend-audio')).length,0);
});
test('bad permit budget or uncertain auth never returns a dispatch grant',async()=>{
 for(const hook of [p=>p.endsWith('/authorize')?{state:'authorized',dispatch_allowed:true,pricing_profile_key:profileKey,budget_usd:'0.000000000001',lease_expires_at:iso(now+900000)}:undefined,p=>{if(p.endsWith('/authorize'))throw Error('lost ack');}]){
  const s=fixture(hook),f=s.make();await f.initialize();await assert.rejects(f.authorize([audio]));await assert.rejects(s.make().authorize([text()]));assert.equal((await s.storage.get(f.journal.key(audio.operation_key))).state==='claimed',false);
 }
});
test('lost completion notification recovers exact provider ID, never uses operation key as provider ID',async()=>{
 const s=fixture(),f=s.make();await f.initialize();await f.authorize([text()]);await f.recoverBindings([{kind:'translation_request',provider_request_id:'req_actual',dispatch_context:{financial_operation_key:text().operation_key,pricing_profile_key:profileKey}}]);await f.flush({terminal:true});assert.equal(s.calls.find(c=>c.path.endsWith('/complete-operation')).body.provider_request_id,'req_actual');await assert.rejects(f.recoverBindings([{kind:'translation_request',provider_request_id:'different',dispatch_context:{financial_operation_key:text().operation_key,pricing_profile_key:profileKey}}]));
});
test('claimed dispatch without provider ID is never completed as not dispatched',async()=>{const s=fixture(),f=s.make();await f.initialize();await f.authorize([audio]);const r=await f.flush({terminal:true});assert.equal(r.uncertain,1);assert.equal(r.zeroDispatch,false);assert.equal(s.calls.filter(c=>c.path.endsWith('/complete-operation')).length,0);});
test('zero-dispatch evidence needs durable proof and actual zero meters',async()=>{
 const s=fixture(),f=s.make();await f.initialize();assert.equal((await f.flush({terminal:true})).zeroDispatch,true);
 const event=JSON.parse(readFileSync(new URL('./fixtures/usageEvidence/zeroDispatchEvent.json',import.meta.url)));delete event.settlement_evidence;event.started_at=iso(now);event.ended_at=iso(now+1000);event.usage.transcription_provider_seconds=null;
 await s.storage.put('shadow-evidence:manifest',{state:'retained_final',final:true,stored:0,target:0,policy,epoch:'a'.repeat(32)});
 const r=await prepareEvidence(s.storage,{...room,financial_zero_dispatch:true},event,env,()=>({ready:true,financial_reservations_supported:false}));assert.equal(r.complete,true);assert.deepEqual(JSON.parse(r.body).settlement_evidence.requests,[]);assert.equal(JSON.parse(r.body).usage.transcription_provider_seconds,0);
 const missing=await prepareEvidence(s.storage,{...room,financial_zero_dispatch:false},event,env,()=>true);assert.equal(missing.state,'aggregate_only');const invalid=await prepareEvidence(s.storage,{...room,financial_zero_dispatch:true},{...event,usage:{...event.usage,audio_seconds_forwarded:1}},env,()=>true);assert.equal(invalid.reason,'zero_dispatch_meter_mismatch');
});
test('public Worker never routes permit endpoint',async()=>{const r=await worker.fetch(new Request('https://sermo.example/permit',{method:'POST',body:'{}'}),{SERMO_ROOMS:{getByName(){throw Error('public allocation');}}});assert.equal(r.status,404);});

test('actual room router gates parent creation, provider operations and terminal retry through same generation',async()=>{
 let attempt=0;
 const s=fixture((p,b)=>p.endsWith('/settle')&&++attempt===1?{settlement_status:'pending_reconciliation',payment_mode:'sandbox',currency:'usd',reason:'settlement_not_committed'}:undefined);
 const lifecycle=[],epoch='b'.repeat(32),fixtureEvent=JSON.parse(readFileSync(new URL('./fixtures/usageEvidence/inlineEvent.json',import.meta.url)));
 const [a,...ts]=fixtureEvent.settlement_evidence.requests;
 const bind=(op)=>({financial_operation_key:op.operation_key,pricing_profile_key:profileKey});
 const entries=[...['15','20.5','24.5'].map((seconds,i)=>({kind:'transcription_turn',provider_session_id:a.request_id,provider_item_id:`turn_${i}`,provider_outcome:'succeeded',duration_basis:'provider_item_duration',provider_audio_seconds:seconds,actual_model:a.model,service_tier:'unknown',region:'unknown',dispatch_context:bind(audio)})),...ts.map((r,i)=>({kind:'translation_request',provider_request_id:r.request_id,provider_outcome:'succeeded',actual_model:text().model,service_tier:'default',region:'unknown',uncached_input_tokens:r.uncached_input_tokens,cache_read_tokens:r.cache_read_tokens,cache_write_30m_tokens:r.cache_write_30m_tokens,cache_write_12h_tokens:r.cache_write_12h_tokens,input_tokens:r.uncached_input_tokens+r.cache_read_tokens+r.cache_write_30m_tokens+r.cache_write_12h_tokens,output_tokens:r.output_tokens,dispatch_context:bind(text(i?'fr':'es'))}))];
 const snapshot={channel_key:key,status:'ended',archive:{state:'saved'},usage:fixtureEvent.usage,speaker_connections:0,shadow_evidence_checkpoint:{schema_version:1,pricing_policy_version:policy,epoch,count:entries.length,final:true,chargeable:false}};
 const container={running:false,async interceptOutboundHttp(host,entry){assert.equal(host,'sermo-financial.internal');assert.equal(entry.props.containerId,'room-id');lifecycle.push('intercept');},start(options){assert.equal(options.env.SERMO_FINANCIAL_ROOM,'true');assert.equal(options.env.SERMO_USAGE_TOKEN,undefined);lifecycle.push('start');this.running=true;},async destroy(){this.running=false;lifecycle.push('destroy');},async setInactivityTimeout(){},getTcpPort(){return {fetch:async r=>{const u=new URL(r instanceof Request?r.url:r);if(u.pathname==='/health')return Response.json({status:'ok',mode:'cloudflare-room',openai_enabled:true,studio_sync:true,financial_dispatch_ready:true});if(u.pathname==='/api/channels'){lifecycle.push('parent');return Response.json({channel:{channel_key:key}},{status:201});}if(u.pathname==='/internal/room-runtime')return Response.json(snapshot);if(u.pathname==='/internal/room-shadow-evidence')return Response.json({epoch,offset:0,end:entries.length,entries});throw Error('unexpected container request');}};}};
 const ctx={id:{toString:()=> 'room-id'},exports:{FinancialRoomGateway:args=>args},storage:s.storage,container,blockConcurrencyWhile:f=>f()};
 const original=globalThis.fetch;globalThis.fetch=async (url,options)=>{if(new URL(url).pathname.endsWith('/1'))assert.ok(lifecycle.includes('parent'));return s.fetcher(url,options);};
 try{
  const obj=new SermoRoom(ctx,env);const request=new Request('https://sermo.example/api/channels',{method:'POST',body:'{}'});
  assert.equal((await obj.createOnce(request,{sub:'owner',oid:'org'},key)).status,201);assert.deepEqual(lifecycle,['intercept','start','parent']);
  assert.equal((await s.storage.get('room')).status,'live');assert.equal((await s.storage.get('room')).started_at,(await s.storage.get('phase1b:1:hold')).receipt.created_at);
  await obj.financialRpc({action:'authorize',operations:[audio]});await obj.financialRpc({action:'bind',operation_key:audio.operation_key,provider_id:a.request_id,final:false});
  await obj.financialRpc({action:'authorize',operations:[text(),text('fr')]});
  // Deliberately omit text bind RPC: recover from final private observations.
  await obj.alarm();const closed=await s.storage.get('room');assert.equal(closed.delivery,'sent');assert.equal(closed.financial_settlement_status,'pending_reconciliation');assert.equal(closed.financial_uncertain_operations,0);assert.equal(JSON.parse(closed.terminal_usage_body).settlement_evidence.complete,true);assert.ok(lifecycle.includes('destroy'));assert.ok(s.storage.alarm>Date.now());
  assert.equal(s.calls.filter(c=>c.path.endsWith('/complete-operation')).length,3);assert.equal(s.calls.filter(c=>c.path.endsWith('/usage-events')).length,1);
  await assert.rejects(obj.financialRpc({action:'authorize',operations:[text('de')]}));
  await new SermoRoom(ctx,env).alarm();const settled=await s.storage.get('room');assert.equal(settled.financial_settlement_status,'settled');assert.equal(settled.terminal_usage_body,closed.terminal_usage_body);assert.equal(s.calls.filter(c=>c.path.endsWith('/usage-events')).length,1);assert.equal(s.calls.filter(c=>c.path.endsWith('/settle')).length,2);assert.equal(s.storage.alarm,null);
 }finally{globalThis.fetch=original;}
});

test('room creation reports sanitized reservation transport failure and retries same durable key without opening provider dispatch',async()=>{
 let fail=true;const s=fixture(p=>{if(p.endsWith('/1')&&fail){fail=false;throw new TypeError('Illegal invocation: function called with incorrect this reference confidential-value');}});
 const container={running:false,async interceptOutboundHttp(){},start(){this.running=true;},async setInactivityTimeout(){},getTcpPort(){return {fetch:async r=>{const u=new URL(r instanceof Request?r.url:r);if(u.pathname==='/health')return Response.json({status:'ok',mode:'cloudflare-room',openai_enabled:true,studio_sync:true,financial_dispatch_ready:true});if(u.pathname==='/api/channels')return Response.json({channel:{channel_key:key}},{status:201});throw Error('unexpected route');}};}};
 const ctx={id:{toString:()=> 'room-id'},exports:{FinancialRoomGateway:args=>args},storage:s.storage,container,blockConcurrencyWhile:f=>f()};
 const original=globalThis.fetch;globalThis.fetch=async function(url,options){assert.ok(this===globalThis||this===undefined);return s.fetcher(url,options);};
 try{const obj=new SermoRoom(ctx,env),request=()=>new Request('https://sermo.example/api/channels',{method:'POST',body:'{}'});const failed=await obj.createOnce(request(),{sub:'owner',oid:'org'},key);assert.equal(failed.status,503);const detail=(await failed.json()).detail;assert.match(detail,/reservation_request: studio_fetch_invocation_error/);assert.ok(!detail.includes('confidential-value'));assert.equal((await s.storage.get('room')).status,'creating');await assert.rejects(obj.financialRpc({action:'authorize',operations:[audio]}),/financial_room_unavailable/);const pending=(await s.storage.get('phase1b:1:hold')).pending;assert.ok(pending);const success=await obj.createOnce(request(),{sub:'owner',oid:'org'},key);assert.equal(success.status,201);assert.equal((await s.storage.get('room')).status,'live');const calls=s.calls.filter(c=>c.method==='POST'&&c.path.endsWith('/1'));assert.equal(calls.length,2);assert.deepEqual(calls[0].body,pending);assert.deepEqual(calls[1].body,pending);assert.equal(calls[0].body.reservation_usd,'0.050000000000');}finally{globalThis.fetch=original;}
});
