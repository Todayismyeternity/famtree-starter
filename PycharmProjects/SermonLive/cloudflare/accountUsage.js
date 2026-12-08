// Read permanent owner-scoped usage, never the service ingestion credential.
import {json,error,roomKeyPattern} from './roomRouting.js';
const PAGE=25,MAX_PAGES=40,DEADLINE_MS=11000,MAX_PAGE_BYTES=512*1024;
const fields={transcription_seconds:['audio_seconds_forwarded'],translation_requests:['translation_requests'],translation_responses:['translation_responses','translation_successes'],translation_input_tokens:['translation_input_tokens'],translation_output_tokens:['translation_output_tokens'],translation_usage_missing:['translation_usage_missing'],translation_failed_requests:['translation_errors']};
const required=new Set(['transcription_seconds','translation_requests','translation_responses','translation_input_tokens','translation_output_tokens']);
const isObject=x=>x!==null&&typeof x==='object'&&!Array.isArray(x);
class UsageError extends Error{constructor(code,status=503){super(code);this.status=status;}}
const reject=(code,status)=>{throw new UsageError(code,status);};
function number(value,duration){
 if(value===null||value===undefined)return null;
 // Studio projects durations as decimal strings, counters as integers.
 if(duration&&typeof value==='string'&&/^\d+(?:\.\d+)?$/.test(value))value=Number(value);
 if(typeof value!=='number'||!Number.isFinite(value)||value<0||value>1e12||(!duration&&!Number.isSafeInteger(value)))reject('invalid_measurement');
 return value;
}
function time(value){if(typeof value!=='string'||!/^\d{4}-\d{2}-\d{2}T.*(?:Z|[+-]\d{2}:\d{2})$/i.test(value))reject('invalid_event_timestamp');const t=Date.parse(value);if(!Number.isFinite(t))reject('invalid_event_timestamp');return t;}
function metric(usage,aliases,duration){for(const name of aliases){if(usage[name]!==null&&usage[name]!==undefined)return number(usage[name],duration);}return null;}
async function readPage(response,reviver){
 const reader=response.body?.getReader();if(!reader)reject('invalid_page');
 const decoder=new TextDecoder();let text='',size=0;
 for(;;){const {done,value}=await reader.read();if(done)break;size+=value.byteLength;if(size>MAX_PAGE_BYTES){await reader.cancel();reject('oversized_page');}text+=decoder.decode(value,{stream:true});}
 try{return JSON.parse(text+decoder.decode(),reviver);}catch{reject('invalid_page_json');}
}
export function summarizeUsage(items,now=new Date()){
 const period=now.toISOString().slice(0,7),start=Date.UTC(now.getUTCFullYear(),now.getUTCMonth(),1),end=Date.UTC(now.getUTCFullYear(),now.getUTCMonth()+1,1);
 const totals=Object.fromEntries(Object.keys(fields).map(k=>[k,0]));const unknown=new Set(),seen=new Set();let complete=true,count=0;
 const tokenMissing={translation_input_tokens:0,translation_output_tokens:0};
 const markUnknown=key=>{unknown.add(key);if(Object.hasOwn(tokenMissing,key))tokenMissing[key]++;};
 for(const item of items){
  if(!isObject(item)||item.schema_version!==1||typeof item.channel_key!=='string'||!roomKeyPattern.test(item.channel_key)||!Number.isSafeInteger(item.generation)||item.generation<1||!['closed','interrupted'].includes(item.outcome)||!['final','partial'].includes(item.completeness))reject('invalid_event');
  const id=`${item.channel_key}:${item.generation}`;if(seen.has(id))reject('duplicate_page_event');seen.add(id);
  const ended=time(item.ended_at);if(ended<start||ended>=end)continue;
  count++;if(item.completeness!=='final'||item.outcome!=='closed')complete=false;
  const usage=item.usage;if(usage===null){complete=false;for(const k of Object.keys(fields))markUnknown(k);continue;}
  if(!isObject(usage))reject('invalid_usage');
  if(usage.usage_complete===false||usage.simulated===true)complete=false;
  // Simulated usage must not be reported as real usage. Mark the affected totals unknown.
  if(usage.simulated===true){for(const k of Object.keys(fields))markUnknown(k);continue;}
  for(const [key,aliases] of Object.entries(fields)){
   const value=metric(usage,aliases,key==='transcription_seconds');
   if(value===null){markUnknown(key);if(required.has(key))complete=false;continue;}
   totals[key]+=value;if(!Number.isFinite(totals[key])||totals[key]>Number.MAX_SAFE_INTEGER)reject('aggregate_overflow');
  }
  for(const k of ['translation_usage_missing','transcription_usage_missing','unknown_outcome_count'])if(number(usage[k],false)>0)complete=false;
  if(number(usage.translation_errors,false)>0)complete=false;
 }
 for(const key of unknown)totals[key]=null;
 return {...totals,period,usage_available:true,usage_complete:complete,storage_mode:'studio',event_count:count,translation_token_coverage:Object.fromEntries(Object.entries(tokenMissing).map(([key,missing])=>[key,{reported_events:count-missing,missing_events:missing}])),period_attribution:'broadcast_ended_at_utc',room_usage_available:true,billing_enabled:false,payments_enabled:false,credit_settlement_enabled:false,test_credit_topups_enabled:false};
}
// The balance is a Studio ledger snapshot, not a reservation or a cloud charge.
const balanceFields=new Set(['available_credits','total_credits_consumed']);
function exactCredit(key,value,context){
 if(!balanceFields.has(key)||typeof value!=='number')return value;
 // Preserve the JSON number's original decimal lexeme. On runtimes without
 // source support, accept only safe integers; never round a fractional amount.
 return typeof context?.source==='string'?context.source:Number.isSafeInteger(value)?String(value):null;
}
function creditAmount(value,allowNegative){
 if(typeof value!=='string'||!(/^-?\d{1,12}(?:\.\d{1,12})?$/).test(value)||(!allowNegative&&value.startsWith('-')))reject('invalid_credit_amount');
 return value;
}
export async function readCreditBalance(base,installation,authorization,fetcher=fetch){
 const result={credit_balance_enabled:true,credit_balance_available:false,credit_balance_missing:false};
 try{
  const url=new URL(`/api/v1/app-runtime/${encodeURIComponent(installation)}/views/sermo_account_credit_balance/query`,base.origin);
  const r=await fetcher(url.toString(),{method:'POST',redirect:'manual',signal:AbortSignal.timeout(8000),headers:{Authorization:authorization,Accept:'application/json','Content-Type':'application/json'},body:JSON.stringify({limit:2,offset:0,filters:[]})});
  if(!r.ok){const status=r.status;await r.body?.cancel();console.warn('sermo account credit balance upstream HTTP status',status);reject('credit_view_rejected');}
  const data=await readPage(r,exactCredit);
  if(!isObject(data)||!Array.isArray(data.items)||data.count!==data.items.length||data.items.length>1)reject('invalid_credit_projection');
  if(data.items.length===0)return {...result,credit_balance_missing:true};
  const row=data.items[0];if(!isObject(row)||row.currency!=='USD')reject('invalid_credit_currency');
  return {...result,credit_balance_available:true,credit_balance:{currency:'USD',available_credits:creditAmount(row.available_credits,true),total_credits_consumed:creditAmount(row.total_credits_consumed,false)}};
 }catch(e){const reason=e instanceof UsageError?e.message:'credit_transport_or_decode_failure';console.warn('sermo account credit balance unavailable',reason);return {...result,credit_balance_error:reason};}
}
export async function accountUsage(request,env,{now=new Date(),fetcher=fetch,maxPages=MAX_PAGES}={}){
 try{
  const base=new URL(env.SERMON_STUDIO_API_URL),installation=env.SERMON_STUDIO_INSTALLATION_KEY;
  if(base.protocol!=='https:'||base.username||base.password||!installation||!/^[-_A-Za-z0-9]+$/.test(installation))reject('invalid_configuration');
  const url=new URL(`/api/v1/app-runtime/${encodeURIComponent(installation)}/usage-events`,base.origin);
  const authorization=request.headers.get('Authorization');if(!authorization?.startsWith('Bearer '))reject('missing_authorization',401);
  const signal=AbortSignal.timeout(DEADLINE_MS),items=[];let offset=0,finished=false;
  for(let page=0;page<maxPages;page++){
   url.searchParams.set('limit',String(PAGE));url.searchParams.set('offset',String(offset));
   const r=await fetcher(url.toString(),{method:'GET',redirect:'manual',signal,headers:{Authorization:authorization,Accept:'application/json'}});
   if(!r.ok){const status=r.status;await r.body?.cancel();console.warn('sermo account usage upstream HTTP status',status);reject('upstream_rejected',[401,403].includes(status)?status:503);}
   const data=await readPage(r);
   if(!isObject(data)||!Array.isArray(data.items)||data.count!==data.items.length||data.offset!==offset||!Number.isSafeInteger(data.limit)||data.limit<1||data.limit>PAGE||data.items.length>data.limit)reject('invalid_pagination');
   items.push(...data.items);if(data.items.length<data.limit){finished=true;break;}offset+=data.items.length;
  }
  if(!finished)reject('pagination_limit');
  const totals=summarizeUsage(items,now);
  const balance=await readCreditBalance(base,installation,authorization,fetcher);
  return json({...totals,...balance});
 }catch(e){console.warn('sermo account usage unavailable',e instanceof UsageError?e.message:'transport_or_decode_failure');return error(e instanceof UsageError?e.status:503,'Studio account usage temporarily unavailable. Refresh to try again.');}
}
