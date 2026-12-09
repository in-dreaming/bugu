// Deterministic production browser controller tests, not physical audio proof.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import {readFile} from 'node:fs/promises';
import {stripTypeScriptTypes} from 'node:module';
const source=stripTypeScriptTypes(await readFile(new URL('../web/live.ts',import.meta.url),'utf8'),{mode:'strip'}).replace(/^import .*;\s*$/gm,'').replace('export class LivePlayer','class LivePlayer')+'\nglobalThis.LivePlayer=LivePlayer;';
function harness(fetch,{advanceAudio=false,delayEnded=false,clockStep=null,retainSources=true,bufferDelayAt=0,bufferDelay=.045,startDelayAt=0,startDelay=.045,renderDelay=0,wallClockBackward=false,quantizedAudio=false,protocol=false,closeGate=null,manualClock=false}={}){
 const contexts=[],messages=[],calls=[],snapshots=[];let request=0,current=null;
 let wall=0,nextInterval=1;const intervals=new Map();
 const interval=(fn,ms)=>{if(!advanceAudio&&!manualClock)return setInterval(fn,ms);const id=nextInterval++;intervals.set(id,{fn,ms,next:wall+ms});return id;};
 const clear=id=>{if(advanceAudio||manualClock)intervals.delete(id);else clearInterval(id);};
 const timeout=(fn,ms)=>{if(!advanceAudio)return setTimeout(fn,ms);queueMicrotask(()=>{
  wall+=ms;for(const c of contexts)if(c.state==='running'){c.advanceClock(clockStep??ms/1000);if(!delayEnded)for(const source of c.activeSources)if(!source.ended&&source.time!==undefined&&source.time+256/48000<=c.currentTime){source.ended=true;source.onended?.();}}
  for(const entry of intervals.values())if(wall>=entry.next){entry.next=wall+entry.ms;entry.fn();}fn();
 });};
 class AudioContext{
  constructor(){this.sampleRate=48000;this.currentTime=0;this.audioClock=0;if(quantizedAudio)Object.defineProperty(this,'currentTime',{get:()=>Math.floor(this.audioClock/(128/48000))*(128/48000),set:v=>{this.audioClock=v;}});this.state='suspended';this.sources=[];this.activeSources=new Set();this.created=0;this.buffers=0;this.peak=0;this.maxScheduledEndAhead=0;contexts.push(this);}
  advanceClock(seconds){if(quantizedAudio)this.audioClock+=seconds;else this.currentTime+=seconds;}
  async resume(){this.state='running';}
  async close(){if(closeGate)await closeGate.promise;this.state='closed';}
  createBuffer(channels,frames,rate){if(++this.buffers===bufferDelayAt)this.advanceClock(bufferDelay);return {channels,frames,rate,data:[new Float32Array(frames),new Float32Array(frames)],getChannelData(c){return this.data[c];}};}
  createBufferSource(){const c=this;const source={disconnect(){this.disconnected=true;this.disconnectedAt=c.currentTime;c.activeSources.delete(this);},stop(){this.stopped=true;},connect(){},start(time){if(c.created===startDelayAt){c.advanceClock(startDelay);wall+=startDelay*1000;}this.time=time;this.actualStart=Math.max(time,c.currentTime+renderDelay);c.maxScheduledEndAhead=Math.max(c.maxScheduledEndAhead,this.actualStart+256/48000-c.currentTime);}};if(retainSources)this.sources.push(source);this.created++;this.activeSources.add(source);this.peak=Math.max(this.peak,this.activeSources.size);return source;}
 }
 const context=vm.createContext({AudioContext,AbortController,TextDecoder,Uint8Array,DataView,Number,Error,JSON,Promise,Date:wallClockBackward?{now:()=>-wall,parse:Date.parse}:Date,performance:advanceAudio||manualClock?{now:()=>wall}:performance,setTimeout:timeout,setInterval:interval,clearInterval:clear,fetch:(...args)=>{
  calls.push(args);if(protocol)return fetch(...args);
  const [url,options={}]=args;
  if(url.endsWith('/live')){current={...JSON.parse(options.body),operationId:`operation-${request}`,sessionId:'x',cancelled:false};return Promise.resolve(json({operationId:current.operationId,instanceId:current.instanceId}));}
  if(url.endsWith('/cancel')){current.cancelled=true;return Promise.resolve(json({}));}
  if(!url.endsWith('/live-stream'))return Promise.resolve(json(terminal(current)));
  return fetch(...args);
 }});
 vm.runInContext(source,context);const player=new context.LivePlayer(m=>messages.push(m),identity=>snapshots.push(identity));const play=player.play.bind(player);
 player.play=(url,token,revision,binding)=>play(url==='/live'?'/api/sessions/x/live':url,token,revision,binding||{instanceId:'server-1',requestId:`request-${++request}`,artifactId:'artifact-1'});
 return {player,contexts,messages,calls,snapshots,advanceControl(ms){wall+=ms;for(const entry of [...intervals.values()])if(wall>=entry.next){entry.next=wall+entry.ms;entry.fn();}}};
}
function json(value){return {ok:true,status:200,json:async()=>value};}
function terminal(identity,extra={}){return {id:identity.operationId||'operation-1',kind:'initial-live',sessionId:identity.sessionId||'x',status:identity.cancelled?'cancelled':'succeeded',phase:identity.cancelled?'cancelled':'complete',receiptStatus:'persisted',cancellable:false,cancelRequested:Boolean(identity.cancelled),finishedAt:'2026-11-06T01:00:00Z',diagnostics:[],live:{schema:'bugu.sme.initial-live-operation/v1',requestId:identity.requestId||'request-1',instanceId:identity.instanceId||'server-1',revision:identity.expectedRevision??1,artifactId:'artifact-1',consumedAt:'2026-11-06T01:00:00Z',native:{nativeStarted:true,nativeClosed:true,cleanupComplete:true,processReaped:true,receiptValid:true,playbackSucceeded:true,reason:'stream_complete'}},admission:{activeOperationId:null,poisoned:false},...extra};}
function deferred(){let resolve,reject;const promise=new Promise((yes,no)=>{resolve=yes;reject=no;});return {promise,resolve,reject};}
const settle=()=>new Promise(resolve=>setTimeout(resolve,0));
function response(chunks){return {ok:true,headers:{get:()=> 'application/x-bugu-live-v1'},body:{getReader(){return {async read(){return chunks.length?{value:chunks.shift(),done:false}:{done:true};}};}}};}
function packet(payload,kind=1){const b=new Uint8Array(payload.length+5);b[0]=kind;new DataView(b.buffer).setUint32(1,payload.length,true);b.set(payload,5);return b;}
function pcm(){const result=new Uint8Array(2048),view=new DataView(result.buffer);for(let n=0;n<512;n++)view.setFloat32(n*4,n%2?.125:-.25,true);return result;}
test('live consumes fragmented PCM and drains scheduled tail before clean EOF',async()=>{
 const bytes=packet(pcm());const h=harness(async()=>response([bytes.slice(0,3),bytes.slice(3,2000),bytes.slice(2000),packet(new TextEncoder().encode(JSON.stringify({event:'closed',cleanup_complete:true,worker_joined:true,provider_live:0})),2)]),{advanceAudio:true});await h.player.play('/api/sessions/x/live','token',4);
 assert.equal(h.calls.length,3);assert.equal(h.calls[0][1].method,'POST');assert.equal(h.calls[1][0],'/api/operations/operation-1/live-stream');assert.equal(JSON.parse(h.calls[0][1].body).expectedRevision,4);
 const context=h.contexts[0],source=context.sources[0];assert.equal(source.buffer.rate,48000);assert.equal(source.buffer.frames,256);assert.equal(source.buffer.data[0][0],-.25);assert.equal(source.buffer.data[1][0],.125);assert.notEqual(source.stopped,true);assert.equal(source.disconnected,true);assert.ok(context.currentTime>=source.time+256/48000);assert.equal(context.state,'closed');assert.equal(h.player.active,false);assert.match(h.messages.at(-1),/256/);
});
test('repeated Play cannot spawn twice; Stop during fetch prevents late audio and closes context',async()=>{
 let complete;const h=harness(()=>new Promise(r=>complete=r));const first=h.player.play('/live','token',1);await settle();await h.player.play('/live','token',1);assert.equal(h.calls.length,2);h.player.stop();complete(response([packet(pcm())]));await first;assert.equal(h.contexts[0].sources.length,0);assert.equal(h.contexts[0].state,'closed');assert.equal(h.calls[1][1].signal.aborted,true);
});
test('protocol failures, oversized chunks and invalid samples fail closed',async()=>{
 const bad=pcm();new DataView(bad.buffer).setFloat32(0,NaN,true);
 for(const r of [{ok:false,status:409},response([new Uint8Array(65537)]),response([packet(bad)])]){
  const h=harness(async()=>r);await h.player.play('/live','token',1);assert.equal(h.player.active,false);assert.equal(h.contexts[0].state,'closed');assert.equal(h.contexts[0].sources.length,0);assert.ok(h.messages.length);
 }
});
test('suspended/background audio tears down stream instead of buffering indefinitely',async()=>{
 let complete;const h=harness(()=>new Promise(r=>complete=r));const first=h.player.play('/live','token',1);await new Promise(r=>setTimeout(r,0));const c=h.contexts[0];c.state='suspended';c.onstatechange();complete(response([packet(pcm())]));await first;assert.equal(h.player.active,false);assert.equal(c.sources.length,0);
});
test('old read completing after Stop cannot publish a stale native Start status',async()=>{
 let deliver;const h=harness(async()=>({ok:true,headers:{get:()=> 'application/x-bugu-live-v1'},body:{getReader:()=>({read:()=>new Promise(r=>deliver=r)})}}));
 const playing=h.player.play('/live','token',1);await new Promise(r=>setTimeout(r,0));h.player.stop();const before=h.messages.length;
 deliver({done:false,value:packet(new TextEncoder().encode(JSON.stringify({event:'start',terminal:'executed',frame:256})),2)});
 await playing;assert.ok(!h.messages.slice(before).some(m=>m.includes('实时初始状态已启动')));assert.equal(h.contexts[0].sources.length,0);assert.equal(h.player.active,false);
});

test('delayed ended tasks do not count already elapsed audio against the unchanged queue budget',async()=>{
 const h=harness(async()=>response([...Array.from({length:48},()=>packet(pcm())),closedEvent()]),{advanceAudio:true,delayEnded:true});
 await h.player.play('/live','token',1);
 assert.equal(h.player.submittedFrames,48*256);assert.match(h.messages.at(-1),/原生清理与进程回收已确认/);
 assert.ok(h.contexts[0].sources.every(s=>s.disconnected));
});
test('a late audio-clock jump still fails closed instead of discarding buffered music to catch up',async()=>{
 const h=harness(async()=>response([...Array.from({length:48},()=>packet(pcm())),closedEvent()]),{advanceAudio:true,delayEnded:true,clockStep:.5});
 await h.player.play('/live','token',1);
 assert.match(h.messages.at(-1),/实时音频中断/);assert.ok(h.player.submittedFrames<48*256);assert.equal(h.player.active,false);
 assert.ok(h.contexts[0].sources.every(s=>s.disconnected));
});

const closedEvent=()=>packet(new TextEncoder().encode(JSON.stringify({event:'closed',cleanup_complete:true,worker_joined:true,provider_live:0})),2);
test('120 seconds with all ended callbacks delayed retains at most 32 nodes and cleans on close',async()=>{
 const frames=48000*120, count=frames/256, audio=packet(pcm());
 const h=harness(async()=>response([...Array(count).fill(audio),closedEvent()]),{advanceAudio:true,delayEnded:true,retainSources:false});
 await h.player.play('/live','token',1);
 assert.equal(h.player.submittedFrames,frames);assert.equal(h.contexts[0].created,count);
 assert.ok(h.contexts[0].peak<=32);assert.equal(h.contexts[0].activeSources.size,0);
 assert.match(h.messages.at(-1),/原生清理与进程回收已确认/);assert.equal(h.player.active,false);
});
test('disconnect without native cleanup stays a failure with delayed ended callbacks',async()=>{
 const h=harness(async()=>response(Array.from({length:64},()=>packet(pcm()))),{advanceAudio:true,delayEnded:true});
 await h.player.play('/live','token',1);
 assert.match(h.messages.at(-1),/实时流中断/);assert.equal(h.contexts[0].activeSources.size,0);
 assert.equal(h.player.active,false);assert.ok(h.contexts[0].peak<=32);
});
test('read safety budget remains 64 KiB and malformed input cannot grow queue',async()=>{
 const h=harness(async()=>response([new Uint8Array(65537)]),{advanceAudio:true,delayEnded:true});
 await h.player.play('/live','token',1);assert.match(h.messages.at(-1),/超过上限/);
 assert.equal(h.contexts[0].created,0);assert.equal(h.contexts[0].activeSources.size,0);
});

test('a frozen running audio clock cannot keep buffering or falsely finish',async()=>{
 for(const chunks of [[packet(pcm()),closedEvent()],Array.from({length:48},()=>packet(pcm()))]){
  const h=harness(async()=>response(chunks),{advanceAudio:true,delayEnded:true,clockStep:0});
  await h.player.play('/live','token',1);
  assert.match(h.messages.at(-1),/超时/);assert.doesNotMatch(h.messages.at(-1),/实时流已结束/);
  assert.equal(h.player.active,false);assert.equal(h.contexts[0].activeSources.size,0);assert.ok(h.contexts[0].peak<=32);
 }
});
test('Stop during EOF tail drain cancels completion and stops remaining sources',async()=>{
 const h=harness(async()=>response([packet(pcm()),closedEvent()]));
 const playing=h.player.play('/live','token',1);await new Promise(r=>setTimeout(r,0));h.player.stop();await playing;
 assert.equal(h.player.active,false);assert.ok(h.contexts[0].sources.every(s=>s.stopped&&s.disconnected));
 assert.ok(!h.messages.some(m=>/实时流已结束/.test(m)));
});

test('capacity admission rejects before creating a 33rd source',async()=>{
 const held=Array.from({length:32},()=>({stop(){this.stopped=true;},disconnect(){this.disconnected=true;}}));
 let h;h=harness(async()=>{for(const s of held)h.player.sources.set(s,10);return response([packet(pcm())]);});
 await h.player.play('/live','token',1);
 assert.match(h.messages.at(-1),/队列已满/);assert.equal(h.contexts[0].created,0);
 assert.ok(held.every(s=>s.stopped&&s.disconnected));assert.equal(h.player.sources.size,0);
});
test('late old ended callback after Stop and a new Play cannot alter new queue or status',async()=>{
 let firstRead,secondRead,calls=0;
 const h=harness(async()=>({ok:true,headers:{get:()=> 'application/x-bugu-live-v1'},body:{getReader:()=>({read:()=>new Promise(resolve=>{if(calls++===0)firstRead=resolve;else secondRead=resolve;})})}}));
 const first=h.player.play('/live','token',1);await new Promise(r=>setTimeout(r,0));firstRead({done:false,value:packet(pcm())});await new Promise(r=>setTimeout(r,0));
 const old=h.contexts[0].sources[0],late=old.onended;h.player.stop();secondRead({done:true});await first;
 calls=0;const second=h.player.play('/live','token',1);await new Promise(r=>setTimeout(r,0));firstRead({done:false,value:packet(pcm())});await new Promise(r=>setTimeout(r,0));
 const before=h.messages.length,held=h.player.sources.size;late();assert.equal(h.messages.length,before);assert.equal(h.player.sources.size,held);assert.equal(h.player.active,true);
 h.player.stop();secondRead({done:true});await second;assert.equal(h.contexts[1].state,'closed');
});

test('allocation delay refreshes scheduling before start without reclaiming active audio',async()=>{
 const h=harness(async()=>response([...Array.from({length:48},()=>packet(pcm())),closedEvent()]),{advanceAudio:true,delayEnded:true,bufferDelayAt:2});
 await h.player.play('/live','token',1);
 assert.equal(h.player.submittedFrames,48*256);assert.match(h.messages.at(-1),/原生清理与进程回收已确认/);
 assert.ok(h.contexts[0].sources.every(s=>s.actualStart===s.time));
});
test('a preemption crossing source start fails closed before any estimated-end reclamation',async()=>{
 const h=harness(async()=>response([...Array.from({length:48},()=>packet(pcm())),closedEvent()]),{advanceAudio:true,delayEnded:true,startDelayAt:2});
 await h.player.play('/live','token',1);
 assert.match(h.messages.at(-1),/调度延迟/);assert.equal(h.player.submittedFrames,256);
 assert.equal(h.contexts[0].activeSources.size,0);assert.equal(h.player.active,false);
});

test('insufficient render-quantum lead after start is rejected even before requested time passes',async()=>{
 const h=harness(async()=>response([...Array.from({length:48},()=>packet(pcm())),closedEvent()]),{advanceAudio:true,delayEnded:true,bufferDelayAt:2,startDelayAt:2,startDelay:.004,renderDelay:128/48000});
 await h.player.play('/live','token',1);
 const second=h.contexts[0].sources[1];assert.ok(second.actualStart>second.time);
 assert.match(h.messages.at(-1),/调度延迟/);assert.equal(h.player.submittedFrames,256);assert.equal(h.contexts[0].activeSources.size,0);
});

test('one-quantum deferred control messages with sufficient lead never reclaim an active source',async()=>{
 const h=harness(async()=>response([...Array.from({length:48},()=>packet(pcm())),closedEvent()]),{advanceAudio:true,delayEnded:true,bufferDelayAt:2,startDelayAt:2,startDelay:.002,renderDelay:128/48000});
 await h.player.play('/live','token',1);
 assert.equal(h.player.submittedFrames,48*256);assert.match(h.messages.at(-1),/原生清理与进程回收已确认/);
 for(const s of h.contexts[0].sources){assert.equal(s.actualStart,s.time);assert.notEqual(s.stopped,true);assert.ok(s.disconnectedAt>=s.actualStart+256/48000);}
});

test('wall-clock rollback cannot defeat the monotonic frozen-tail timeout',async()=>{
 const h=harness(async()=>response([packet(pcm()),closedEvent()]),{advanceAudio:true,delayEnded:true,clockStep:0,wallClockBackward:true});
 await h.player.play('/live','token',1);assert.match(h.messages.at(-1),/尾部播放超时/);
 assert.equal(h.player.active,false);assert.equal(h.contexts[0].activeSources.size,0);
});

test('quantized clock crossing one boundary during a tiny start turn retains a full quantum plus margin',async()=>{
 const q=128/48000;let h;
 h=harness(async()=>{const r=response([packet(pcm()),closedEvent()]);const reader=r.body.getReader();let first=true;return {...r,body:{getReader:()=>({async read(){if(first){first=false;h.contexts[0].advanceClock(13*q-1e-7);}return reader.read();}})}};},{advanceAudio:true,delayEnded:true,quantizedAudio:true,startDelayAt:1,startDelay:1e-6,renderDelay:q});
 await h.player.play('/live','token',1);
 const c=h.contexts[0],s=c.sources[0];
 assert.equal(h.player.submittedFrames,256);assert.match(h.messages.at(-1),/原生清理与进程回收已确认/);
 assert.ok(Math.abs(s.time-(12*q+2*q+.001))<1e-10);assert.equal(s.actualStart,s.time);
 assert.notEqual(s.stopped,true);assert.ok(s.disconnectedAt>=s.actualStart+256/48000);
 assert.ok(c.peak<=32);assert.ok(c.maxScheduledEndAhead<=.12+256/48000+1e-9);
});
test('multiple quantized boundaries and genuine past starts still fail closed',async()=>{
 const q=128/48000;
 for(const delay of [q+1e-6,3*q+1e-6,.06]){
  let h;h=harness(async()=>{const r=response([packet(pcm()),closedEvent()]);const reader=r.body.getReader();let first=true;return {...r,body:{getReader:()=>({async read(){if(first){first=false;h.contexts[0].advanceClock(13*q-1e-7);}return reader.read();}})}};},{advanceAudio:true,delayEnded:true,quantizedAudio:true,startDelayAt:1,startDelay:delay,renderDelay:q});
  await h.player.play('/live','token',1);
  assert.match(h.messages.at(-1),/调度延迟/);assert.equal(h.player.submittedFrames,0);
  assert.equal(h.contexts[0].activeSources.size,0);assert.ok(h.contexts[0].sources.every(s=>s.stopped&&s.disconnected));
 }
});
test('120 second quantized AudioContext model preserves node and scheduled-tail bounds',async()=>{
 const frames=48000*120,count=frames/256,audio=packet(pcm());
 const h=harness(async()=>response([...Array(count).fill(audio),closedEvent()]),{advanceAudio:true,delayEnded:true,retainSources:false,quantizedAudio:true,renderDelay:128/48000});
 await h.player.play('/live','token',1);
 assert.equal(h.player.submittedFrames,frames);assert.equal(h.contexts[0].created,count);
 assert.ok(h.contexts[0].peak<=32);assert.ok(h.contexts[0].maxScheduledEndAhead<=.12+256/48000+1e-9);
 assert.equal(h.contexts[0].activeSources.size,0);assert.match(h.messages.at(-1),/原生清理与进程回收已确认/);
});

test('decode delay is checked against the last confirmed end before applying minimum lead',async()=>{
 for(const delay of [.049,.051,.056]){
  let h;h=harness(async()=>{const r=response([packet(pcm()),packet(pcm()),closedEvent()]);const reader=r.body.getReader();let reads=0;return {...r,body:{getReader:()=>({async read(){if(++reads===2){const c=h.contexts[0];c.advanceClock(c.sources[0].time+256/48000-c.currentTime);}return reader.read();}})}};},{advanceAudio:true,delayEnded:true,bufferDelayAt:2,bufferDelay:delay});
  await h.player.play('/live','token',1);
  if(delay<.05){assert.equal(h.player.submittedFrames,512);assert.match(h.messages.at(-1),/原生清理与进程回收已确认/);}
  else{assert.equal(h.player.submittedFrames,256);assert.match(h.messages.at(-1),/实时音频中断/);assert.equal(h.contexts[0].created,1);}
  assert.equal(h.contexts[0].activeSources.size,0);assert.equal(h.player.active,false);
 }
});

// Lifecycle tests below exercise production ownership, not merely PCM decoding.
test('Stop before admission response keeps request alive and owner busy, then cancels without any stream GET',async()=>{
 const admission=deferred(),closed=deferred();
 const h=harness((url,options)=>url.endsWith('/live')?admission.promise:url.endsWith('/cancel')?json({}):closed.promise,{protocol:true});
 const playing=h.player.play('/live','token',1);await settle();h.player.stop();h.player.stop();
 assert.equal(h.player.active,true);assert.equal(h.contexts[0].state,'closed');assert.equal(h.calls[0][1].signal.aborted,false);
 await h.player.play('/live','token',1);assert.equal(h.calls.length,1);
 admission.resolve(json({operationId:'operation-1',instanceId:'server-1'}));await settle();
 assert.equal(h.calls.filter(([u])=>u.endsWith('/cancel')).length,1);assert.equal(h.calls.filter(([u])=>u.endsWith('/live-stream')).length,0);
 assert.equal(h.player.active,true);closed.resolve(json(terminal({cancelled:true},{live:{...terminal({}).live,consumedAt:null,native:null}})));await playing;
 assert.equal(h.player.active,false);assert.match(h.messages.at(-1),/原生音频未启动，预约已释放/);assert.equal(h.snapshots.at(-1),null);
});
test('unknown admission can recover only exact identity and cancellation, never audio; old instance cannot resend',async()=>{
 let recovered=false;
 const h=harness((url)=>{
  if(url.endsWith('/live')){if(!recovered)throw new Error('lost admission response');return json({operationId:'operation-1',instanceId:'server-1'});}
  if(url.endsWith('/cancel'))return json({});
  if(url.endsWith('/live-stream'))throw new Error('FORBIDDEN automatic stream');
  return json(terminal({cancelled:true},{live:{...terminal({}).live,consumedAt:null,native:null}}));
 },{protocol:true});
 await h.player.play('/live','token',1);assert.equal(h.player.active,true);assert.equal(h.player.canRecheck,true);assert.equal(h.contexts[0].state,'closed');
 const identity=h.player.identity;await h.player.recheck('different-server');assert.equal(h.calls.length,1);assert.deepEqual(h.player.identity,identity);
 recovered=true;await h.player.recheck('server-1');assert.equal(h.player.active,false);
 const admissions=h.calls.filter(([u])=>u.endsWith('/live'));assert.equal(admissions.length,2);assert.equal(admissions[0][1].body,admissions[1][1].body);
 assert.equal(h.calls.filter(([u])=>u.endsWith('/live-stream')).length,0);
});
test('EOF and native closed event cannot release a pending receipt, while recheck releases only exact healthy terminal',async()=>{
 let receiptFailed=true;
 const h=harness(url=>url.endsWith('/live')?json({operationId:'operation-1',instanceId:'server-1'}):url.endsWith('/live-stream')?response([packet(pcm()),closedEvent()]):url.endsWith('/cancel')?json({}):json(terminal({},{receiptStatus:receiptFailed?'failed':'persisted'})),{protocol:true,advanceAudio:true});
 await h.player.play('/live','token',1);assert.equal(h.player.active,true);assert.equal(h.contexts[0].state,'closed');assert.match(h.messages.at(-1),/持久化失败/);
 const count=h.calls.length;await h.player.play('/live','token',1);assert.equal(h.calls.length,count);
 receiptFailed=false;await h.player.recheck('server-1');assert.equal(h.player.active,false);assert.equal(h.calls.filter(([u])=>u.endsWith('/live-stream')).length,1);
});
test('wrong identity, poisoned gate, absent reap or invalid native receipt remain locked and preserve identity',async()=>{
 const mutations=[r=>{r.id='other';},r=>{r.live.requestId='other';},r=>{r.live.instanceId='new-server';},r=>{r.live.revision=2;},r=>{r.live.artifactId='other';},r=>{r.sessionId='other';},r=>{r.admission.poisoned=true;},r=>{r.admission.activeOperationId=r.id;},r=>{delete r.admission.activeOperationId;},r=>{r.live.native.processReaped=false;},r=>{r.live.native.receiptValid=false;}];
 for(const mutate of mutations){
  const receipt=terminal({});mutate(receipt);
  const h=harness(url=>url.endsWith('/live')?json({operationId:'operation-1',instanceId:'server-1'}):url.endsWith('/live-stream')?response([closedEvent()]):json(receipt),{protocol:true});
  await h.player.play('/live','token',1);assert.equal(h.player.active,true);assert.equal(h.player.identity.operationId,'operation-1');assert.equal(h.player.canRecheck,true);assert.equal(h.contexts[0].state,'closed');
 }
});
test('context close and durable server closure are independent obligations',async()=>{
 const closeGate=deferred(),receipt=deferred();
 const h=harness(url=>url.endsWith('/live')?json({operationId:'operation-1',instanceId:'server-1'}):url.endsWith('/live-stream')?response([closedEvent()]):url.endsWith('/cancel')?json({}):receipt.promise,{protocol:true,closeGate});
 const playing=h.player.play('/live','token',1);await settle();h.player.stop();receipt.resolve(json(terminal({cancelled:true})));await settle();
 assert.equal(h.player.active,true);assert.equal(h.contexts[0].state,'running');closeGate.resolve();await playing;await settle();assert.equal(h.player.active,false);
});
test('restored owners never construct AudioContext or stream, including terminal native-free expiry',async()=>{
 const identity={schema:'bugu.sme.browser-live-owner/v1',sessionId:'x',revision:1,artifactId:'artifact-1',instanceId:'server-1',requestId:'request-1',operationId:'operation-1',streamIssued:false};
 const h=harness(()=>json(terminal({},{status:'failed',phase:'failed',live:{...terminal({}).live,consumedAt:null,native:null}})),{protocol:true});
 assert.equal(h.player.restore(identity,'token'),true);assert.equal(h.player.active,true);assert.equal(h.calls.length,0);assert.equal(h.contexts.length,0);
 await h.player.recheck('server-1');assert.equal(h.player.active,false);assert.equal(h.calls.length,1);assert.equal(h.calls[0][0],'/api/operations/operation-1');assert.equal(h.contexts.length,0);
});

test('45s admission and JSON-body deadlines abort only timed-out transport, late responses only cancel',async()=>{
 for(const body of [false,true]){
  const delayed=deferred();
  const h=harness(url=>url.endsWith('/live')?body?{ok:true,json:()=>delayed.promise}:delayed.promise:url.endsWith('/cancel')?json({}):json(terminal({cancelled:true},{live:{...terminal({}).live,native:null,consumedAt:null}})),{protocol:true,manualClock:true});
  const playing=h.player.play('/live','token',1);await settle();h.advanceControl(45001);await playing;
  assert.equal(h.player.active,true);assert.equal(h.player.canRecheck,true);assert.equal(h.player.identity.operationId,null);assert.equal(h.calls[0][1].signal.aborted,true);assert.equal(h.contexts[0].state,'closed');
  assert.match(h.messages.at(-1),/超时/);
  const admitted={operationId:'operation-1',instanceId:'server-1'};delayed.resolve(body?admitted:json(admitted));await settle();await settle();
  assert.equal(h.player.active,false);assert.equal(h.calls.filter(([url])=>url.endsWith('/live-stream')).length,0);assert.equal(h.calls.filter(([url])=>url.endsWith('/cancel')).length,1);
 }
});
test('timed-out admission can reconcile same ID while original response remains pending, without replay',async()=>{
 const lost=deferred();let admissionCount=0;
 const h=harness(url=>url.endsWith('/live')?(++admissionCount===1?lost.promise:json({operationId:'operation-1',instanceId:'server-1'})):url.endsWith('/cancel')?json({}):json(terminal({cancelled:true},{live:{...terminal({}).live,native:null,consumedAt:null}})),{protocol:true,manualClock:true});
 const playing=h.player.play('/live','token',1);await settle();h.advanceControl(45001);await playing;await h.player.recheck('server-1');
 assert.equal(h.player.active,false);assert.equal(h.calls.filter(([url])=>url.endsWith('/live-stream')).length,0);
 const admissions=h.calls.filter(([url])=>url.endsWith('/live'));assert.equal(admissions.length,2);assert.equal(admissions[0][1].body,admissions[1][1].body);
 const count=h.calls.length;lost.resolve(json({operationId:'operation-1',instanceId:'server-1'}));await settle();assert.equal(h.calls.length,count);assert.equal(h.player.active,false);
});
test('hung operation headers or JSON body become unknown and allow read-only recheck; stale reply cannot unlock',async()=>{
 for(const body of [false,true]){
  const lost=deferred();let queries=0;
  const h=harness(url=>url.endsWith('/live')?json({operationId:'operation-1',instanceId:'server-1'}):url.endsWith('/live-stream')?response([closedEvent()]):++queries===1?(body?{ok:true,json:()=>lost.promise}:lost.promise):json(terminal({})),{protocol:true,manualClock:true});
  const playing=h.player.play('/live','token',1);await settle();h.advanceControl(45001);await playing;
  assert.equal(h.player.active,true);assert.equal(h.player.canRecheck,true);await h.player.recheck('server-1');assert.equal(h.player.active,false);
  const count=h.calls.length;lost.resolve(body?terminal({}):json(terminal({})));await settle();assert.equal(h.calls.length,count);assert.equal(h.player.active,false);assert.equal(h.calls.filter(([url])=>url.endsWith('/live-stream')).length,1);
 }
});
test('hung cancellation expires its observer and explicit Stop can retry the same owner',async()=>{
 const lost=deferred();let recovered=false,cancelCount=0;
 const h=harness(url=>url.endsWith('/live')?json({operationId:'operation-1',instanceId:'server-1'}):url.endsWith('/live-stream')?Promise.reject(new Error('stream lost')):url.endsWith('/cancel')?(++cancelCount===1?lost.promise:json({})):recovered?json(terminal({cancelled:true})):Promise.reject(new Error('status unavailable')),{protocol:true,manualClock:true});
 await h.player.play('/live','token',1);h.player.stop();assert.equal(h.player.canStop,false);h.advanceControl(45001);await settle();assert.equal(h.player.canStop,true);
 recovered=true;h.player.stop();await settle();assert.equal(h.player.active,false);assert.equal(cancelCount,2);assert.equal(h.calls.filter(([url])=>url.endsWith('/live-stream')).length,1);
 lost.resolve(json({}));await settle();assert.equal(h.player.active,false);
});
