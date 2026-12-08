import {test} from 'node:test';
import assert from 'node:assert/strict';
import {checkpointEvidence,purgeEvidence} from './shadowEvidence.js';
import {usagePayload,route} from './roomRouting.js';
const epoch='a'.repeat(32),manifest='shadow-evidence:manifest';
const meta=(count,final=false)=>({schema_version:1,pricing_policy_version:'openai_standard_2026_12_03_v2',epoch,count,final,chargeable:false});
function memory(){
 const map=new Map();return {map,async get(k){return structuredClone(map.get(k));},async put(k,v){for(const [key,value] of (typeof k==='string'?[[k,v]]:Object.entries(k)))map.set(key,structuredClone(value));},async list({prefix,limit}){return new Map([...map].filter(([k])=>k.startsWith(prefix)).slice(0,limit));},async delete(keys){for(const k of (Array.isArray(keys)?keys:[keys]))map.delete(k);}};
}
const entries=Array.from({length:1100},(_,i)=>({provider_request_id:`req_${i}`,region:'unknown',cache_write_30m_tokens:null,usage_complete:false}));
function reader(path){const q=new URL(path,'https://private.test').searchParams,offset=Number(q.get('offset')),end=Number(q.get('end'));return {epoch:q.get('epoch'),offset,end,entries:entries.slice(offset,end)};}
const retained=s=>[...s.map].filter(([k])=>k.startsWith('shadow-evidence:page:')).sort(([a],[b])=>a.localeCompare(b)).flatMap(([,v])=>v.entries);
test('private evidence survives checkpoint and final backlog without truncation',async()=>{
 const s=memory();await checkpointEvidence(s,meta(70),reader);assert.deepEqual(retained(s),entries.slice(0,70));
 let r=await checkpointEvidence(s,meta(1100,true),reader);assert.equal(r.defer,true);assert.equal(r.stored,582);
 r=await checkpointEvidence(s,meta(1100,true),reader);assert.equal(r.defer,true);
 r=await checkpointEvidence(s,meta(1100,true),reader);assert.equal(r.state,'retained_final');assert.equal(r.defer,false);
 assert.deepEqual(retained(s),entries);assert.equal(s.map.get(manifest).chargeable,false);assert.equal(s.map.get(manifest).transmitted,false);
 const count=s.map.size;await checkpointEvidence(s,meta(1100,true),()=>{throw Error('must not refetch');});assert.equal(s.map.size,count);
});
test('invalid page keeps previous checkpoint, resumes same cursor on retry',async()=>{
 const s=memory();await checkpointEvidence(s,meta(10),reader);
 const fail=await checkpointEvidence(s,meta(100,true),path=>({...reader(path),entries:[]}));assert.equal(fail.state,'review_required');assert.equal(s.map.get(manifest).stored,10);assert.equal(s.map.get(manifest).final,false);
 const result=await checkpointEvidence(s,meta(100,true),reader);assert.equal(result.state,'retained_final');assert.deepEqual(retained(s),entries.slice(0,100));
});
test('oversize page is rejected rather than clipped',async()=>{
 const s=memory();const result=await checkpointEvidence(s,meta(1,true),path=>({...reader(path),entries:[{provider_request_id:'x'.repeat(300000)}]}));assert.equal(result.state,'review_required');assert.equal(s.map.get(manifest).stored,0);assert.deepEqual(retained(s),[]);
});
test('epoch or count regression never mixes evidence',async()=>{
 const s=memory();await checkpointEvidence(s,meta(10),reader);
 for(const invalid of [{...meta(20),epoch:'b'.repeat(32)},meta(9)]){const r=await checkpointEvidence(s,invalid,()=>{throw Error('must not read');});assert.equal(r.state,'review_required');assert.deepEqual(retained(s),entries.slice(0,10));}
});
test('legacy runtime and public wire remain unchanged',async()=>{
 const s=memory();assert.equal((await checkpointEvidence(s,null,reader)).state,'unavailable');assert.equal(s.map.size,0);
 const p=usagePayload({channel_key:'x',status:'closed',shadow_evidence_checkpoint:meta(1,true),settlement_evidence:entries});assert.equal('settlement_evidence' in p,false);assert.equal('shadow_evidence_checkpoint' in p,false);
 assert.equal(route('GET','/internal/room-shadow-evidence'),null);
});
test('bounded cleanup deletes all private pages, preserves unrelated keys',async()=>{
 const s=memory();s.map.set('room',{status:'closed'});await checkpointEvidence(s,meta(10,true),reader);
 for(let i=0;i<40;i++)s.map.set(`shadow-evidence:page:fixture${i}`,{});
 assert.equal(await purgeEvidence(s),false);assert.equal(await purgeEvidence(s),true);assert.deepEqual([...s.map.keys()],['room']);
});
