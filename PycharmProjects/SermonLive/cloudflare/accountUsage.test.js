import {test} from 'node:test';
import assert from 'node:assert/strict';
import {registerHooks} from 'node:module';
import {summarizeUsage,accountUsage,readCreditBalance} from './accountUsage.js';
registerHooks({resolve(specifier,context,next){if(specifier==='cloudflare:workers')return {url:'data:text/javascript,export class WorkerEntrypoint {}; export class DurableObject {}',shortCircuit:true};return next(specifier,context);}});
const {default:worker}=await import('./containerRouter.js');
const now=new Date('2026-11-30T20:00:00Z');
const event=(i,usage={},extra={})=>({schema_version:1,channel_key:`test_channel_key_${String(i).padStart(12,'0')}`,generation:1,ended_at:'2026-11-12T12:00:00Z',outcome:'closed',completeness:'final',usage:{audio_seconds_forwarded:'60.25',translation_requests:3,translation_responses:2,translation_input_tokens:123,translation_output_tokens:45,translation_errors:0,translation_usage_missing:0,usage_complete:true,...usage},...extra});
const env={SERMON_STUDIO_API_URL:'https://studio.account.example',SERMON_STUDIO_INSTALLATION_KEY:'installation',SERMO_USAGE_TOKEN:'NEVER_SEND',SERMO_ROOMS:{getByName(){assert.fail('account must not allocate a room');}}};
const req=new Request('https://worker.example/api/account/usage',{headers:{Authorization:'Bearer speaker-token'}});
const page=(items,offset=0,limit=25)=>Response.json({items,count:items.length,offset,limit});
test('UTC monthly sums, v1 fallback, and no pricing or internal IDs',()=>{
 const data=summarizeUsage([event(1),event(2,{translation_responses:null,translation_successes:4}),event(3,{}, {ended_at:'2026-10-31T23:59:59Z'}),event(4,{}, {ended_at:'2026-12-01T00:00:00Z'})],now);
 assert.equal(data.period,'2026-11');assert.equal(data.event_count,2);assert.equal(data.transcription_seconds,120.5);assert.equal(data.translation_responses,6);assert.equal(data.translation_input_tokens,246);assert.equal(data.usage_complete,true);assert.equal(data.billing_enabled,false);assert.equal(data.credit_settlement_enabled,false);assert.equal(data.estimated_provider_cost,undefined);assert.equal(data.channel_key,undefined);
});
test('null or redacted measurement stays unknown, not zero; partial and failed usage flagged',()=>{
 const data=summarizeUsage([event(1),event(2,{translation_input_tokens:null,translation_errors:1},{completeness:'partial'})],now);assert.equal(data.translation_input_tokens,null);assert.equal(data.translation_requests,6);assert.equal(data.translation_failed_requests,1);assert.equal(data.usage_complete,false);
 const unknown=summarizeUsage([event(1,{}, {usage:null,outcome:'interrupted',completeness:'partial'})],now);assert.equal(unknown.transcription_seconds,null);assert.equal(unknown.usage_complete,false);
 const simulated=summarizeUsage([event(1,{simulated:true})],now);assert.equal(simulated.translation_requests,null);assert.equal(simulated.usage_complete,false);
});
test('empty month is available with zero accepted events; boundary uses ending time',()=>{const data=summarizeUsage([event(1,{}, {ended_at:'2026-11-01T00:30:00+01:00'})],now);assert.equal(data.usage_available,true);assert.equal(data.event_count,0);assert.equal(data.transcription_seconds,0);});
test('invalid and duplicate events fail closed',()=>{assert.throws(()=>summarizeUsage([event(1),event(1)],now),/duplicate_page_event/);assert.throws(()=>summarizeUsage([event(1,{translation_requests:-1})],now),/invalid_measurement/);assert.throws(()=>summarizeUsage([event(1,{}, {ended_at:'not-a-date'})],now),/invalid_event_timestamp/);});
test('all pages read with speaker bearer only; no container or ingestion secret',async()=>{
 const calls=[];const response=await accountUsage(req,env,{now,fetcher:async(url,opts)=>{const u=new URL(url);if(opts.method==='POST')return Response.json({items:[],count:0});calls.push(u.searchParams.get('offset'));assert.equal(u.pathname,'/api/v1/app-runtime/installation/usage-events');assert.equal(u.origin,env.SERMON_STUDIO_API_URL);assert.equal(opts.method,'GET');assert.equal(opts.redirect,'manual');assert.equal(opts.headers.Authorization,'Bearer speaker-token');assert.equal(Object.keys(opts.headers).length,2);return calls.length===1?page(Array.from({length:25},(_,i)=>event(i))):page([event(25)],25);}});
 assert.equal(response.status,200);assert.deepEqual(calls,['0','25']);assert.equal((await response.json()).event_count,26);
});
test('redirects, bad pages, and bounded pagination never return misleading totals',async()=>{
 for(const fetcher of [async()=>new Response(null,{status:302,headers:{Location:'https://evil.example'}}),async()=>Response.json({items:[],count:10,offset:0,limit:25}),async()=>page(Array.from({length:25},(_,i)=>event(i)))]){const r=await accountUsage(req,env,{now,fetcher,maxPages:1});assert.equal(r.status,503);assert.equal((await r.json()).usage_available,undefined);}
});
test('upstream 401/403 are surfaced, not fabricated zero usage',async()=>{for(const status of [401,403])assert.equal((await accountUsage(req,env,{now,fetcher:async()=>new Response(null,{status})})).status,status);});
test('signed account request routes to Studio, rejects unauthenticated requests; legacy routes explicit',async()=>{
 const issuer=env.SERMON_STUDIO_API_URL,installation=env.SERMON_STUDIO_INSTALLATION_KEY,id='12345678-1234-1234-1234-123456789abc';
 const kp=await crypto.subtle.generateKey({name:'RSASSA-PKCS1-v1_5',modulusLength:2048,publicExponent:new Uint8Array([1,0,1]),hash:'SHA-256'},true,['sign','verify']);
 const jwk={...await crypto.subtle.exportKey('jwk',kp.publicKey),kid:'test-account-key',alg:'RS256',use:'sig'};
 const b64=x=>Buffer.from(JSON.stringify(x)).toString('base64url'),t=Math.floor(Date.now()/1000);
 const raw=b64({alg:'RS256',typ:'studio-external+jwt',kid:jwk.kid})+'.'+b64({iss:issuer,aud:`urn:integribyte:app-runtime:${installation}`,installation_key:installation,token_use:'studio_external_access',sub:id,oid:id,sid:id,jti:id,iat:t,nbf:t,exp:t+240,display_name:'Verified speaker'});
 const token=raw+'.'+Buffer.from(await crypto.subtle.sign('RSASSA-PKCS1-v1_5',kp.privateKey,new TextEncoder().encode(raw))).toString('base64url');
 const original=globalThis.fetch;let reads=0;const e={...env,SERMON_ALLOWED_ORIGINS:'https://app.example'};
 const call=(path,method='GET',auth=true)=>worker.fetch(new Request('https://worker.example'+path,{method,headers:{Origin:'https://app.example',...(auth?{Authorization:`Bearer ${token}`}:{})}}),e);
 try{globalThis.fetch=async(url,opts)=>{if(String(url).endsWith('/jwks.json'))return Response.json({keys:[jwk]});reads++;assert.equal(opts.headers.Authorization,`Bearer ${token}`);if(opts.method==='POST')return Response.json({items:[{currency:'USD',available_credits:'9.123456789012',total_credits_consumed:'0.876543210988',revision:3,last_settlement_key:'internal'}],count:1});return page([]);};
 assert.equal((await call('/api/account/usage','GET',false)).status,401);assert.equal(reads,0);const r=await call('/api/account/usage');assert.equal(r.status,200);assert.equal(r.headers.get('Access-Control-Allow-Origin'),'https://app.example');assert.equal(r.headers.get('Cache-Control'),'no-store');const account=await r.json();assert.equal(account.usage_available,true);assert.equal(account.credit_balance.available_credits,'9.123456789012');assert.equal(account.credit_balance.revision,undefined);assert.equal(account.credit_settlement_enabled,false);assert.equal(account.test_credit_topups_enabled,false);assert.equal(reads,2);
 assert.equal((await (await call('/api/me')).json()).display_name,'Verified speaker');assert.equal((await call('/api/channels')).status,410);assert.equal((await call('/api/account/credits/test-add','POST')).status,403);for(const p of ['login','signup'])assert.equal((await call('/api/auth/'+p,'POST')).status,410);assert.equal((await (await call('/api/donations/status')).json()).payments_enabled,false);assert.equal(reads,2);
 }finally{globalThis.fetch=original;}
});

const balanceArgs=[new URL(env.SERMON_STUDIO_API_URL),'installation','Bearer speaker-token'];
const balanceRow={currency:'USD',available_credits:'12.000000000001',total_credits_consumed:'0.999999999999',revision:17,owner_id:'private',last_settlement_key:'private'};
const balanceResponse=(items)=>Response.json({items,count:items.length});
test('credit view uses original owner-scoped query and never a server credential',async()=>{
 const b=await readCreditBalance(...balanceArgs,async(url,opts)=>{assert.equal(url,'https://studio.account.example/api/v1/app-runtime/installation/views/sermo_account_credit_balance/query');assert.equal(opts.method,'POST');assert.equal(opts.redirect,'manual');assert.deepEqual(opts.headers,{Authorization:'Bearer speaker-token',Accept:'application/json','Content-Type':'application/json'});assert.deepEqual(JSON.parse(opts.body),{limit:2,offset:0,filters:[]});return balanceResponse([balanceRow]);});
 assert.deepEqual(b,{credit_balance_enabled:true,credit_balance_available:true,credit_balance_missing:false,credit_balance:{currency:'USD',available_credits:'12.000000000001',total_credits_consumed:'0.999999999999'}});
});
test('exact numeric JSON lexemes survive without floating point rounding',async()=>{const b=await readCreditBalance(...balanceArgs,async()=>new Response('{"items":[{"currency":"USD","available_credits":999999999999.123456789012,"total_credits_consumed":1.000000000001}],"count":1}'));assert.equal(b.credit_balance.available_credits,'999999999999.123456789012');assert.equal(b.credit_balance.total_credits_consumed,'1.000000000001');});
test('empty balance is missing, not zero and not a transport error',async()=>{const b=await readCreditBalance(...balanceArgs,async()=>balanceResponse([]));assert.equal(b.credit_balance_missing,true);assert.equal(b.credit_balance_available,false);assert.equal(b.credit_balance,undefined);});
test('invalid or duplicate balances fail closed',async()=>{for(const rows of [[balanceRow,balanceRow],[{...balanceRow,currency:'EUR'}],[{...balanceRow,available_credits:null}],[{...balanceRow,total_credits_consumed:'-1'}],[{...balanceRow,available_credits:'0.0000000000001'}]]){const b=await readCreditBalance(...balanceArgs,async()=>balanceResponse(rows));assert.equal(b.credit_balance_available,false);assert.equal(b.credit_balance_missing,false);assert.equal(b.credit_balance,undefined);}});
test('balance HTTP failure and redirect do not erase valid monthly usage or follow redirects',async()=>{for(const status of [302,403,503]){const r=await accountUsage(req,env,{now,fetcher:async(url,opts)=>opts.method==='GET'?page([event(1)]):new Response(null,{status,headers:{Location:'https://evil.example'}})});assert.equal(r.status,200);const data=await r.json();assert.equal(data.usage_available,true);assert.equal(data.translation_requests,3);assert.equal(data.credit_balance_available,false);assert.equal(data.credit_balance_missing,false);assert.equal(data.credit_settlement_enabled,false);}});

test('token coverage distinguishes reported zero from unknown and excludes other months',()=>{const d=summarizeUsage([event(1,{translation_input_tokens:0}),event(2,{translation_input_tokens:null}),event(3,{},{usage:null}),event(4,{simulated:true}),event(5,{},{ended_at:'2026-10-01T00:00:00Z'})],now);assert.deepEqual(d.translation_token_coverage,{translation_input_tokens:{reported_events:1,missing_events:3},translation_output_tokens:{reported_events:2,missing_events:2}});assert.equal(d.translation_input_tokens,null);assert.equal(d.translation_output_tokens,null);});
