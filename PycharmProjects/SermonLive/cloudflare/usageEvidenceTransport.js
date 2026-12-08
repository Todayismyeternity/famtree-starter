// Phase 1A shadow transport only. No reservation, permit or debit is issued here.
import {APPROVED_TEXT_MODELS,APPROVED_AUDIO_MODEL,CLASSIFICATION_POLICY} from './usageEvidenceContract.js';
const POLICY='openai_standard_2026_12_03_v2', LIMIT=32768, MAX_PAGES=64, MAX_RECORDS=8192, MAX_OBSERVATIONS=16384;
const MANIFEST='shadow-evidence:manifest', LOCAL='shadow-evidence:page:', WIRE='studio-evidence:page:';
const keyPattern=/^[A-Za-z0-9_.:-]{1,180}$/;
const validKey=v=>typeof v==='string'&&keyPattern.test(v);
const num=v=>Number.isSafeInteger(v)&&v>=0&&v<=1e12;
const bytes=v=>new TextEncoder().encode(v);
const size=v=>bytes(v).byteLength;
const fail=reason=>{throw new Error(reason);};
const check=(condition,reason)=>{if(!condition)fail(reason);};
const metadata=v=>validKey(v)?v:'unknown';
const count=v=>num(v)?v:null;
const durationPattern=/^(?:0|[1-9][0-9]{0,11})(?:\.[0-9]{1,6})?$/;
function micros(v){if(typeof v!=='string'||!durationPattern.test(v))return null;const [whole,fraction='']=v.split('.');return BigInt(whole)*1000000n+BigInt(fraction.padEnd(6,'0'));}
function decimal(v){const whole=v/1000000n,fraction=(v%1000000n).toString().padStart(6,'0').replace(/0+$/,'');return `${whole}${fraction?'.'+fraction:''}`;}
const textFields=['uncached_input_tokens','cache_read_tokens','cache_write_30m_tokens','cache_write_12h_tokens','output_tokens'];
const outcome=e=>['succeeded','failed','unknown'].includes(e.provider_outcome)?e.provider_outcome:'unknown';
const supportedText=new Set(['gpt-5-mini','gpt-5-mini-2025-08-07','gpt-6-luna','gpt-6.1-terra']);
const standardTier=r=>['default','standard'].includes(r.service_tier);
const regionAllowed=(r,derived)=>r.region==='global'||(derived&&r.region==='unknown');
const tierAllowed=(r,derived)=>standardTier(r)||(derived&&r.kind==='audio'&&r.service_tier==='unknown');
const modelAllowed=(r,derived)=>r.kind==='audio'?r.model===APPROVED_AUDIO_MODEL:(derived?APPROVED_TEXT_MODELS.includes(r.model):supportedText.has(r.model));
const eligibleMetadata=(r,derived)=>regionAllowed(r,derived)&&tierAllowed(r,derived)&&modelAllowed(r,derived);
// Local completeness permits Studio to evaluate evidence; it does not assert
// billing classification. Studio alone pins approval to the full event window.
const derivedPricing=probe=>probe?.ready===true&&probe.financial_reservations_supported===false&&probe.classification_compatible===true&&probe.classification_policy_version===CLASSIFICATION_POLICY&&probe.pricing_profile_verified===true;

const rowBase=(e,id,kind,context)=>({kind,request_id:id,model:metadata(e.actual_model),service_tier:metadata(e.service_tier),context,region:metadata(e.region),outcome:outcome(e),usage_complete:false});
// Turn identity is local-only. A real session identifier is required for audio;
// do not silently substitute an item, event, channel or operation identifier.
export function projectEvidence(entries,usage,projectRef,{derived=false,allowEmpty=false}={}){
 check(validKey(projectRef),'invalid_project_reference');
 check(usage?.meter_schema_version===2&&usage.simulated===false,'meter_not_v2');
 check(Array.isArray(entries)&&(entries.length>0||allowEmpty)&&entries.length<=MAX_OBSERVATIONS,'observation_count_unsupported');
 const sessions=new Map(),records=[],identities=new Set();let textCount=0,turnCount=0;
 function append(row){check(validKey(row.request_id)&&!identities.has(row.request_id),'missing_or_duplicate_provider_identity');identities.add(row.request_id);records.push(row);}
 for(const e of entries){
  if(e.kind==='transcription_turn'){
   turnCount++;check(validKey(e.provider_session_id)&&validKey(e.provider_item_id),'audio_session_or_turn_identity_missing');
   let s=sessions.get(e.provider_session_id);if(!s){s={first:e,items:new Set(),turns:[]};sessions.set(e.provider_session_id,s);}
   check(!s.items.has(e.provider_item_id),'duplicate_audio_turn');s.items.add(e.provider_item_id);s.turns.push(e);
  }else if(e.kind==='translation_request'){
   textCount++;const id=e.provider_request_id||e.provider_response_id;check(validKey(id),'translation_identity_missing');
   const tokens=Object.fromEntries(textFields.map(k=>[k,count(e[k])]));
   // Legacy no-write pricing is a pinned policy, not a measured zero. Do not
   // project unreported values as zeros in this new contract.
   const input=textFields.slice(0,4).every(k=>tokens[k]!==null)?textFields.slice(0,4).reduce((a,k)=>a+tokens[k],0):null;
   const context=input===null||!supportedText.has(e.actual_model)?'unknown':(['gpt-6-luna','gpt-6.1-terra'].includes(e.actual_model)&&input>272000?'long':'short');
   const row={...rowBase(e,id,'text',context),...tokens};
   row.usage_complete=row.outcome==='succeeded'&&input!==null&&input===e.input_tokens&&tokens.output_tokens!==null;
   append(row);
  }else fail('unrecognized_observation');
 }
 check(textCount===usage.translation_requests&&turnCount===usage.transcription_turns&&sessions.size===usage.transcription_sessions,'observation_count_mismatch');
 for(const [id,s] of sessions){
  const row=rowBase(s.first,id,'audio','not_applicable');
  // Only actual item-scoped duration reports are aggregated. Unverified basis,
  // unknown or cumulative duration remains null; never infer from audio bytes.
  const disjoint=s.turns.every(e=>e.duration_basis==='provider_item_duration'&&micros(e.provider_audio_seconds)!==null);
  const consistent=s.turns.every(e=>metadata(e.actual_model)===row.model&&metadata(e.service_tier)===row.service_tier&&metadata(e.region)===row.region);
  row.outcome=s.turns.some(e=>outcome(e)==='failed')?'failed':s.turns.every(e=>outcome(e)==='succeeded')?'succeeded':'unknown';
  const total=disjoint?decimal(s.turns.reduce((sum,e)=>sum+micros(e.provider_audio_seconds),0n)):null;
  row.audio_seconds=total!==null&&durationPattern.test(total)?total:null;
  if(!consistent){row.model='unknown';row.service_tier='unknown';row.region='unknown';}
  row.usage_complete=consistent&&row.outcome==='succeeded'&&row.audio_seconds!==null;
  append(row);
 }
 check(records.length<=MAX_RECORDS,'too_many_evidence_records');
 const complete=evidenceDiagnostics(records,usage,{derived}).complete;
 return {schema_version:1,provider:'openai',project_ref:projectRef,pricing_version:POLICY,complete,requests:records};
}
// Aggregate-only diagnostics: never emit provider identifiers, raw payloads,
// transcript text, credentials, or arbitrary provider strings.
export function evidenceDiagnostics(records,usage,{derived=false}={}){
 const textRecords=records.filter(r=>r.kind==='text'),audioRecords=records.filter(r=>r.kind==='audio');
 const sumTokens=keys=>textRecords.reduce((sum,r)=>sum+keys.reduce((n,k)=>n+BigInt(r[k]??0),0n),0n);
 const totalAudio=audioRecords.reduce((sum,r)=>sum+(micros(r.audio_seconds)??0n),0n);
 const matchesAudio=micros(String(usage.transcription_provider_seconds))===totalAudio;
 const matchesTokens=[['translation_input_tokens',textFields.slice(0,4)],['translation_cached_input_tokens',['cache_read_tokens']],['translation_output_tokens',['output_tokens']]].every(([field,keys])=>num(usage[field])&&BigInt(usage[field])===sumTokens(keys));
 const reasons={},derivedCandidates={};
 const add=(key,n=1)=>{if(n>0)reasons[key]=(reasons[key]??0)+n;};
 if(usage.usage_complete!==true)add('meter_usage_incomplete');
 for(const field of ['translation_usage_missing','transcription_usage_missing','unknown_outcome_count','translation_errors'])if(usage[field]!==0)add(`meter_${field}`,num(usage[field])?usage[field]:1);
 if(!matchesAudio)add('audio_total_mismatch');
 if(!matchesTokens)add('translation_token_total_mismatch');
 for(const r of records){
  const prefix=r.kind==='audio'?'audio':'text';
  if(!r.usage_complete)add(`${prefix}_usage_incomplete`);
  if(!regionAllowed(r,derived))add(`${prefix}_region_unknown_or_unsupported`);
  else if(r.region==='unknown')derivedCandidates[`${prefix}_region_unknown`]=(derivedCandidates[`${prefix}_region_unknown`]??0)+1;
  if(!tierAllowed(r,derived))add(`${prefix}_service_tier_unknown_or_unsupported`);
  else if(r.service_tier==='unknown')derivedCandidates.audio_tier_unknown=(derivedCandidates.audio_tier_unknown??0)+1;
  if(!modelAllowed(r,derived))add(`${prefix}_model_unknown_or_unsupported`);
  if(r.outcome!=='succeeded')add(`${prefix}_outcome_unconfirmed`);
  if(r.kind==='audio'&&r.audio_seconds===null)add('audio_duration_missing_or_unverified');
  if(r.kind==='text')for(const field of textFields)if(r[field]===null)add(`text_${field}_missing`);
 }
 const complete=usage.usage_complete===true&&usage.translation_usage_missing===0&&usage.transcription_usage_missing===0&&usage.unknown_outcome_count===0&&usage.translation_errors===0&&matchesAudio&&matchesTokens&&records.every(r=>r.usage_complete&&eligibleMetadata(r,derived));
 return {record_count:records.length,audio_session_records:audioRecords.length,translation_request_records:textRecords.length,complete,review_reasons:reasons,derived_pricing_candidate:derived,derived_metadata_counts:derivedCandidates};
}
export function usageAckDiagnostics(ack){
 return {accepted:ack?.accepted===true,shadow_state:['shadow_calculated','review_required','pages_pending'].includes(ack?.shadow_state)?ack.shadow_state:null,evidence_complete:typeof ack?.evidence_complete==='boolean'?ack.evidence_complete:null,chargeable:typeof ack?.chargeable==='boolean'?ack.chargeable:null};
}
export async function readFinalObservations(storage){
 const m=await storage.get(MANIFEST);
 check(m?.state==='retained_final'&&m.final===true&&m.stored===m.target&&m.policy===POLICY&&Number.isSafeInteger(m.target)&&m.target>=0&&m.target<=MAX_OBSERVATIONS,'final_checkpoint_unavailable');
 const result=[];for(let offset=0;offset<m.target;){const p=await storage.get(LOCAL+String(offset).padStart(16,'0'));check(p?.epoch===m.epoch&&p.offset===offset&&Array.isArray(p.entries)&&p.entries.length>0&&p.entries.length<=64&&p.end===offset+p.entries.length&&p.end<=m.target,'checkpoint_gap');result.push(...p.entries);offset=p.end;}
 return result;
}
const hash=async s=>Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',bytes(s))),b=>b.toString(16).padStart(2,'0')).join('');
export async function freezeEvidence(event,evidence,{inlineLimit=128}={}){
 check(event?.outcome==='closed'&&event.completeness==='final'&&validKey(event.event_id),'invalid_final_event');
 check(!('settlement_evidence' in event)&&!('settlement_evidence_manifest' in event),'event_already_has_evidence');
 const inline=JSON.stringify({...event,settlement_evidence:evidence});
 if(evidence.requests.length<=Math.min(128,inlineLimit)&&size(inline)<=LIMIT)return {body:inline,pages:[]};
 check(evidence.requests.length>0&&evidence.requests.length<=MAX_RECORDS,'invalid_page_count');
 const pages=[];let current=[];
 const encode=rows=>JSON.stringify({schema_version:1,event_id:event.event_id,page_index:pages.length,requests:rows});
 for(const row of evidence.requests){const candidate=[...current,row];if(candidate.length>128||size(encode(candidate))>LIMIT){check(current.length>0,'oversize_record');pages.push(encode(current));current=[row];}else current=candidate;check(size(encode(current))<=LIMIT,'oversize_record');}
 if(current.length)pages.push(encode(current));check(pages.length<=MAX_PAGES,'too_many_pages');
 const {requests,...meta}=evidence;const manifest={...meta,page_sha256:await Promise.all(pages.map(hash)),request_count:requests.length};
 const body=JSON.stringify({...event,settlement_evidence_manifest:manifest});check(size(body)<=LIMIT,'oversize_event');return {body,pages};
}
export function evidenceProjectForNewRoom(env){return env.SERMO_SHADOW_EVIDENCE_UPLOAD_ENABLED==='true'&&validKey(env.SERMO_USAGE_PROJECT_REF)?env.SERMO_USAGE_PROJECT_REF:null;}
function usageUrl(env){const base=new URL(env.SERMON_STUDIO_API_URL),url=new URL(env.SERMO_USAGE_URL);const installation=env.SERMON_STUDIO_INSTALLATION_KEY;check(base.protocol==='https:'&&url.origin===base.origin&&!base.username&&!base.password&&!url.username&&!url.password&&!url.search&&!url.hash&&typeof installation==='string'&&/^[-_A-Za-z0-9]+$/.test(installation)&&url.pathname===`/api/v1/app-runtime/${installation}/usage-events`,'invalid_evidence_url');return url;}
// Freeze only NEW opted-in rooms before their very first usage POST. Existing
// accepted/frozen aggregate events are never upgraded, even after redeployment.
export async function prepareEvidence(storage,room,event,env,probe){
 if(!room.shadow_upload_project||room.terminal_usage_body!==undefined||room.delivery==='sent'||event.outcome!=='closed')return null;
 let frozen;
 try{usageUrl(env);const capability=await probe();check(capability===true||(capability?.ready===true&&capability.financial_reservations_supported===false),'contract_not_ready');const financial=room.financial_mode==='sandbox';
 const derived=financial?typeof room.financial_profile_key==='string'&&Date.parse(event.ended_at)<Date.parse(room.financial_profile_expires_at):derivedPricing(capability);
 const entries=await readFinalObservations(storage);const allowEmpty=financial&&room.financial_zero_dispatch===true&&entries.length===0;
 let usage=event.usage;
 if(allowEmpty){
  // Only a proven no-dispatch journal plus explicit zero meter counters can
  // produce empty complete evidence. Never convert missing actual usage to 0.
  const zeroFields=['transcription_sessions','transcription_turns','transcription_input_tokens','transcription_output_tokens','translation_requests','translation_responses','translation_input_tokens','translation_cached_input_tokens','translation_output_tokens','translation_errors','translation_usage_missing','transcription_usage_missing','unknown_outcome_count','audio_seconds_forwarded'];
  check(usage?.usage_complete===true&&zeroFields.every(k=>usage[k]===0)&&Object.keys(usage.translation_language_requests??{}).length===0&&(usage.transcription_provider_seconds===null||usage.transcription_provider_seconds===0),'zero_dispatch_meter_mismatch');
  usage={...usage,transcription_provider_seconds:0,transcription_segments:0,audio_seconds_committed:0,transcription_usage_responses:0,translation_successes:0,translation_usage_responses:0};
 }
 const evidence=projectEvidence(entries,usage,room.shadow_upload_project,{derived,allowEmpty});
  // Preserve all original counters. Only fill previously null response fields
  // from explicit provider observations when every associated measurement is known.
  const u={...usage};const audio=entries.filter(e=>e.kind==='transcription_turn'),text=entries.filter(e=>e.kind==='translation_request');
  if(u.transcription_usage_responses===null&&audio.every(e=>e.duration_basis==='provider_item_duration'&&micros(e.provider_audio_seconds)!==null))u.transcription_usage_responses=audio.length;
  if(text.every(e=>outcome(e)==='succeeded'&&textFields.every(k=>num(e[k])))){
   if(u.translation_successes===null)u.translation_successes=text.length;
   if(u.translation_usage_responses===null)u.translation_usage_responses=text.length;
  }
  frozen={...await freezeEvidence({...event,usage:u,checkpoint_at:event.ended_at},evidence),complete:evidence.complete,diagnostics:{observation_count:entries.length,...evidenceDiagnostics(evidence.requests,usage,{derived})}};
 }catch(e){const expectedFailures=['contract_not_ready','final_checkpoint_unavailable','checkpoint_gap','audio_session_or_turn_identity_missing','duplicate_audio_turn','translation_identity_missing','observation_count_mismatch','meter_not_v2','observation_count_unsupported','missing_or_duplicate_provider_identity','too_many_evidence_records','too_many_pages','oversize_event','invalid_evidence_url','invalid_project_reference','unrecognized_observation','oversize_record','invalid_page_count','invalid_final_event','event_already_has_evidence','zero_dispatch_meter_mismatch'];if(!expectedFailures.includes(e?.message))throw e;return {state:'aggregate_only',reason:e.message};}
 // A failed storage write must not freeze an aggregate or manifest. The alarm
 // retries staging before sending any bytes to Studio.
 for(let i=0;i<frozen.pages.length;i++)await storage.put(WIRE+String(i).padStart(2,'0'),frozen.pages[i]);
 return {body:frozen.body,count:frozen.pages.length,state:frozen.pages.length?'pages_waiting':'inline',complete:frozen.complete,diagnostics:frozen.diagnostics};
}
async function readAck(response){const reader=response.body?.getReader();check(reader,'missing_ack');let text='',length=0;const decoder=new TextDecoder('utf-8',{fatal:true});for(;;){const {done,value}=await reader.read();if(done)break;length+=value.byteLength;if(length>LIMIT){await reader.cancel();fail('oversize_ack');}text+=decoder.decode(value,{stream:true});}return JSON.parse(text+decoder.decode());}
function retryAfter(response){const h=response.headers.get('Retry-After');if(!h)return null;const t=/^\d+$/.test(h)?Number(h)*1000:Date.parse(h)-Date.now();return Number.isFinite(t)?Math.max(1000,t):null;}
// Upload exact frozen bytes, only after the accepted event ACK is persisted.
export async function uploadEvidencePages(storage,room,env,fetcher=fetch){
 const manifest=JSON.parse(room.terminal_usage_body).settlement_evidence_manifest;
 check(room.delivery==='sent'&&manifest&&room.evidence_page_count===manifest.page_sha256.length,'invalid_frozen_manifest');
 const base=usageUrl(env),eventId=JSON.parse(room.terminal_usage_body).event_id;
 for(let i=room.evidence_page_cursor??0;i<room.evidence_page_count;){
  // Cursor changes only after ACK.
  const page=await storage.get(WIRE+String(i).padStart(2,'0'));
  check(typeof page==='string'&&size(page)<=LIMIT&&await hash(page)===manifest.page_sha256[i],'frozen_page_missing_or_changed');
  let response;try{response=await fetcher(`${base.toString()}/${encodeURIComponent(eventId)}/evidence-pages`,{method:'POST',redirect:'manual',signal:AbortSignal.timeout(10000),headers:{'Content-Type':'application/json',Authorization:`Bearer ${env.SERMO_USAGE_TOKEN}`},body:page});}catch{return {state:'retry',reason:'network'};}
  if(response.status!==200){await response.body?.cancel();return {state:[400,401,403,404,409,413,415,422].includes(response.status)?'review_required':'retry',http_status:response.status,retry_after_ms:retryAfter(response)};}
  let ack;try{ack=await readAck(response);}catch{return {state:'retry',reason:'invalid_ack'};}
  if(!ack||ack.accepted!==true||ack.event_id!==eventId||ack.page_index!==i||ack.page_count!==room.evidence_page_count||ack.chargeable!==false||!['pages_pending','shadow_calculated','review_required'].includes(ack.shadow_state)||typeof ack.evidence_complete!=='boolean'||!Number.isInteger(ack.pages_received)||ack.pages_received<i+1||ack.pages_received>room.evidence_page_count||(ack.evidence_complete!==(ack.pages_received===room.evidence_page_count))||(ack.evidence_complete?(ack.shadow_state==='pages_pending'):(ack.shadow_state!=='pages_pending'))||(i===room.evidence_page_count-1&&!ack.evidence_complete))return {state:'retry',reason:'invalid_ack'};
  room.evidence_page_cursor=++i;room.evidence_upload_state=i===room.evidence_page_count?'pages_complete':'pages_waiting';await storage.put('room',room);
  if(i>=room.evidence_page_count)return {state:'pages_complete'};
  // One page per alarm keeps CPU/IO bounded and avoids racing other work.
  return {state:'pages_waiting'};
 }
 return {state:room.evidence_page_cursor===room.evidence_page_count?'pages_complete':'pages_waiting'};
}
export async function purgeWireEvidence(storage){const pages=await storage.list({prefix:WIRE,limit:32});if(pages.size)await storage.delete([...pages.keys()]);return pages.size<32;}
