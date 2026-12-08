import {test} from 'node:test';
import assert from 'node:assert/strict';
import {probeEvidenceContract,probeSettlementContract,contractDiagnostics} from './usageEvidenceContract.js';
const env={SERMON_STUDIO_API_URL:'https://studio.example',SERMON_STUDIO_INSTALLATION_KEY:'test-installation',SERMO_USAGE_TOKEN:'private-test'};
const supported={pricing_versions:['openai_standard_2026_12_03_v2'],paged_evidence:true,chargeable:false,financial_reservations_supported:false};
test('read only scoped probe requires every announced capability',async()=>{
 const result=await probeEvidenceContract(env,async(url,opts)=>{
  assert.equal(url,'https://studio.example/api/v1/app-runtime/test-installation/usage-evidence-contract');
  assert.equal(opts.method,'GET');assert.equal(opts.redirect,'manual');assert.equal(opts.headers.Authorization,'Bearer private-test');assert.equal(opts.body,undefined);
  return Response.json(supported);
 });
 assert.equal(result.ready,true);assert.equal(result.financial_reservations_supported,false);
 for(const body of [{...supported,chargeable:true},{...supported,paged_evidence:false},{...supported,pricing_versions:[]},{...supported,chargeable:null}])assert.equal((await probeEvidenceContract(env,async()=>Response.json(body))).ready,false);
});
test('errors and redirects cannot be readiness proof and no token logged',async()=>{
 for(const status of [302,401,403,404,503])assert.deepEqual(await probeEvidenceContract(env,async()=>new Response('private-test',{status})),{ready:false,http_status:status,reason:'contract_unavailable'});
 assert.equal((await probeEvidenceContract({...env,SERMON_STUDIO_API_URL:'http://studio.example'},async()=>{throw Error('must not fetch');})).ready,false);
 assert.equal((await probeEvidenceContract(env,async()=>new Response('a'.repeat(32769)))).reason,'oversized_contract');
});

const profile={pricing_classification_supported:true,classification_policy_version:'openai_direct_global_2026_12_06_v1',pricing_profile_verified:true,pricing_profile_key:'profile-fixture-1',pricing_profile_expires_at:'2099-12-06T16:30:00Z',physical_region_required_with_verified_profile:false,translation_actual_standard_tier_required:true,translation_requested_service_tier:'default',approved_text_models:['gpt-6-luna','gpt-6.1-terra'],approved_audio_model:'gpt-live-transcribe',pricing_profile_required_for_financial_reservations:true,duration_audio_observed_tier_required:false,raw_provider_observations_preserved:true,historical_events_chargeable:false};
const financial={schema_version:1,financial_reservations_supported:true,enabled:false,payment_mode:'sandbox',currency:'usd',pricing_version:'openai_standard_2026_12_03_v2',money_decimal_places:12,lease_min_seconds:30,lease_max_seconds:900,max_reservation_usd:'1000.000000000000',operation_authorization_required:true,batch_operations_supported:true,audio_extension_supported:true,max_batch_operations:128,requires_final_provider_evidence:true,historical_events_chargeable:false,live_money_supported:false};
test('financial contract is read only and cannot enable dispatch',async()=>{
 const result=await probeSettlementContract(env,async(url,opts)=>{
  assert.equal(url,'https://studio.example/api/v1/app-runtime/test-installation/credits/settlement-contract');assert.equal(opts.method,'GET');assert.equal(opts.headers.Authorization,'Bearer private-test');assert.equal(opts.body,undefined);
  return Response.json(financial);
 });assert.equal(result.ready,false);assert.equal(result.compatible,true);assert.equal(result.studio_enabled,false);assert.equal(result.financial_dispatch_enabled,false);assert.equal(result.pricing_profile_verified,false);
 const enabled=await probeSettlementContract(env,async()=>Response.json({...financial,...profile,enabled:true}));assert.equal(enabled.ready,true);assert.equal(enabled.financial_dispatch_enabled,false);
});
test('financial capability rejects unsupported mode, policy and requirements',async()=>{
 for(const body of [{...financial,...profile,enabled:true,payment_mode:'live'},{...financial,...profile,enabled:true,operation_authorization_required:false},{...financial,...profile,enabled:true,historical_events_chargeable:true},{...financial,...profile,enabled:true,pricing_version:'other'},{...financial,...profile,enabled:true,requires_final_provider_evidence:false}]){
  const result=await probeSettlementContract(env,async()=>Response.json(body));assert.equal(result.ready,false);assert.equal(result.financial_dispatch_enabled,false);
 }
 assert.equal((await probeSettlementContract(env,async()=>new Response('unavailable',{status:503}))).financial_dispatch_enabled,false);
});

test('approved profile is read-only, strict, and private in diagnostic output',async()=>{
 const evidence=await probeEvidenceContract(env,async()=>Response.json({...supported,...profile}));
 assert.equal(evidence.ready,true);assert.equal(evidence.pricing_profile_verified,true);assert.equal(evidence.classification_policy_version,profile.classification_policy_version);assert.equal(evidence.pricing_profile_key,profile.pricing_profile_key);assert.equal(evidence.chargeable,false);assert.equal(contractDiagnostics(evidence).pricing_profile_key,undefined);
 const settlement=await probeSettlementContract(env,async()=>Response.json({...financial,...profile}));assert.equal(settlement.pricing_profile_verified,true);assert.equal(settlement.ready,false);assert.equal(settlement.financial_dispatch_enabled,false);
});
test('old, unverified, expired, wrong-policy or weakened profile cannot permit financial operations',async()=>{
 const variants=[{}, {...profile,pricing_profile_verified:false},{...profile,pricing_profile_key:null},{...profile,pricing_profile_expires_at:'2000-01-01T00:00:00Z'},{...profile,classification_policy_version:'other'},{...profile,translation_actual_standard_tier_required:false},{...profile,approved_text_models:['gpt-6-luna','unsupported']},{...profile,raw_provider_observations_preserved:false}];
 for(const v of variants){const result=await probeSettlementContract(env,async()=>Response.json({...financial,enabled:true,...v}));assert.equal(result.ready,false);assert.equal(result.pricing_profile_verified,false);assert.equal(result.financial_dispatch_enabled,false);}
});
