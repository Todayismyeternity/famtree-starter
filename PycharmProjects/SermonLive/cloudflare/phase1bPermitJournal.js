// Staged library for the existing room Durable Object. Never expose to browser.
// A claim is consumed BEFORE the caller may start exactly one provider request.
// No lease expiry or process restart makes a claim reusable.
import {moneyUnits,timeMs,validateOperation,validateReservation,validateBoundHold,validatePermit,atFinancialStage} from './phase1bSettlementClient.js';
const require=(ok,code)=>{if(!ok)throw new Error(code);};
const equal=(a,b)=>JSON.stringify(a)===JSON.stringify(b);
const canonical=o=>Object.fromEntries(Object.keys(o).sort().map(k=>[k,o[k]]));
export class Phase1bPermitJournal{
 constructor(storage,client,generation,{now=Date.now}={}){require(Number.isSafeInteger(generation)&&generation>0,'invalid_generation');require(typeof storage.transaction==='function','durable_transaction_required');this.storage=storage;this.client=client;this.now=now;this.prefix=`phase1b:${generation}:`;this.holdKey=this.prefix+'hold';}
 key(op){require(typeof op==='string'&&/^[A-Za-z0-9_-]{1,128}$/.test(op),'invalid_operation_key');return this.prefix+'operation:'+op;}
 async reserve(input){
  // Probe before a financial hold. Authentication and parent creation are the
  // responsibility of the future trusted room integration, not this library.
  await atFinancialStage('prepare_reservation',()=>validateReservation(input));const profile=await atFinancialStage('capability_probe',()=>this.client.assertReady());const request=canonical(input);
  await atFinancialStage('journal_intent',()=>this.storage.transaction(async tx=>{const h=await tx.get(this.holdKey);if(h?.pending){require(equal(h.pending,request),'unresolved_reservation_mutation');require(h.pending_profile_key===profile.pricing_profile_key,'pricing_profile_binding_changed');return;}require((h?.receipt?.revision??0)===request.expected_revision,'stale_revision');if(h?.receipt){validateBoundHold(h.receipt);require(h.receipt.pricing_profile_key===profile.pricing_profile_key,'pricing_profile_binding_changed');require(timeMs(h.receipt.lease_expires_at)>this.now(),'hold_expired');require(moneyUnits(request.reservation_usd)>=moneyUnits(h.receipt.reserved_usd),'decreasing_hold');}await tx.put(this.holdKey,{...h,pending:request,pending_profile_key:profile.pricing_profile_key});}));
  let receipt;
  try{receipt=await atFinancialStage('reservation_request',()=>this.client.reserve(request,profile));}catch(e){
   // Studio documents 402 as an atomic insufficient-funds rejection. There
   // is no new hold/revision to reconcile; retain the last committed receipt.
   if(e?.status===402)await this.storage.transaction(async tx=>{const h=await tx.get(this.holdKey);if(equal(h?.pending,request)){await tx.put(this.holdKey,h.receipt?{receipt:h.receipt}:{});}});
   throw e;
  }
  await atFinancialStage('journal_receipt',()=>this.storage.transaction(async tx=>{const h=await tx.get(this.holdKey);if(h?.receipt?.revision===receipt.revision&&!h.pending){require(equal(h.receipt,receipt),'hold_replay_mismatch');return;}require(equal(h?.pending,request)&&h.pending_profile_key===receipt.pricing_profile_key,'reservation_changed');await tx.put(this.holdKey,{receipt});}));
  require(timeMs(receipt.lease_expires_at)>this.now(),'hold_expired');return receipt;
 }
 async authorize(operations){
  require(Array.isArray(operations)&&operations.length>=1&&operations.length<=128,'invalid_batch');const ops=operations.map(o=>canonical(validateOperation(o)));require(new Set(ops.map(o=>o.operation_key)).size===ops.length,'duplicate_operation');
  // Commit intent before remote authorization. Never retry an uncertain permit
  // for dispatch, even if Studio might have committed it.
  const hold=await this.storage.transaction(async tx=>{const h=await tx.get(this.holdKey);require(h?.receipt&&!h.pending&&timeMs(h.receipt.lease_expires_at)>this.now(),'no_active_hold');validateBoundHold(h.receipt);for(const op of ops){require(!await tx.get(this.key(op.operation_key)),'operation_already_recorded');}for(const op of ops)await tx.put(this.key(op.operation_key),{operation:op,state:'authorizing',pricing_profile_key:h.receipt.pricing_profile_key});return h.receipt;});
  let results;
  try{results=ops.length===1?[await this.client.authorize(ops[0],hold)]:await this.client.authorizeBatch(ops,hold);}catch(e){await this.storage.transaction(async tx=>{for(const op of ops){const k=this.key(op.operation_key),r=await tx.get(k);if(r?.state==='authorizing')await tx.put(k,{...r,state:e?.status===402?'rejected':'authorization_uncertain'});}});throw e;}
  // Any rejected/replayed entry blocks the whole batch. No partial dispatch.
  const all=results.length===ops.length&&results.every(r=>r.dispatch_allowed===true&&r.pricing_profile_key===hold.pricing_profile_key&&timeMs(r.lease_expires_at)>this.now());
  const granted=await this.storage.transaction(async tx=>{const h=await tx.get(this.holdKey);const active=!!(h?.receipt&&!h.pending&&h.receipt.pricing_profile_key===hold.pricing_profile_key&&timeMs(h.receipt.lease_expires_at)>this.now());for(let i=0;i<ops.length;i++){const k=this.key(ops[i].operation_key),r=await tx.get(k);require(r?.state==='authorizing','authorization_record_changed');await tx.put(k,{...r,state:all&&active?'granted':'blocked',permit:results[i]});}return all&&active;});
  require(granted,'authorization_not_granted');
 }
 async claim(operationKeys){
  require(Array.isArray(operationKeys)&&operationKeys.length>=1&&operationKeys.length<=128&&new Set(operationKeys).size===operationKeys.length,'invalid_claim');
  // Storage transaction commits all claims before returning permission. A
  // crash after this point is uncertain dispatch, NOT safe-to-retry work.
  return this.storage.transaction(async tx=>{const h=await tx.get(this.holdKey);require(h?.receipt&&!h.pending&&timeMs(h.receipt.lease_expires_at)>this.now(),'no_active_hold');validateBoundHold(h.receipt);const rows=[];for(const op of operationKeys){const k=this.key(op),r=await tx.get(k);require(r?.state==='granted'&&r.pricing_profile_key===h.receipt.pricing_profile_key&&r.permit.pricing_profile_key===h.receipt.pricing_profile_key&&r.permit.dispatch_allowed===true&&timeMs(r.permit.lease_expires_at)>this.now(),'dispatch_not_available');validatePermit(r.permit,h.receipt);rows.push([k,r]);}for(const [k,r] of rows)await tx.put(k,{...r,state:'claimed',claimed_at:new Date(this.now()).toISOString()});return rows.map(([,r])=>({operation:r.operation,lease_expires_at:new Date(Math.min(timeMs(r.permit.lease_expires_at),timeMs(h.receipt.lease_expires_at))).toISOString(),budget_usd:r.permit.budget_usd,pricing_profile_key:r.pricing_profile_key}));});
 }
 async recordObserved(operationKey,providerRequestId){require(typeof providerRequestId==='string'&&providerRequestId.trim().length>0&&providerRequestId.length<=512,'invalid_provider_reference');return this.#stageCompletion(operationKey,{operation_key:operationKey,outcome:'observed',provider_request_id:providerRequestId},['claimed']);}
 async recordNeverDispatched(operationKey){return this.#stageCompletion(operationKey,{operation_key:operationKey,outcome:'not_dispatched'},['granted']);}
 async #stageCompletion(operationKey,completion,allowed){const key=this.key(operationKey);await this.storage.transaction(async tx=>{const r=await tx.get(key);require(r,'unknown_operation');if(r.completion){require(equal(r.completion,completion),'completion_conflict');return;}require(allowed.includes(r.state),'completion_not_proven');await tx.put(key,{...r,state:'completion_pending',completion});});}
 async flushCompletion(operationKey){const key=this.key(operationKey),r=await this.storage.get(key);require(r?.completion,'completion_missing');if(r.state==='completed')return r.completion.outcome;require(r.state==='completion_pending','completion_not_pending');const ack=await this.client.complete(r.completion);await this.storage.transaction(async tx=>{const current=await tx.get(key);require(equal(current?.completion,r.completion),'completion_changed');await tx.put(key,{...current,state:'completed'});});return ack.state;}
}
