// Private pilot evidence. Never added to Studio's terminal usage body.
const MANIFEST='shadow-evidence:manifest', PREFIX='shadow-evidence:page:';
const PAGE=64, MAX_PAGES=8, MAX_BYTES=256*1024;
const POLICY='openai_standard_2026_12_03_v2';
const integer=n=>Number.isSafeInteger(n)&&n>=0;
const valid=m=>m&&m.schema_version===1&&m.pricing_policy_version===POLICY&&typeof m.epoch==='string'&&/^[a-f0-9]{32}$/.test(m.epoch)&&integer(m.count)&&typeof m.final==='boolean'&&m.chargeable===false;
const pageKey=offset=>PREFIX+String(offset).padStart(16,'0');

export async function checkpointEvidence(storage, meta, readPage){
 // Older containers may not advertise evidence at all; retain existing aggregate compatibility.
 if(meta==null)return {state:'unavailable',defer:false};
 let m=await storage.get(MANIFEST);
 if(!valid(meta)|| (m&&(m.epoch!==meta.epoch||m.policy!==meta.pricing_policy_version||meta.count<m.target||(m.final&&(!meta.final||meta.count!==m.target))))){
  if(m)await storage.put(MANIFEST,{...m,final:false,state:'review_required',reason:'checkpoint_mismatch'});
  return {state:'review_required',defer:false,reason:'checkpoint_mismatch'};
 }
 m={...(m||{epoch:meta.epoch,policy:meta.pricing_policy_version,schema_version:1,stored:0}),target:meta.count,final:false,state:'partial',chargeable:false,financially_eligible:false,transmitted:false};
 delete m.reason;
 await storage.put(MANIFEST,m);
 try{
  for(let i=0;i<MAX_PAGES&&m.stored<meta.count;i++){
   const offset=m.stored,end=Math.min(offset+PAGE,meta.count);
   const p=await readPage(`/internal/room-shadow-evidence?epoch=${m.epoch}&offset=${offset}&end=${end}`);
   if(!p||p.epoch!==m.epoch||p.offset!==offset||p.end!==end||!Array.isArray(p.entries)||p.entries.length!==end-offset||p.entries.some(e=>!e||typeof e!=='object'||Array.isArray(e)))throw Error('invalid_page');
   if(new TextEncoder().encode(JSON.stringify(p)).byteLength>MAX_BYTES)throw Error('oversize_page');
   const next={...m,stored:end};
   // Atomic batch: cursor cannot advance without the whole, unmodified page.
   await storage.put({[pageKey(offset)]:p,[MANIFEST]:next});m=next;
  }
  m={...m,final:meta.final&&m.stored===meta.count,state:meta.final&&m.stored===meta.count?'retained_final':'partial'};
  await storage.put(MANIFEST,m);
  return {state:m.state,defer:meta.final&&m.stored<meta.count,stored:m.stored,target:m.target};
 }catch{
  // No truncation or fabricated measurements; existing aggregate delivery stays independent.
  m={...m,final:false,state:'review_required',reason:'page_unavailable'};
  await storage.put(MANIFEST,m);
  return {state:m.state,defer:false,stored:m.stored,target:m.target,reason:m.reason};
 }
}

export async function purgeEvidence(storage){
 if(!await storage.get(MANIFEST))return true;
 const pages=await storage.list({prefix:PREFIX,limit:32});
 if(pages.size)await storage.delete([...pages.keys()]);
 if(pages.size===32)return false;
 await storage.delete(MANIFEST);return true;
}
