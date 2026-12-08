const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const source = fs.readFileSync(path.join(__dirname,'../web/microphoneBridge.js'),'utf8');
(async () => {
  const storage = new Map();
  const calls = [];
  let live = false, failure = null, stopped = 0;
  const track = {readyState:'live', enabled:true, stop(){live=false;stopped++}};
  const microphones = [
    {kind:'audioinput',deviceId:'default',label:'Default - Built-in'},
    {kind:'audioinput',deviceId:'mic1',label:'Built-in microphone'},
    {kind:'audioinput',deviceId:'mic2',label:'USB microphone'},
    {kind:'audiooutput',deviceId:'speaker',label:'Speaker'}
  ];
  const media = {
    async getUserMedia(c) {calls.push(['permission',c]); if(failure)throw failure; live=true; return {getAudioTracks:()=>[track],getTracks:()=>[track]};},
    async enumerateDevices(){calls.push(['enumerate',live]);return microphones;}
  };
  const window = {localStorage:{getItem:k=>storage.get(k),setItem:(k,v)=>storage.set(k,v)}};
  const original = media.getUserMedia;
  vm.runInNewContext(source,{window,navigator:{mediaDevices:media},console});
  const list=async (grant=true)=>JSON.parse(await window.sermonMicRequestInputsV2(grant));
  let result=await list();
  assert.equal(result.ok,true); assert.equal(result.granted,true);
  assert.deepEqual(result.devices.map(d=>d.label),['Default - Built-in','Built-in microphone','USB microphone']);
  assert.equal(calls[0][0],'permission');assert.equal(calls[0][1].audio.autoGainControl,true);
  assert.deepEqual(calls[1],['enumerate',true]); assert.equal(stopped,1);assert.equal(live,false);
  window.sermonMicSelectInput('mic2');assert.equal(window.sermonMicSelectedInput(),'mic2');
  assert.equal((await list()).selected,'mic2');
  assert.equal(storage.get('sermon_live_microphone_device'),'mic2');
  // Stop at the native capture request; no backend or WebSocket is needed.
  failure = Object.assign(new Error('test capture stop'),{name:'NotAllowedError'});
  await assert.rejects(window.sermonMicStart('ws://unused','unused','mic2'),/test capture stop/);
  assert.equal(calls.at(-1)[1].audio.deviceId.exact,'mic2');
  assert.equal(calls.at(-1)[1].audio.noiseSuppression,true);
  await assert.rejects(window.sermonMicStart('ws://unused','unused',''),/test capture stop/);
  assert.equal(calls.at(-1)[1].audio.deviceId,undefined);
  assert.equal(window.sermonMicSelectedInput(),'');
  assert.equal((await list()).error,'NotAllowedError: test capture stop');
  failure=null; window.sermonMicSelectInput('removed'); assert.equal((await list()).selected,'');
  assert.equal(window.sermonMicSelectedInput(),'');
  assert.equal(media.getUserMedia,original);
  console.log('PASS: native permission request, multiple microphone labels, stream release, saved selection, exact live capture constraints, default reset, denied permission, stale device, no browser API monkey-patch');
})().catch(e=>{console.error(e);process.exitCode=1});
