const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
(async () => {
  let allowed = false, stopped = 0, requested, bridgeStopped = false;
  const device = {kind:'audioinput', deviceId:'mic-2', label:'USB microphone'};
  const devices = {
    async enumerateDevices() { return allowed ? [device, {kind:'videoinput',deviceId:'camera'}] : [{kind:'audioinput',deviceId:'',label:''}]; },
    async getUserMedia(c) {
      requested = c; allowed = true;
      const track = {stop(){stopped++;},getSettings(){return {deviceId:'mic-2'};}};
      return {getTracks:()=>[track],getAudioTracks:()=>[track]};
    }
  };
  const original = devices.getUserMedia;
  const window = {
    async sermonMicStart(){await devices.getUserMedia({audio:{echoCancellation:true}, video:false});return 'started';},
    async sermonMicStop(){bridgeStopped = true;return 'stopped';}
  };
  const ctx = vm.createContext({window,navigator:{mediaDevices:devices}});
  vm.runInContext(fs.readFileSync(path.join(__dirname,'../web/sermoMicrophoneInputs.js'),'utf8'),ctx);
  assert.deepEqual(JSON.parse(await window.sermonMicListInputs(false)), []);
  assert.deepEqual(JSON.parse(await window.sermonMicListInputs(true)), [{id:'mic-2',label:'USB microphone'}]);
  assert.equal(stopped,1);
  assert.equal(await window.sermonMicStartSelected('ws://test','token','mic-2'),'started');
  assert.equal(requested.audio.deviceId.exact,'mic-2');
  assert.equal(requested.audio.echoCancellation,true);
  assert.equal(devices.getUserMedia,original);
  window.sermonMicStart = async () => 'started';
  await assert.rejects(window.sermonMicStartSelected('ws://test','token','mic-2'),/did not use/);
  assert.equal(bridgeStopped,true);
  assert.equal(devices.getUserMedia,original);
  console.log('Microphone input bridge tests passed');
})().catch(e => { console.error(e); process.exitCode=1; });
