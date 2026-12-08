// Generation-one sandbox coordinator. Only the room's private container RPC
// may request permits. Studio owns all holds, debits and balance revisions.
import {Phase1bSettlementClient,moneyUnits,timeMs,validateOperation,atFinancialStage} from './phase1bSettlementClient.js';
import {Phase1bPermitJournal} from './phase1bPermitJournal.js';
import {probeSettlementContract,APPROVED_AUDIO_MODEL,APPROVED_TEXT_MODELS} from './usageEvidenceContract.js';
const MIN_HOLD=50000000000n,MAX_HOLD=1000000000000000n,MAX_OPERATIONS=8192;
const MIN_HEADROOM=35_000,LEASE_SECONDS=900;
const assert=(ok,code)=>{if(!ok)throw new Error(code);};
const usd=n=>`${n/1000000000000n}.${(n%1000000000000n).toString().padStart(12,'0')}`;
const opKey=()=>crypto.randomUUID().replaceAll('-','');
// Pinned Studio v2 authorization ceilings in trillionths of a dollar. This
// only sizes a hold; Studio's independently calculated permit must match.
export function operationBudget(op){
 validateOperation(op);
 if(op.kind==='audio')return (BigInt(op.max_audio_seconds)*17000000000n+59n)/60n;
 const long=op.max_input_tokens>272000;
 const luna=op.model==='gpt-6-luna';
 return BigInt(op.max_input_tokens)*(luna?(long?500000n:250000n):(long?5000000n:2500000n))+BigInt(op.max_output_tokens)*(luna?(long?750000n:500000n):(long?7500000n:5000000n));
}
export function selectFinancialMode(contract,project,audio,text){
 assert(contract?.compatible===true,'settlement_capability_unavailable');
 if(contract.studio_enabled===false)return 'shadow';
 assert(contract.studio_enabled===true&&contract.ready===true&&contract.pricing_profile_verified===true&&project&&audio===APPROVED_AUDIO_MODEL&&APPROVED_TEXT_MODELS.includes(text),'financial_dispatch_not_ready');
 return 'sandbox';
}
export class RoomFinancialLifecycle{
 constructor(storage,env,room,{fetcher=(...args)=>globalThis.fetch(...args),now=Date.now}={}){
  assert(room.financial_mode==='sandbox','not_financial_room');this.storage=storage;this.room=room;this.now=now;
  this.client=new Phase1bSettlementClient(env,room.channel_key,1,{fetcher,now});this.journal=new Phase1bPermitJournal(storage,this.client,1,{now});
  this.stateKey=this.journal.prefix+'lifecycle';
 }
 async state(){return await this.storage.get(this.stateKey)??{allocated:'0',operations:0,blocked:false};}
 async block(){const s=await this.state();await this.storage.put(this.stateKey,{...s,blocked:true});}
 async ensureHold(extra=0n,{force=false,minimumMs=MIN_HEADROOM}={}){
  const [state,prior]=await atFinancialStage('read_hold',async()=>[await this.state(),await this.storage.get(this.journal.holdKey)]);assert(!state.blocked,'financial_dispatch_blocked');
  const hold=prior?.receipt;
  if(hold)assert(timeMs(hold.lease_expires_at)>this.now(),'hold_expired');
  const required=BigInt(state.allocated)+extra,amount=[MIN_HOLD,required,hold?moneyUnits(hold.reserved_usd):0n].reduce((a,b)=>a>b?a:b);
  assert(amount<=MAX_HOLD,'recording_budget_limit');
  if(hold&&!prior.pending&&!force&&moneyUnits(hold.reserved_usd)>=amount&&timeMs(hold.lease_expires_at)-this.now()>minimumMs)return hold;
  const profile=await atFinancialStage('capability_probe',()=>this.client.assertReady());
  const input=await atFinancialStage('prepare_reservation',()=>{assert(!hold||hold.pricing_profile_key===profile.pricing_profile_key,'pricing_profile_binding_changed');
  assert(!this.room.financial_profile_key||this.room.financial_profile_key===profile.pricing_profile_key,'pricing_profile_binding_changed');
  const lease=Math.min(LEASE_SECONDS,Math.floor((timeMs(profile.pricing_profile_expires_at)-this.now()-10000)/1000));
  assert(lease>=30&&lease*1000>minimumMs,'profile_expiring');
  return prior?.pending??{operation_key:opKey(),expected_revision:hold?.revision??0,reservation_usd:usd(amount),lease_seconds:lease};});
  // Reuse an unresolved reservation mutation exactly. Never increase its cap
  // by replaying the same key. If the lease has expired, stop rather than renew.
  const receipt=await this.journal.reserve(input);
  await atFinancialStage('hold_headroom',()=>assert(moneyUnits(receipt.reserved_usd)>=amount&&timeMs(receipt.lease_expires_at)-this.now()>minimumMs,'hold_headroom_unavailable'));
  return receipt;
 }
 async initialize(){return this.ensureHold();}
 async maintain(){const state=await this.state();if(state.blocked)return;const h=(await this.storage.get(this.journal.holdKey))?.receipt;if(h&&timeMs(h.lease_expires_at)-this.now()<120000){try{await this.ensureHold(0n,{force:true});}catch{await this.block();}}}
 async authorize(operations){
  assert(Array.isArray(operations)&&operations.length>=1&&operations.length<=8,'invalid_runtime_batch');
  const ops=operations.map(op=>validateOperation(op));
  assert(ops.every(o=>o.kind==='audio'?o.model===this.room.transcription_model&&o.max_audio_seconds===120:o.model===this.room.translation_model&&o.max_input_tokens<=80000&&o.max_output_tokens===1000),'runtime_operation_bounds');
  assert(ops.every(o=>o.kind===ops[0].kind)&&(ops[0].kind!=='audio'||ops.length===1),'mixed_runtime_batch');
  const state=await this.state();assert(!state.blocked&&state.operations+ops.length<=MAX_OPERATIONS,'recording_operation_limit');
  const bounds=ops.map(operationBudget),extra=bounds.reduce((a,b)=>a+b,0n);
  try{await this.ensureHold(extra,{minimumMs:ops[0].kind==='audio'?145000:MIN_HEADROOM});}catch(e){await this.block();throw e;}
  // Preserve the full worst-case liability before a Studio mutation. A lost
  // response never frees capacity. A rejected request never authorizes work.
  await this.storage.put(this.stateKey,{...state,allocated:String(BigInt(state.allocated)+extra),operations:state.operations+ops.length});
  try{
   await this.journal.authorize(ops);
   for(let i=0;i<ops.length;i++){const r=await this.storage.get(this.journal.key(ops[i].operation_key));assert(moneyUnits(r.permit.budget_usd)===bounds[i],'permit_budget_mismatch');assert(timeMs(r.permit.lease_expires_at)-this.now()> (ops[i].kind==='audio'?125000:30000),'permit_headroom_unavailable');}
   return await this.journal.claim(ops.map(o=>o.operation_key));
  }catch(e){await this.block();throw e;}
 }
 async extendAudio(key,expected){
  const r=await this.storage.get(this.journal.key(key));
  assert(r?.state==='claimed'&&r.operation.kind==='audio'&&r.operation.max_audio_seconds===expected&&!r.completion,'audio_not_extendable');
  assert(timeMs(r.permit.lease_expires_at)>this.now(),'audio_permit_expired');
  const next=expected+120;assert(next<=86400,'audio_session_limit');
  const op={...r.operation,max_audio_seconds:next},extra=operationBudget(op)-moneyUnits(r.permit.budget_usd);
  assert(extra>0n,'invalid_audio_extension_budget');
  const state=await this.state();let hold;try{hold=await this.ensureHold(extra,{force:true,minimumMs:145000});}catch(e){await this.block();throw e;}
  // Store intent before the extension. Never resume on a lost response: the
  // Python stream closes at its last locally confirmed deadline.
  await this.storage.put(this.stateKey,{...state,allocated:String(BigInt(state.allocated)+extra)});
  try{
   const permit=await this.client.extendAudio({operation_key:key,reservation_revision:hold.revision,expected_max_audio_seconds:expected,max_audio_seconds:next},hold);
   assert(moneyUnits(permit.budget_usd)===operationBudget(op),'extension_budget_mismatch');
   await this.storage.transaction(async tx=>{const current=await tx.get(this.journal.key(key));assert(current?.state==='claimed'&&current.operation.max_audio_seconds===expected&&!current.completion,'audio_operation_changed');await tx.put(this.journal.key(key),{...current,operation:op,permit});});
   return {operation:op,lease_expires_at:permit.lease_expires_at,budget_usd:permit.budget_usd,pricing_profile_key:permit.pricing_profile_key};
  }catch(e){await this.block();throw e;}
 }
 async bind(key,id,{final=false}={}){
  assert(typeof id==='string'&&/^[A-Za-z0-9_.:-]{1,180}$/.test(id),'invalid_provider_id');const k=this.journal.key(key);
  await this.storage.transaction(async tx=>{const r=await tx.get(k);assert(r&&['claimed','completion_pending','completed'].includes(r.state),'unclaimed_provider_operation');assert(!r.provider_id||r.provider_id===id,'provider_identity_conflict');await tx.put(k,{...r,provider_id:id});});
  if(final)await this.journal.recordObserved(key,id);
  return {accepted:true};
 }
 async recoverBindings(entries){
  const bindings=new Map();
  for(const entry of entries){const key=entry.dispatch_context?.financial_operation_key,id=entry.kind==='transcription_turn'?entry.provider_session_id:entry.provider_request_id||entry.provider_response_id;
   if(!key||!id)continue;const r=await this.storage.get(this.journal.key(key));
   assert(r&&r.pricing_profile_key===entry.dispatch_context.pricing_profile_key&&r.operation.kind===(entry.kind==='transcription_turn'?'audio':'text'),'observation_binding_mismatch');
   assert(!bindings.has(key)||bindings.get(key)===id,'observation_identity_conflict');bindings.set(key,id);
  }
  for(const [key,id] of bindings)await this.bind(key,id,{final:true});
 }
 // Completion ACKs are durable and idempotent. Do not lose a provider ID
 // when the container disappears. A claimed request with no ID is uncertain.
 async flush({terminal=false}={}){
  const rows=await this.storage.list({prefix:this.journal.prefix+'operation:'});let pending=0,uncertain=0,processed=0;
  for(const [,r] of rows){const key=r.operation.operation_key;
   if(terminal&&r.state==='claimed'&&r.provider_id){await this.journal.recordObserved(key,r.provider_id);r.state='completion_pending';}
   if(r.state==='completion_pending'){
    if(processed>=16){pending++;continue;}processed++;
    try{await this.journal.flushCompletion(key);}catch{pending++;}
   }else if(terminal&&r.state==='granted'){
    // Grant not consumed: proven never dispatched. A claimed operation can
    // never use this path even when a caller says its HTTP request failed.
    if(processed>=16){pending++;continue;}processed++;
    try{await this.journal.recordNeverDispatched(key);await this.journal.flushCompletion(key);}catch{pending++;}
   }else if(!['completed','rejected'].includes(r.state)&&terminal)uncertain++;
  }
  const finalRows=terminal?await this.storage.list({prefix:this.journal.prefix+'operation:'}):rows;
  return {pending,uncertain,zeroDispatch:terminal&&[...finalRows.values()].every(r=>r.state==='rejected'||(r.state==='completed'&&r.completion?.outcome==='not_dispatched'))};
 }
 async settle(){const prior=await this.storage.get(this.journal.holdKey);assert(prior?.receipt,'reservation_mutation_unresolved');return this.client.settle(prior.receipt);}
}
export {probeSettlementContract};
