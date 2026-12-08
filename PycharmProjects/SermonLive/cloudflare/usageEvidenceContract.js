const POLICY='openai_standard_2026_12_03_v2';
export const CLASSIFICATION_POLICY='openai_direct_global_2026_12_06_v1';
export const APPROVED_TEXT_MODELS=Object.freeze(['gpt-6-luna','gpt-6.1-terra']);
export const APPROVED_AUDIO_MODEL='gpt-live-transcribe';
const MAX_BYTES=32768;
export const validProfileKey=v=>typeof v==='string'&&/^[A-Za-z0-9_.:-]{1,256}$/.test(v);
const utcMs=v=>typeof v==='string'&&/(?:Z|\+00:00)$/.test(v)?Date.parse(v):NaN;
// The capability endpoint is the only source of profile approval. Never infer
// it from a configured endpoint, local source hash, or observed provider data.
function profileFields(d,now){
 const checks={pricing_classification_supported:d.pricing_classification_supported===true,classification_policy_version:d.classification_policy_version===CLASSIFICATION_POLICY,pricing_profile_verified:typeof d.pricing_profile_verified==='boolean',physical_region_required_with_verified_profile:d.physical_region_required_with_verified_profile===false,translation_actual_standard_tier_required:d.translation_actual_standard_tier_required===true,translation_requested_service_tier:d.translation_requested_service_tier==='default',approved_text_models:Array.isArray(d.approved_text_models)&&d.approved_text_models.length===APPROVED_TEXT_MODELS.length&&APPROVED_TEXT_MODELS.every(m=>d.approved_text_models.includes(m)),approved_audio_model:d.approved_audio_model===APPROVED_AUDIO_MODEL,pricing_profile_required_for_financial_reservations:d.pricing_profile_required_for_financial_reservations===true,duration_audio_observed_tier_required:d.duration_audio_observed_tier_required===false,raw_provider_observations_preserved:d.raw_provider_observations_preserved===true,historical_events_chargeable:d.historical_events_chargeable===false};
 const compatible=Object.values(checks).every(Boolean);
 const verified=compatible&&d.pricing_profile_verified===true&&validProfileKey(d.pricing_profile_key)&&utcMs(d.pricing_profile_expires_at)>now;
 return {pricing_classification_supported:d.pricing_classification_supported===true,classification_compatible:compatible,classification_mismatches:Object.keys(checks).filter(k=>!checks[k]),classification_policy_version:compatible?CLASSIFICATION_POLICY:null,pricing_profile_verified:verified,pricing_profile_key:verified?d.pricing_profile_key:null,pricing_profile_expires_at:verified?d.pricing_profile_expires_at:null};
}
// Diagnostics omit the private binding key. It is not a public recording ID.
export function contractDiagnostics(result){const {pricing_profile_key,...safe}=result;return safe;}

// No financial actions, no new credential. Only the exact existing Studio origin.
async function readContract(env,path,fetcher){
 try{
  const base=new URL(env.SERMON_STUDIO_API_URL),installation=env.SERMON_STUDIO_INSTALLATION_KEY;
  if(base.protocol!=='https:'||base.username||base.password||!installation||!/^[-_A-Za-z0-9]+$/.test(installation)||!env.SERMO_USAGE_TOKEN)return {ready:false,reason:'configuration_missing'};
  const url=new URL(`/api/v1/app-runtime/${encodeURIComponent(installation)}/${path}`,base.origin);
  const response=await fetcher(url.toString(),{method:'GET',redirect:'manual',signal:AbortSignal.timeout(5000),headers:{Authorization:`Bearer ${env.SERMO_USAGE_TOKEN}`,Accept:'application/json'}});
  if(response.status!==200){await response.body?.cancel();return {ready:false,http_status:response.status,reason:'contract_unavailable'};}
  const reader=response.body?.getReader();if(!reader)return {ready:false,reason:'invalid_contract'};
  let length=0,text='';const decoder=new TextDecoder();
  for(;;){const {done,value}=await reader.read();if(done)break;length+=value.byteLength;if(length>MAX_BYTES){await reader.cancel();return {ready:false,reason:'oversized_contract'};}text+=decoder.decode(value,{stream:true});}
  const data=JSON.parse(text+decoder.decode());
  if(!data||typeof data!=='object'||Array.isArray(data))return {ready:false,reason:'invalid_contract',http_status:200};
  return {data,http_status:200};
 }catch{return {ready:false,reason:'contract_probe_failed'};}
}

export async function probeEvidenceContract(env,fetcher=fetch,now=Date.now()){
 const result=await readContract(env,'usage-evidence-contract',fetcher);if(!result.data)return result;
 const data=result.data;
 const ready=Array.isArray(data?.pricing_versions)&&data.pricing_versions.includes(POLICY)&&data.paged_evidence===true&&data.chargeable===false;
 return {ready,http_status:200,pricing_v2: Array.isArray(data?.pricing_versions)&&data.pricing_versions.includes(POLICY),paged_evidence:data?.paged_evidence===true,chargeable:data?.chargeable===false?false:null,financial_reservations_supported:typeof data?.financial_reservations_supported==='boolean'?data.financial_reservations_supported:null,...profileFields(data,now)};
}
// Diagnostics only: even a fully enabled Studio contract cannot turn on Sermo spending.
export async function probeSettlementContract(env,fetcher=fetch,now=Date.now()){
 const result=await readContract(env,'credits/settlement-contract',fetcher);
 if(!result.data)return {...result,financial_dispatch_enabled:false};
 const d=result.data;
 const checks={schema_version:d.schema_version===1,financial_reservations_supported:d.financial_reservations_supported===true,enabled:typeof d.enabled==='boolean',payment_mode:d.payment_mode==='sandbox',currency:d.currency==='usd',pricing_version:d.pricing_version===POLICY,money_decimal_places:d.money_decimal_places===12,lease_min_seconds:d.lease_min_seconds===30,lease_max_seconds:d.lease_max_seconds===900,max_reservation_usd:d.max_reservation_usd==='1000.000000000000',operation_authorization_required:d.operation_authorization_required===true,batch_operations_supported:d.batch_operations_supported===true,audio_extension_supported:d.audio_extension_supported===true,max_batch_operations:d.max_batch_operations===128,requires_final_provider_evidence:d.requires_final_provider_evidence===true,historical_events_chargeable:d.historical_events_chargeable===false,live_money_supported:d.live_money_supported===false};
 const compatible=Object.values(checks).every(Boolean);
 const profile=profileFields(d,now);
 return {ready:compatible&&d.enabled===true&&profile.pricing_profile_verified,compatible,http_status:200,studio_enabled:compatible?d.enabled:null,financial_dispatch_enabled:false,capability_mismatches:Object.keys(checks).filter(k=>!checks[k]),studio_reported_profile_verified:d.pricing_profile_verified===true,profile_key_shape_valid:validProfileKey(d.pricing_profile_key),profile_expiration_valid:Number.isFinite(utcMs(d.pricing_profile_expires_at)),profile_unexpired:utcMs(d.pricing_profile_expires_at)>now,...profile};
}
