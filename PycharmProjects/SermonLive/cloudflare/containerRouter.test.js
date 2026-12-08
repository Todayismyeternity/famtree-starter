import {registerHooks} from 'node:module';
import {test} from 'node:test';
import assert from 'node:assert/strict';
registerHooks({resolve(specifier,context,next){if(specifier==='cloudflare:workers')return {url:'data:text/javascript,export class WorkerEntrypoint {}; export class DurableObject {constructor(ctx,env){this.ctx=ctx;this.env=env;}}',shortCircuit:true};return next(specifier,context);}});
const {default:worker,SermoRoom}=await import('./containerRouter.js');
const {route,usagePayload}=await import('./roomRouting.js');
const key='test_channel_key_123456789';
function fixture(room, snapshot, env={}) {
 const store=new Map(room?[['room',structuredClone(room)]]:[]);let starts=0,destroys=0,alarm=0;
 const container={running:!!room,start(){starts++;this.running=true;},async destroy(){destroys++;this.running=false;},async setInactivityTimeout(){},getTcpPort(){return {fetch:async()=>Response.json(snapshot)}}};
 const ctx={container,blockConcurrencyWhile(fn){return fn();},storage:{async get(k){return structuredClone(store.get(k));},async put(k,v){store.set(k,structuredClone(v));},async setAlarm(t){alarm=t;},async deleteAlarm(){alarm=0;}}};
 return {obj:new SermoRoom(ctx,env),store,container,counts:()=>({starts,destroys,alarm})};
}
const base={channel_key:key,owner_id:'owner',organization_id:'org',status:'live',started_at:new Date().toISOString(),last_speaker_at:Date.now()};
const req=(path,method='GET')=>new Request(`https://sermo.example${path}`,{method});
test('only whitelisted room routes',()=>{assert.equal(route('GET',`/ws/channels/${key}`).key,key);assert.equal(route('GET','/internal/room-runtime'),null);assert.equal(route('POST',`/api/channels/${key}/destroy`),null);});
test('unknown room never starts a container',async()=>{const x=fixture(null,{});assert.equal((await x.obj.fetch(req(`/api/channels/${key}`))).status,404);assert.equal(x.counts().starts,0);});
test('archive pending keeps container alive',async()=>{const x=fixture(base,{channel_key:key,status:'ended',archive:{state:'saving'},usage:{audio_seconds_forwarded:20},speaker_connections:0});await x.obj.alarm();assert.equal(x.store.get('room').status,'finalizing');assert.equal(x.counts().destroys,0);assert.equal(x.store.get('room').usage.audio_seconds_forwarded,20);});
test('saved archive persists usage before destruction and closed link cannot restart',async()=>{const x=fixture(base,{channel_key:key,status:'ended',archive:{state:'saved'},usage:{audio_seconds_forwarded:20},speaker_connections:0});await x.obj.alarm();assert.equal(x.store.get('room').status,'closed');assert.equal(x.store.get('room').delivery,'awaiting_configuration');assert.equal(x.counts().destroys,1);assert.equal((await x.obj.fetch(req(`/api/channels/${key}`))).status,410);assert.equal(x.counts().starts,0);assert.equal(usagePayload(x.store.get('room')).completeness,'final');});
test('crash preserves partial usage and does not restart',async()=>{const x=fixture({...base,usage:{audio_seconds_forwarded:10}},{});x.container.running=false;await x.obj.alarm();assert.equal(x.store.get('room').status,'interrupted');assert.equal(usagePayload(x.store.get('room')).completeness,'partial');assert.equal(x.counts().starts,0);});
test('public worker health does not allocate and internal route is blocked',async()=>{const env={SERMO_ROOMS:{getByName(){throw Error('unexpected allocation');}}};assert.equal((await worker.fetch(req('/health'),env)).status,200);assert.equal((await worker.fetch(req('/internal/room-runtime'),env)).status,404);});
test('usage delivery requires exact acknowledgement and retries same event',async()=>{const env={SERMON_STUDIO_API_URL:'https://studio.example',SERMO_USAGE_URL:'https://studio.example/usage',SERMO_USAGE_TOKEN:'test'};const x=fixture({...base,status:'closed',ended_at:new Date().toISOString(),usage:{}},{},env);const original=globalThis.fetch;const ids=[];try{globalThis.fetch=async(url,opts)=>{ids.push(opts.headers['Idempotency-Key']);return Response.json(ids.length===1?{accepted:true,event_id:'wrong'}:{accepted:true,event_id:ids[1]});};await x.obj.alarm();assert.equal(x.store.get('room').delivery,'retry');await x.obj.alarm();assert.equal(x.store.get('room').delivery,'sent');assert.equal(ids[0],ids[1]);}finally{globalThis.fetch=original;}});

test('signed owner provisions exactly one dedicated container and wrong owner cannot use it',async()=>{
 const orig=globalThis.fetch;const issuer='https://auth-test.example';const installation='test-installation';
 const kp=await crypto.subtle.generateKey({name:'RSASSA-PKCS1-v1_5',modulusLength:2048,publicExponent:new Uint8Array([1,0,1]),hash:'SHA-256'},true,['sign','verify']);
 const jwk={...await crypto.subtle.exportKey('jwk',kp.publicKey),kid:'test-key',alg:'RS256',use:'sig'};
 const b64=v=>Buffer.from(JSON.stringify(v)).toString('base64url');const owner='aabbccdd-1111-2222-3333-444455556666',org='aabbccdd-1111-2222-3333-444455557777';
 async function token(sub){const now=Math.floor(Date.now()/1000);const raw=b64({typ:'studio-external+jwt',alg:'RS256',kid:'test-key'})+'.'+b64({iss:issuer,aud:`urn:integribyte:app-runtime:${installation}`,installation_key:installation,token_use:'studio_external_access',sub,oid:org,sid:owner,jti:org,iat:now,nbf:now,exp:now+240});return raw+'.'+Buffer.from(await crypto.subtle.sign('RSASSA-PKCS1-v1_5',kp.privateKey,new TextEncoder().encode(raw))).toString('base64url');}
 const env={SERMON_STUDIO_API_URL:issuer,SERMON_STUDIO_INSTALLATION_KEY:installation,OPENAI_API_KEY:'fake',SERMON_ALLOWED_ORIGINS:'https://sermo.example',SERMO_USAGE_TOKEN:'isu_test_only'};
 const x=fixture(null,{status:'ok',mode:'cloudflare-room',openai_enabled:true,studio_sync:true},env);env.SERMO_ROOMS={getByName(name){assert.equal(name,key);return {fetch:r=>x.obj.fetch(r)};}};
 const body={channel_key:key,title:'Test',source_language:'en'};
 const create=tok=>new Request('https://sermo.example/api/channels',{method:'POST',headers:tok?{Authorization:`Bearer ${tok}`}:{},body:JSON.stringify(body)});
 try{globalThis.fetch=async url=>String(url).endsWith('/credits/settlement-contract')?Response.json({schema_version:1,financial_reservations_supported:true,enabled:false,payment_mode:'sandbox',currency:'usd',pricing_version:'openai_standard_2026_12_03_v2',money_decimal_places:12,lease_min_seconds:30,lease_max_seconds:900,max_reservation_usd:'1000.000000000000',operation_authorization_required:true,batch_operations_supported:true,audio_extension_supported:true,max_batch_operations:128,requires_final_provider_evidence:true,historical_events_chargeable:false,live_money_supported:false}):Response.json({keys:[jwk]});assert.equal((await worker.fetch(create(),env)).status,401);assert.equal(x.counts().starts,0);const t=await token(owner);assert.equal((await worker.fetch(create(t),env)).status,200);assert.equal(x.counts().starts,1);assert.equal(x.store.get('room').owner_id,owner);assert.equal((await worker.fetch(create(t),env)).status,200);assert.equal(x.counts().starts,1);const other=await token(org);assert.equal((await worker.fetch(create(other),env)).status,403);assert.equal(x.counts().starts,1);
 // The owner-scoped usage route never exposes a recording estimate to another owner.
 const usageReq=tok=>new Request(`https://sermo.example/api/channels/${key}/usage`,{headers:tok?{Authorization:`Bearer ${tok}`}:{}});
 const summary={schema_version:1,currency:'USD',state:'estimated',transcription_usd:'0.017',translation_usd:'0.000232',estimated_total_usd:'0.017232',settlement_state:'shadow_only',credits_deducted_usd:'0',chargeable:false};
 const active=x.store.get('room');x.store.set('room',{...active,cost_summary:summary});
 assert.equal((await (await worker.fetch(usageReq(t),env)).json()).cost_summary,null);
 x.store.set('room',{...active,status:'closed',cost_summary:summary});
 assert.equal((await worker.fetch(usageReq(),env)).status,401);assert.equal((await worker.fetch(usageReq(other),env)).status,403);
 assert.deepEqual((await (await worker.fetch(usageReq(t),env)).json()).cost_summary,summary);
 x.store.set('room',active);
 const del=tok=>new Request('https://sermo.example/api/transcripts/delete',{method:'POST',headers:tok?{Authorization:`Bearer ${tok}`}:{},body:JSON.stringify({record_key:key})});
 let calls=0, nextReceipt=null;env.SERMON_STUDIO_SERVER_KEY='server-only';globalThis.fetch=async(url,opts)=>{if(opts.method==='GET'&&String(url).endsWith('-contract'))return Response.json({});if(String(url).endsWith('/views/sermon_transcript_detail/query'))return Response.json({items:[{channel_key:key}],count:1});if(new URL(url).pathname.endsWith('/usage-events'))return Response.json({items:[],count:0,limit:25,offset:0});calls++;assert.equal(String(url),`${issuer}/api/v1/app-runtime/${installation}/actions/sermo_delete_transcript/execute`);assert.equal(opts.redirect,'manual');assert.equal(opts.headers['X-IntegriByte-Server-Key'],'server-only');assert.equal(opts.headers.Authorization,`Bearer ${t}`);assert.deepEqual(JSON.parse(opts.body),{schema_version:1,record_key:key});return nextReceipt??Response.json({status:'deleted',deleted:true});};
 assert.equal((await worker.fetch(del(),env)).status,401);assert.equal((await worker.fetch(del(other),env)).status,403);assert.equal((await worker.fetch(del(t),env)).status,409);assert.equal(calls,0);
 const closed={...x.store.get('room'),status:'closed',delivery:'retry',archive:{state:'saved'},usage:{runtime_seconds:10}};x.store.set('room',closed);x.container.running=false;
 nextReceipt=Response.json({detail:'recording_settlement_reconciliation_required'},{status:409});assert.equal((await worker.fetch(del(t),env)).status,409);assert.equal(calls,1);
 // A stale local delivery flag is not an authoritative block.
 x.store.set('room',{...closed,delivery:'retry'});
 nextReceipt=Response.json({status:'duplicate',deleted:false});assert.equal((await worker.fetch(del(t),env)).status,502);assert.equal(x.store.get('room').deleted,undefined);
 nextReceipt=Response.json({detail:'recording_completion_unverified'},{status:409});const completion=await worker.fetch(del(t),env);assert.equal(completion.status,409);assert.match(await completion.text(),/not verified recording completion/);assert.equal(x.store.get('room').deleted,undefined);
 nextReceipt=Response.json({detail:{code:'recording_settlement_reconciliation_required'}},{status:409});const settlement=await worker.fetch(del(t),env);assert.equal(settlement.status,409);assert.match(await settlement.text(),/requires settlement reconciliation/);assert.equal(x.store.get('room').deleted,undefined);
 nextReceipt=Response.json({detail:'private_error_value'},{status:409});const unknown=await worker.fetch(del(t),env);assert.equal(unknown.status,409);assert.doesNotMatch(await unknown.text(),/private_error_value/);assert.equal(x.store.get('room').deleted,undefined);
 nextReceipt=null;calls=0;const receipt=await worker.fetch(del(t),env);assert.equal(receipt.status,200);assert.deepEqual(await receipt.json(),{status:'deleted',deleted:true});assert.equal(calls,1);assert.equal(x.store.get('room').archive,undefined);assert.equal(x.store.get('room').usage.runtime_seconds,10);assert.equal((await worker.fetch(del(t),env)).status,200);assert.equal(calls,1);
 assert.equal((await worker.fetch(create(t),env)).status,409);assert.equal(x.counts().starts,1);
 x.store.set('room',{...x.store.get('room'),cleanup_at:Date.now()-1});await x.obj.alarm();assert.equal(x.store.get('room').compacted,undefined);assert.equal(x.store.get('room').usage.runtime_seconds,10);assert.equal((await worker.fetch(create(t),env)).status,409);assert.equal((await worker.fetch(del(t),env)).status,200);assert.equal(x.counts().starts,1);assert.equal(calls,1);
 }finally{globalThis.fetch=orig;}
});

test('usage redirect never follows or discards a terminal event',async()=>{const env={SERMON_STUDIO_API_URL:'https://studio.example',SERMO_USAGE_URL:'https://studio.example/usage',SERMO_USAGE_TOKEN:'test'};const x=fixture({...base,status:'closed',ended_at:new Date().toISOString(),usage:{}},{},env);const original=globalThis.fetch;const calls=[];try{globalThis.fetch=async(url,opts)=>{assert.equal(opts.redirect,'manual');calls.push({url:String(url),body:opts.body,id:opts.headers['Idempotency-Key']});return calls.length===1?new Response(null,{status:307,headers:{Location:'https://untrusted.example/usage'}}):Response.json({accepted:true,event_id:calls[0].id});};await x.obj.alarm();assert.equal(x.store.get('room').delivery,'retry');assert.equal(calls.length,1);await x.obj.alarm();assert.equal(x.store.get('room').delivery,'sent');assert.deepEqual(calls[0],calls[1]);}finally{globalThis.fetch=original;}});


test('422 logs only validation fields and retries the frozen original body',async()=>{
 const env={SERMON_STUDIO_API_URL:'https://studio.example',SERMO_USAGE_URL:'https://studio.example/usage',SERMO_USAGE_TOKEN:'test'};
 const x=fixture({...base,status:'closed',ended_at:new Date().toISOString(),usage:{audio_seconds_forwarded:1/48000,transcription_segments:null,meter_schema_version:2}},{},env);
 const origFetch=globalThis.fetch,origWarn=console.warn,logs=[],calls=[];
 try{console.warn=(...args)=>logs.push(args.join(' '));globalThis.fetch=async(url,opts)=>{calls.push({id:opts.headers['Idempotency-Key'],body:opts.body});assert.equal(x.store.get('room').terminal_usage_body,opts.body);return calls.length===1?Response.json({detail:[{loc:['body','usage','audio_seconds_forwarded'],type:'decimal_max_places',input:'PRIVATE_VALUE',msg:'PRIVATE_MESSAGE'},{loc:['body','usage','PRIVATE_ID'],type:'PRIVATE_TYPE',input:'PRIVATE_VALUE'}]},{status:422}):Response.json({accepted:true,event_id:calls[0].id});};
 await x.obj.alarm();assert.equal(x.store.get('room').delivery,'retry');assert.equal(x.store.get('room').delivery_http_status,422);assert.ok(x.counts().alarm-Date.now()>290000);assert.ok(logs.join(' ').includes('body.usage.audio_seconds_forwarded'));assert.ok(logs.join(' ').includes('decimal_max_places'));assert.ok(!logs.join(' ').includes('PRIVATE_'));
 const room=x.store.get('room');room.usage.audio_seconds_forwarded=999;x.store.set('room',room);await x.obj.alarm();assert.deepEqual(calls[0],calls[1]);assert.equal(x.store.get('room').delivery,'sent');assert.equal(x.store.get('room').delivery_http_status,undefined);assert.equal(x.counts().starts,0);
 }finally{globalThis.fetch=origFetch;console.warn=origWarn;}
});
test('409 retains event and schedules slower reconciliation',async()=>{
 const env={SERMON_STUDIO_API_URL:'https://studio.example',SERMO_USAGE_URL:'https://studio.example/usage',SERMO_USAGE_TOKEN:'test'};const x=fixture({...base,status:'closed',ended_at:new Date().toISOString(),usage:{}},{},env);const original=globalThis.fetch;
 try{globalThis.fetch=async()=>Response.json({detail:'private conflict information'},{status:409});await x.obj.alarm();assert.equal(x.store.get('room').delivery,'retry');assert.equal(x.store.get('room').delivery_http_status,409);assert.ok(x.store.get('room').terminal_usage_body);assert.ok(x.counts().alarm-Date.now()>890000);assert.equal(x.counts().starts,0);}finally{globalThis.fetch=original;}
});


test('acknowledged terminal room retains diagnostic metadata for a day then compacts',async()=>{
 const env={SERMON_STUDIO_API_URL:'https://studio.example',SERMO_USAGE_URL:'https://studio.example/usage',SERMO_USAGE_TOKEN:'test'};
 const x=fixture({...base,status:'closed',ended_at:new Date().toISOString(),usage:{runtime_seconds:12},archive:{state:'saved'}},{},env);const orig=globalThis.fetch;let calls=0;
 try{globalThis.fetch=async(url,opts)=>{calls++;return Response.json({accepted:true,event_id:opts.headers['Idempotency-Key']});};
 await x.obj.alarm();const r=x.store.get('room');assert.equal(r.delivery,'sent');assert.equal(x.counts().destroys,1);assert.ok(r.cleanup_at>Date.now()+86390000);assert.equal(x.counts().alarm,r.cleanup_at);assert.ok(r.terminal_usage_body);assert.equal(r.usage.runtime_seconds,12);
 await x.obj.alarm();assert.equal(calls,1);assert.equal(x.store.get('room').cleanup_at,r.cleanup_at);
 x.store.set('room',{...r,cleanup_at:Date.now()-1});await x.obj.alarm();assert.deepEqual(x.store.get('room'),{channel_key:key,owner_id:base.owner_id,organization_id:base.organization_id,status:'closed',delivery:'sent',compacted:true,deleted:false});assert.equal(x.counts().alarm,0);assert.equal((await x.obj.fetch(req(`/api/channels/${key}`))).status,410);assert.equal(calls,1);assert.equal(x.counts().starts,0);
 }finally{globalThis.fetch=orig;}
});
test('unacknowledged event is never compacted even past retention deadline',async()=>{
 const env={SERMON_STUDIO_API_URL:'https://studio.example',SERMO_USAGE_URL:'https://studio.example/usage',SERMO_USAGE_TOKEN:'test'};
 const x=fixture({...base,status:'closed',ended_at:new Date().toISOString(),cleanup_at:Date.now()-1,usage:{runtime_seconds:12}},{},env);const orig=globalThis.fetch;
 try{globalThis.fetch=async()=>new Response(null,{status:503});await x.obj.alarm();assert.equal(x.store.get('room').delivery,'retry');assert.ok(x.store.get('room').terminal_usage_body);assert.equal(x.store.get('room').compacted,undefined);assert.ok(x.counts().alarm>Date.now());}finally{globalThis.fetch=orig;}
});
test('previously acknowledged room backfills retention on a later request',async()=>{
 const x=fixture({...base,status:'closed',delivery:'sent',usage:{runtime_seconds:12}},{});x.container.running=false;
 assert.equal((await x.obj.fetch(req(`/api/channels/${key}`))).status,410);assert.ok(x.counts().alarm>0);await x.obj.alarm();assert.ok(x.store.get('room').cleanup_at>Date.now()+86390000);assert.equal(x.counts().starts,0);
});
