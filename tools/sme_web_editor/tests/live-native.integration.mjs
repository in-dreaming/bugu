// Explicit real-tool test. launch JSON pins all native tools and a V1 project.
// Never runs as a mock unit test and never uses saved output.wav as live audio.
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import {randomUUID} from 'node:crypto';
import {startServer} from '../server.ts';
import {sha256} from '../safety.ts';
const config=JSON.parse(await fs.readFile(process.argv[2],'utf8'));
assert.ok(config.executables.initialLive,'Real initialLive ELF pin required');
const running=await startServer({...config,port:0});
const headers={'Origin':running.origin,'X-Bugu-Token':running.token,'Content-Type':'application/json'};
async function request(url,body){const r=await fetch(running.origin+url,{method:body?'POST':'GET',headers,...(body?{body:JSON.stringify(body)}:{})});return {status:r.status,body:await r.json()};}
async function operation(url,body){const sent=await request(url,{...body,requestId:randomUUID()});assert.equal(sent.status,202,JSON.stringify(sent));const end=Date.now()+300000;while(Date.now()<end){const {body}=await request(`/api/operations/${sent.body.operationId}`);if(body.status!=='running'){assert.equal(body.status,'succeeded',JSON.stringify(body));return body;}await new Promise(r=>setTimeout(r,50));}throw new Error('Operation timeout');}
const report={schema:'bugu.web-initial-live-integration/v2',checks:[],runs:[]};
const instanceId=(await request('/api/recovery')).body.instanceId;
const liveBody=(session,patch={})=>({requestId:randomUUID(),instanceId,expectedRevision:session.revision,...patch});
async function liveTerminal(id){const end=Date.now()+40000;while(Date.now()<end){const {body}=await request('/api/operations/'+id);if(body.status!=='running')return body;await new Promise(r=>setTimeout(r,25));}throw Error('Live final receipt timeout');}
function healthy(done){assert.equal(done.receiptStatus,'persisted',JSON.stringify(done));assert.deepEqual(done.admission,{activeOperationId:null,poisoned:false});assert.equal(done.session.locked,false);}
try{
 const opened=await operation('/api/sessions',{projectId:config.projects[0].id});let session=opened.session;assert.equal(session.draft.schema,'bugu.sme.web-draft/v1');
 const missing=await request(`/api/sessions/${session.id}/live`,liveBody(session));assert.equal(missing.body.error.code,'live_build_required');report.checks.push('saved-current-build-required');
 const built=await operation(`/api/sessions/${session.id}/build`,{expectedRevision:session.revision});session=built.session;
 const stale=await request(`/api/sessions/${session.id}/live`,liveBody(session,{expectedRevision:session.revision+1}));assert.equal(stale.body.error.code,'stale_revision');report.checks.push('stale-revision-rejected');

 // Admission only: neither cancellation nor expiry may create a native receipt,
 // copy a bundle, or spawn playback. An exact retry remains a lookup forever.
 for(const disposition of ['cancel','expire']){
  const body=liveBody(session),admitted=await request(`/api/sessions/${session.id}/live`,body);assert.equal(admitted.status,202);const id=admitted.body.operationId;assert.equal(admitted.body.instanceId,instanceId);
  assert.deepEqual((await request(`/api/sessions/${session.id}/live`,body)).body,admitted.body);
  if(disposition==='cancel')assert.equal((await request(`/api/operations/${id}/cancel`,{})).status,200);
  const done=await liveTerminal(id);healthy(done);assert.equal(done.status,disposition==='cancel'?'cancelled':'failed');assert.equal(done.live.native,null);assert.equal(done.live.consumedAt,null);
  if(disposition==='expire')assert.ok(done.diagnostics.some(d=>d.code==='live_admission_expired'));
  const files=await fs.readdir(path.join(config.workRoot,'operations',id));assert.ok(!files.includes('live-receipt.json'));assert.ok(!files.includes('bundle'));assert.ok(!files.includes('native.stderr.log'));
  assert.deepEqual((await request(`/api/sessions/${session.id}/live`,body)).body,admitted.body);assert.equal((await request(`/api/operations/${id}/live-stream`)).status,409);
  report.checks.push('native-free-admission-'+disposition);
 }
 const renderDir=path.join(config.workRoot,'operations',built.id,'render');
 const offlineReport=JSON.parse(await fs.readFile(path.join(renderDir,'report.json'),'utf8'));
 const wav=await fs.readFile(path.join(renderDir,'output.wav'));let waveData=null;
 assert.equal(wav.toString('ascii',0,4),'RIFF');assert.equal(wav.toString('ascii',8,12),'WAVE');
 for(let at=12;at+8<=wav.length;){const size=wav.readUInt32LE(at+4),kind=wav.toString('ascii',at,at+4);assert.ok(at+8+size<=wav.length);if(kind==='fmt '){assert.equal(wav.readUInt16LE(at+8),1);assert.equal(wav.readUInt16LE(at+10),2);assert.equal(wav.readUInt32LE(at+12),48000);assert.equal(wav.readUInt16LE(at+22),16);}if(kind==='data')waveData=wav.subarray(at+8,at+8+size);at+=8+size+(size%2);}
 assert.ok(waveData);const offlineStart=offlineReport.stages[0].entry_frame;
 for(let iteration=0;iteration<2;iteration++){
  const body=liveBody(session),admitted=await request(`/api/sessions/${session.id}/live`,body);assert.equal(admitted.status,202,JSON.stringify(admitted));const id=admitted.body.operationId;assert.equal(admitted.body.instanceId,instanceId);
  const abort=new AbortController();const response=await fetch(`${running.origin}/api/operations/${id}/live-stream`,{headers:{'X-Bugu-Token':running.token},signal:abort.signal});assert.equal(response.status,200,response.status===200?undefined:await response.text());assert.equal(response.headers.get('Content-Type'),'application/x-bugu-live-v1');
  assert.equal((await request(`/api/operations/${id}/live-stream`)).status,409);assert.deepEqual((await request(`/api/sessions/${session.id}/live`,body)).body,admitted.body);
  const reader=response.body.getReader();let partial=Buffer.alloc(0),pcm=[],pcmBytes=0,events=[];
  function consume(chunk){partial=Buffer.concat([partial,chunk]);let offset=0;while(partial.length-offset>=5){const kind=partial[offset],size=partial.readUInt32LE(offset+1);assert.ok(size<=8192);if(partial.length-offset<5+size)break;const payload=partial.subarray(offset+5,offset+5+size);offset+=5+size;if(kind===1){pcm.push(Buffer.from(payload));pcmBytes+=payload.length;}else{assert.equal(kind,2);events.push(JSON.parse(payload.toString()));}}partial=Buffer.from(partial.subarray(offset));}
  while(pcmBytes<48000*8){const row=await reader.read();assert.equal(row.done,false);consume(row.value);}
  const busy=await request(`/api/sessions/${session.id}/live`,liveBody(session));assert.equal(busy.body.error.code,'operation_busy');
  const disposition=iteration===0?'explicit-stop':'disconnect-only';
  if(iteration===0){
   // Exercise the cancel route without a transport abort. Drain its bounded
   // Stop/closed tail to EOF, rather than hiding a stuck stream by disconnecting.
   const cancel=await request(`/api/operations/${id}/cancel`,{});assert.equal(cancel.status,200);
   const drainTimer=setTimeout(()=>abort.abort('test_stop_drain_timeout'),40000);
   try{while(true){const row=await reader.read();if(row.done)break;consume(row.value);}}finally{clearTimeout(drainTimer);}
   assert.equal(abort.signal.aborted,false);assert.equal(partial.length,0);assert.ok(events.some(e=>e.event==='stop'&&e.terminal==='executed'));assert.ok(events.some(e=>e.event==='closed'&&e.cleanup_complete===true));
  }else{
   // A transport-only loss must close the native owner without any cancel POST.
   abort.abort();try{await reader.cancel();}catch{}
  }
  const done=await liveTerminal(id);healthy(done);assert.equal(done.id,id);assert.equal(done.sessionId,session.id);assert.equal(done.status,iteration===0?'cancelled':'succeeded',JSON.stringify(done));assert.equal(done.cancelRequested,iteration===0);assert.equal(done.live.requestId,body.requestId);assert.equal(done.live.instanceId,instanceId);assert.equal(done.live.revision,session.revision);assert.equal(done.live.artifactId,session.artifact.id);assert.equal(done.live.buildOperationId,built.id);assert.equal(done.live.native.nativeStarted,true);assert.equal(done.live.native.nativeClosed,true);assert.equal(done.live.native.cleanupComplete,true);assert.equal(done.live.native.processReaped,true);assert.equal(done.live.native.receiptValid,true);assert.equal(done.live.native.playbackSucceeded,true);assert.equal(done.live.native.reason,iteration===0?'cancelled':'browser_disconnected');assert.deepEqual(done.live.native.nativeErrors,[]);
  const persisted=JSON.parse(await fs.readFile(path.join(config.workRoot,'operations',id,'operation.json'),'utf8'));const {admission,...terminalView}=done;assert.deepEqual(persisted,terminalView);
  const liveInput=JSON.parse(await fs.readFile(path.join(config.workRoot,'operations',id,'live-input.json'),'utf8'));assert.equal(liveInput.bundleSha256,done.live.bundleSha256);
  assert.deepEqual((await request(`/api/sessions/${session.id}/live`,body)).body,admitted.body);assert.equal((await request(`/api/operations/${id}/live-stream`)).status,409);
  const deadline=Date.now()+35000;let recovery;do{recovery=(await request('/api/recovery')).body;if(!recovery.active)break;await new Promise(r=>setTimeout(r,25));}while(Date.now()<deadline);
  assert.equal(recovery.active,null);assert.deepEqual(recovery.warnings,[]);
  const data=Buffer.concat(pcm);let energy=0,nonzero=0;for(let i=0;i+4<=data.length;i+=4){const v=data.readFloatLE(i);assert.ok(Number.isFinite(v));energy+=v*v;if(Math.abs(v)>1e-6)nonzero++;}assert.ok(nonzero>100);assert.ok(events.some(e=>e.event==='start'&&e.terminal==='executed'));
  const nativeStart=events.find(e=>e.event==='start'&&e.terminal==='executed').frame;
  const comparedFrames=Math.min(data.length/8-nativeStart,32000)-1024;assert.ok(comparedFrames>1000);let maxQuantizationError=0;
  for(let frame=1024;frame<1024+comparedFrames;frame++)for(let channel=0;channel<2;channel++)maxQuantizationError=Math.max(maxQuantizationError,Math.abs(data.readFloatLE(((nativeStart+frame)*2+channel)*4)-waveData.readInt16LE(((offlineStart+frame)*2+channel)*2)/32768));
  assert.ok(maxQuantizationError<.00007,'Real callback PCM differs from independently executed offline initial state');
  const file=path.join(config.workRoot,`http-live-${iteration}.f32le`);await fs.writeFile(file,data,{flag:'wx'});report.runs.push({iteration,disposition,operationId:id,finalOperation:done,pcmBytes:data.length,nonzeroSamples:nonzero,rms:Math.sqrt(energy/(data.length/4)),pcmSha256:sha256(data),events,offlineReference:{comparedFrames,maxQuantizationError,scope:"separately executed engine render, allowing PCM16 quantization; not source decoder oracle"},concurrentStartRejected:true,cleanupObserved:true});
 }
 report.checks.push('real-http-callback-pcm','explicit-stop-drains-through-eof','disconnect-only-safe-close','repeat-after-persisted-released-close','single-consumption-no-replay','exact-final-receipt-binding','no-wav-used');
 await fs.writeFile(path.join(config.workRoot,'live-integration-report.json'),JSON.stringify(report,null,2)+'\n',{flag:'wx'});
 console.log(JSON.stringify(report,null,2));
}finally{await running.close();}
