import {registerHooks} from 'node:module';
import {test} from 'node:test';
import assert from 'node:assert/strict';
registerHooks({resolve(specifier,context,next){if(specifier==='cloudflare:workers')return {url:'data:text/javascript,export class WorkerEntrypoint {}; export class DurableObject {constructor(ctx,env){this.ctx=ctx;this.env=env;}}',shortCircuit:true};return next(specifier,context);}});
const {default:worker,SermoRoom}=await import('./containerRouter.js');
const {usagePayload}=await import('./roomRouting.js');
const key='test_channel_key_123456789',epoch='a'.repeat(32),manifest='shadow-evidence:manifest';
const events=Array.from({length:1100},(_,i)=>({provider_request_id:`request_${i}`,region:'unknown'}));
function fixture(count=1100){
 const map=new Map([['room',{channel_key:key,owner_id:'owner',organization_id:'org',status:'live',started_at:new Date().toISOString(),last_speaker_at:Date.now()}]]);
 const snapshot={channel_key:key,status:'ended',archive:{state:'saved'},usage:{translation_requests:count},speaker_connections:0,shadow_evidence_checkpoint:{schema_version:1,pricing_policy_version:'openai_standard_2026_12_03_v2',epoch,count,final:true,chargeable:false}};
 const container={running:true,destroys:0,pageFailures:0,async destroy(){this.running=false;this.destroys++;},async setInactivityTimeout(){},getTcpPort(){return {fetch:async(url)=>{const u=new URL(url);if(u.pathname==='/internal/room-runtime')return Response.json(snapshot);assert.equal(u.pathname,'/internal/room-shadow-evidence');if(this.pageFailures>0){this.pageFailures--;return new Response(null,{status:503});}const offset=Number(u.searchParams.get('offset')),end=Number(u.searchParams.get('end'));return Response.json({epoch,offset,end,entries:events.slice(offset,end)});}};}};
 const storage={async get(k){return structuredClone(map.get(k));},async put(k,v){for(const [key,value] of (typeof k==='string'?[[k,v]]:Object.entries(k)))map.set(key,structuredClone(value));},async list({prefix,limit}){return new Map([...map].filter(([k])=>k.startsWith(prefix)).slice(0,limit));},async delete(keys){for(const k of (Array.isArray(keys)?keys:[keys]))map.delete(k);},async setAlarm(){},async deleteAlarm(){}};
 const env={SERMON_STUDIO_API_URL:'https://studio.example',SERMO_USAGE_URL:'https://studio.example/usage',SERMO_USAGE_TOKEN:'test'};
 const room=new SermoRoom({container,storage,blockConcurrencyWhile(fn){return fn();}},env);return {room,container,map,snapshot};
}
test('terminal checkpoint drains pages before destroy, sends only unchanged aggregate body with exact retry',async()=>{
 const x=fixture();const original=globalThis.fetch,calls=[];
 try{globalThis.fetch=async(url,options)=>{calls.push({body:options.body,id:options.headers['Idempotency-Key']});return calls.length===1?new Response(null,{status:503}):Response.json({accepted:true,event_id:calls[0].id});};
 await x.room.alarm();assert.equal(x.map.get('room').status,'finalizing');assert.equal(x.container.destroys,0);assert.equal(calls.length,0);
 await x.room.alarm();assert.equal(x.map.get('room').status,'finalizing');assert.equal(x.container.destroys,0);
 await x.room.alarm();assert.equal(x.map.get(manifest).stored,1100);assert.equal(x.map.get(manifest).state,'retained_final');assert.equal(x.map.get('room').status,'closed');assert.equal(x.container.destroys,1);assert.equal(calls.length,1);assert.deepEqual(JSON.parse(calls[0].body),JSON.parse(JSON.stringify(usagePayload(x.map.get('room')))));assert.equal(calls[0].body.includes('request_0'),false);assert.equal(calls[0].body.includes('settlement_evidence'),false);
 await x.room.alarm();assert.deepEqual(calls[0],calls[1]);assert.equal(x.map.get('room').delivery,'sent');
 x.map.get('room').cleanup_at=Date.now()-1;await x.room.alarm();assert.equal(x.map.get('room').compacted,true);assert.equal(x.map.has(manifest),false);assert.equal([...x.map.keys()].some(k=>k.startsWith('shadow-evidence:')),false);
 }finally{globalThis.fetch=original;}
});
test('interrupted container retains last successful private checkpoint and sends partial aggregates',async()=>{
 const x=fixture(10),original=globalThis.fetch,calls=[];x.snapshot.status='live';x.snapshot.archive.state='saving';x.snapshot.shadow_evidence_checkpoint.final=false;x.snapshot.speaker_connections=1;
 try{globalThis.fetch=async(url,options)=>{calls.push(JSON.parse(options.body));return Response.json({accepted:true,event_id:calls[0].event_id});};await x.room.alarm();assert.equal(x.map.get(manifest).stored,10);x.container.running=false;await x.room.alarm();assert.equal(x.map.get('room').status,'interrupted');assert.equal(x.map.get(manifest).state,'partial');assert.equal(calls[0].completeness,'partial');assert.equal('settlement_evidence' in calls[0],false);}finally{globalThis.fetch=original;}
});
test('private evidence route never allocates a public room',async()=>{const r=await worker.fetch(new Request('https://sermo.example/internal/room-shadow-evidence'),{SERMO_ROOMS:{getByName(){throw Error('must not allocate');}}});assert.equal(r.status,404);});

test('terminal evidence page transient failure retries without changing Studio event',async()=>{
 const x=fixture(10);x.container.pageFailures=1;const original=globalThis.fetch,calls=[];
 try{globalThis.fetch=async(url,options)=>{calls.push(JSON.parse(options.body));return Response.json({accepted:true,event_id:calls[0].event_id});};await x.room.alarm();assert.equal(x.map.get('room').status,'finalizing');assert.equal(x.container.destroys,0);assert.equal(calls.length,0);await x.room.alarm();assert.equal(x.map.get(manifest).state,'retained_final');assert.equal(x.container.destroys,1);assert.equal(calls.length,1);}
 finally{globalThis.fetch=original;}
});
test('persistent page failure never prevents terminal aggregate delivery',async()=>{
 const x=fixture(10);x.container.pageFailures=99;const original=globalThis.fetch,calls=[];
 try{globalThis.fetch=async(url,options)=>{calls.push(JSON.parse(options.body));return Response.json({accepted:true,event_id:calls[0].event_id});};await x.room.alarm();await x.room.alarm();assert.equal(x.container.destroys,0);await x.room.alarm();assert.equal(x.map.get(manifest).state,'review_required');assert.equal(x.map.get(manifest).stored,0);assert.equal(x.container.destroys,1);assert.equal(calls.length,1);assert.equal('settlement_evidence' in calls[0],false);}
 finally{globalThis.fetch=original;}
});

test('new-room summary is stored privately and capability probe follows unchanged terminal acknowledgement once',async()=>{
 const x=fixture(10),original=globalThis.fetch,calls=[];
 x.room.env.SERMON_STUDIO_INSTALLATION_KEY='test-installation';
 x.map.get('room').evidence_contract_probe_pending=true;
 x.snapshot.cost_summary={schema_version:1,currency:'USD',state:'estimated',transcription_usd:'0.017',translation_usd:'0.000232',estimated_total_usd:'0.017232',settlement_state:'shadow_only',credits_deducted_usd:'0',chargeable:false};
 try{
  globalThis.fetch=async(url,options)=>{
   calls.push(options.method);
   if(options.method==='GET'){
    if(url.endsWith('/credits/settlement-contract'))return Response.json({enabled:false});
    assert.equal(url,'https://studio.example/api/v1/app-runtime/test-installation/usage-evidence-contract');
    assert.equal(x.map.get('room').delivery,'sent');
    return Response.json({pricing_versions:['openai_standard_2026_12_03_v2'],paged_evidence:true,chargeable:false,financial_reservations_supported:false});
   }
   const event=JSON.parse(options.body);assert.equal('cost_summary' in event,false);assert.equal('settlement_evidence' in event,false);assert.deepEqual(event.usage,x.snapshot.usage);
   return Response.json({accepted:true,event_id:event.event_id});
  };
  await x.room.alarm();assert.deepEqual(x.map.get('room').cost_summary,x.snapshot.cost_summary);assert.deepEqual(calls,['POST','GET','GET']);
  await x.room.alarm();assert.deepEqual(calls,['POST','GET','GET']);assert.equal(x.map.get('room').evidence_contract_probe_pending,false);
 }finally{globalThis.fetch=original;}
});
