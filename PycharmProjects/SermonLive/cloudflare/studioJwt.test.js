import {test} from 'node:test';
import assert from 'node:assert/strict';
import {verifyStudio,studioAuthReason} from './studioJwt.js';
const env={SERMON_STUDIO_API_URL:'https://diagnostic.example',SERMON_STUDIO_INSTALLATION_KEY:'test'};
const id='12345678-1234-1234-1234-123456789abc';
const now=Math.floor(Date.now()/1000);
const header={alg:'RS256',typ:'studio-external+jwt',kid:'test'};
const payload={iss:env.SERMON_STUDIO_API_URL,aud:'urn:integribyte:app-runtime:test',installation_key:'test',token_use:'studio_external_access',sub:id,oid:id,sid:id,jti:id,iat:now,nbf:now,exp:now+240};
const enc=v=>Buffer.from(JSON.stringify(v)).toString('base64url');
const req=(p=payload,h=header)=>new Request('https://worker.example/api/channels',{headers:{Authorization:`Bearer ${enc(h)}.${enc(p)}.AA`}});
const expect=async(r,code)=>assert.rejects(verifyStudio(r,env),e=>studioAuthReason(e)===code);
test('diagnostics identify missing and malformed tokens',async()=>{await expect(new Request('https://worker.example'),'missing_authorization');await expect(new Request('https://worker.example',{headers:{Authorization:'Bearer test'}}),'invalid_jwt_format');});
test('diagnostics identify claims and lifetime without disclosing values',async()=>{for(const [k,v,code] of [['aud','private-value','audience_mismatch'],['iss','wrong','issuer_mismatch'],['installation_key','wrong','installation_mismatch'],['token_use','wrong','invalid_token_use'],['sid','wrong','invalid_sid_claim'],['exp',now-1,'token_expired'],['exp',now+301,'invalid_token_lifetime']])await expect(req({...payload,[k]:v}),code);await expect(req(payload,{...header,typ:'JWT'}),'invalid_token_header_type');});
test('diagnostics identify JWKS failure and do not echo upstream errors',async()=>{const original=globalThis.fetch;try{globalThis.fetch=async()=>{throw Error('private-value');};await expect(req(),'jwks_fetch_failed');globalThis.fetch=async()=>new Response(null,{status:403});await expect(req(),'jwks_http_error');globalThis.fetch=async()=>Response.json({keys:[]});await expect(req(),'signing_key_unavailable');}finally{globalThis.fetch=original;}});

test('JWKS redirects are rejected without following the destination',async()=>{const original=globalThis.fetch;let calls=0;try{globalThis.fetch=async(url,opts)=>{calls++;assert.equal(opts.redirect,'manual');assert.equal(url,'https://redirect-test.example/api/v1/app-runtime/.well-known/jwks.json');return new Response(null,{status:302,headers:{Location:'https://untrusted.example/keys'}});};const issuer='https://redirect-test.example';await assert.rejects(verifyStudio(req({...payload,iss:issuer}),{...env,SERMON_STUDIO_API_URL:issuer}),e=>studioAuthReason(e)==='jwks_redirect_rejected');assert.equal(calls,1);}finally{globalThis.fetch=original;}});
