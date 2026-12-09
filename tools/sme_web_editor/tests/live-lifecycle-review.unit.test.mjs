// Independent lifecycle regression review. Protocol/VM model only, no audio proof.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import {readFile} from 'node:fs/promises';
import {stripTypeScriptTypes} from 'node:module';

const source=stripTypeScriptTypes(await readFile(new URL('../web/live.ts',import.meta.url),'utf8'),{mode:'strip'})
  .replace(/^import .*;\s*$/gm,'').replace('export class LivePlayer','class LivePlayer')+'\nglobalThis.LivePlayer=LivePlayer;';
const identity={schema:'bugu.sme.browser-live-owner/v1',sessionId:'session',revision:1,artifactId:'artifact',instanceId:'instance',requestId:'request',operationId:'operation',streamIssued:true};
const binding={instanceId:identity.instanceId,requestId:identity.requestId,artifactId:identity.artifactId};
const json=value=>({ok:true,status:200,json:async()=>structuredClone(value)});
function receipt(overrides={}){
  return {id:'operation',kind:'initial-live',sessionId:'session',status:'cancelled',phase:'cancelled',receiptStatus:'persisted',cancellable:false,cancelRequested:true,
    finishedAt:'2026-11-06T00:00:00.000Z',admission:{activeOperationId:null,poisoned:false},
    live:{schema:'bugu.sme.initial-live-operation/v1',...binding,revision:1,native:{nativeStarted:true,nativeClosed:true,cleanupComplete:true,processReaped:true,playbackSucceeded:true,receiptValid:true}},...overrides};
}
function deferred(){let resolve;const promise=new Promise(r=>resolve=r);return {promise,resolve};}
const turn=()=>new Promise(resolve=>setImmediate(resolve));
function closedStream(){
  const body=new TextEncoder().encode(JSON.stringify({event:'closed',cleanup_complete:true,worker_joined:true,provider_live:0}));
  const packet=new Uint8Array(body.length+5);packet[0]=2;new DataView(packet.buffer).setUint32(1,body.length,true);packet.set(body,5);let read=false;
  return {ok:true,headers:{get:()=> 'application/x-bugu-live-v1'},body:{getReader:()=>({read:async()=>read?{done:true}:(read=true,{done:false,value:packet})})}};
}
function harness(fetch){
  const calls=[],messages=[],contexts=[],intervals=new Map();let now=0,timerId=0;
  class AudioContext{constructor(){this.sampleRate=48000;this.state='suspended';this.currentTime=0;contexts.push(this);}async resume(){this.state='running';}async close(){this.state='closed';}}
  const context=vm.createContext({AudioContext,AbortController,TextDecoder,Uint8Array,DataView,Number,Error,JSON,Promise,Date,performance:{now:()=>now},
    setTimeout:fn=>queueMicrotask(fn),setInterval:fn=>{const id=++timerId;intervals.set(id,fn);return id;},clearInterval:id=>intervals.delete(id),fetch:(...args)=>{calls.push(args);return fetch(...args);}});
  vm.runInContext(source,context);return {player:new context.LivePlayer(message=>messages.push(message)),calls,messages,contexts,advance:ms=>{now+=ms;for(const callback of [...intervals.values()])callback();}};
}
const cancels=h=>h.calls.filter(([url])=>url.endsWith('/cancel'));
const streams=h=>h.calls.filter(([url])=>url.endsWith('/live-stream'));

test('review: restored known operation offers explicit cancellation without consuming a stream',async()=>{
  const h=harness(async()=>json(receipt()));assert.equal(h.player.restore(identity,'token'),true);
  assert.equal(h.player.canStop,true,'recovered owner must retain a safe explicit cancellation action');h.player.stop();await turn();
  assert.equal(cancels(h).length,1,'explicit recovery must retain and resolve the stopped owner cancellation intent');
  assert.equal(streams(h).length,0);assert.equal(h.calls.some(([url])=>url.endsWith('/live')),false);assert.equal(h.player.active,false);
});

test('review: a failed cancel can be retried by explicit Stop of the exact known owner',async()=>{
  let recover=false;
  const h=harness(async url=>{
    if(url.endsWith('/live'))return json({operationId:'operation',instanceId:'instance'});
    if(url.endsWith('/live-stream'))throw Error('stream connection lost');
    if(!recover)throw Error('network unavailable');
    return json(receipt());
  });
  await h.player.play('/api/sessions/session/live','token',1,binding);
  assert.equal(h.player.active,true);assert.equal(cancels(h).length,1);assert.equal(streams(h).length,1);
  recover=true;assert.equal(h.player.canStop,true,'failed cancel must leave explicit Stop available');h.player.stop();await turn();
  assert.equal(cancels(h).length,2,'the uncertain first Cancel must not permanently suppress an explicit safe retry');
  assert.equal(streams(h).length,1);assert.equal(h.player.active,false);
});

test('review: Stop during an existing read-only closure observer cannot swallow Cancel',async()=>{
  const query=deferred();let queried=false;
  const h=harness(async url=>{
    if(url.endsWith('/live'))return json({operationId:'operation',instanceId:'instance'});
    if(url.endsWith('/live-stream'))return closedStream();
    if(url.endsWith('/cancel'))return json(receipt());
    queried=true;return query.promise;
  });
  const playing=h.player.play('/api/sessions/session/live','token',1,binding);
  for(let n=0;n<20&&!queried;n++)await turn();assert.equal(queried,true);
  h.player.stop();await turn();query.resolve(json(receipt()));await playing;
  assert.equal(cancels(h).length,1,'Stop must send its exact cancellation even while read-only observation is pending');
  assert.equal(streams(h).length,1);assert.equal(h.player.active,false);
});

test('review: Stop before admission response keeps identity but permanently forbids stream GET',async()=>{
  const admitted=deferred();
  const h=harness(async url=>url.endsWith('/live')?admitted.promise:json(receipt({live:{schema:'bugu.sme.initial-live-operation/v1',...binding,revision:1,native:{nativeStarted:false,nativeClosed:false,cleanupComplete:false,processReaped:false,playbackSucceeded:false}}})));
  const playing=h.player.play('/api/sessions/session/live','token',1,binding);await turn();h.player.stop();
  assert.equal(h.calls[0][1].signal?.aborted??false,false,'ordinary Stop must not abort the admission transport');
  admitted.resolve(json({operationId:'operation',instanceId:'instance'}));await playing;
  assert.equal(streams(h).length,0);assert.equal(cancels(h).length,1);assert.equal(h.player.active,false);
});

test('review: mismatched old-instance terminal cannot unlock or replay a retained owner',async()=>{
  const final=receipt();final.live.instanceId='replacement-instance';
  const h=harness(async()=>json(final));h.player.restore(identity,'token');await h.player.recheck('replacement-instance');
  assert.equal(h.player.active,true);assert.equal(streams(h).length,0);assert.equal(h.calls.some(([url])=>url.endsWith('/live')),false);
});

test('review: no partial cleanup or pending receipt fact alone releases the browser owner',async()=>{
  const invalid=[
    {status:'running',phase:'saving-receipt'},
    {receiptStatus:'pending'},
    {receiptStatus:'failed'},
    {admission:{activeOperationId:'operation',poisoned:false}},
    {admission:{activeOperationId:null,poisoned:true}},
    {live:{...receipt().live,native:{...receipt().live.native,receiptValid:false}}},
    {live:{...receipt().live,native:{...receipt().live.native,processReaped:false}}},
    {live:{...receipt().live,native:{...receipt().live.native,cleanupComplete:'true'}}},
  ];
  for(const patch of invalid){
    let final=receipt(patch);const h=harness(async()=>json(final));h.player.restore(identity,'token');await h.player.recheck('instance');
    assert.equal(h.player.active,true,JSON.stringify(patch));assert.equal(streams(h).length,0);
    final=receipt();await h.player.recheck('instance');assert.equal(h.player.active,false);
  }
});

test('review: timed-out admission cannot affect a new owner after explicit exact reconciliation',async()=>{
  const original=deferred(),next=deferred();let firstAdmissions=0;
  const h=harness(async (url,options)=>{
    if(url.endsWith('/live')){
      const body=JSON.parse(options.body);
      if(body.requestId==='request-next')return next.promise;
      return ++firstAdmissions===1?original.promise:json({operationId:'operation',instanceId:'instance'});
    }
    if(url.endsWith('/live-stream'))throw Error('A stopped/recovered owner must not request a stream');
    if(url.includes('operation-next'))return json(receipt({id:'operation-next',live:{...receipt().live,requestId:'request-next',native:null}}));
    return json(receipt({live:{...receipt().live,native:null}}));
  });
  const playing=h.player.play('/api/sessions/session/live','token',1,binding);await turn();h.advance(45001);await playing;
  assert.equal(h.player.active,true);assert.equal(h.player.canRecheck,true);assert.equal(h.player.identity.operationId,null);
  assert.equal(h.calls[0][1].signal?.aborted,true,'deadline must retire transport while preserving unknown reservation identity');
  await h.player.recheck('instance');assert.equal(h.player.active,false);
  const admissions=h.calls.filter(([url])=>url.endsWith('/live'));assert.equal(admissions.length,2);assert.equal(admissions[0][1].body,admissions[1][1].body);
  const nextPlaying=h.player.play('/api/sessions/session/live','token',1,{...binding,requestId:'request-next'});await turn();
  const before=h.messages.length;original.resolve(json({operationId:'operation',instanceId:'instance'}));await turn();
  assert.equal(h.player.identity.requestId,'request-next');assert.equal(h.player.identity.operationId,null);assert.equal(h.messages.length,before);
  h.player.stop();next.resolve(json({operationId:'operation-next',instanceId:'instance'}));await nextPlaying;
  assert.equal(streams(h).length,0);assert.equal(h.player.active,false);
});

test('review: stalled admission JSON and stalled status JSON each remain unknown until exact evidence',async()=>{
  for(const stalled of ['admission','status']){
    const body=deferred();let recovered=false;
    const h=harness(async url=>{
      if(url.endsWith('/live'))return stalled==='admission'&&!recovered?{ok:true,json:()=>body.promise}:json({operationId:'operation',instanceId:'instance'});
      if(url.endsWith('/live-stream'))return closedStream();
      if(url.endsWith('/cancel'))return json({});
      return stalled==='status'&&!recovered?{ok:true,json:()=>body.promise}:json(receipt());
    });
    const playing=h.player.play('/api/sessions/session/live','token',1,binding);await turn();h.advance(45001);await playing;
    assert.equal(h.player.active,true);assert.equal(h.player.canRecheck,true);assert.match(h.messages.at(-1),/超时/);
    recovered=true;await h.player.recheck('instance');assert.equal(h.player.active,false);
    const count=h.calls.length;body.resolve(stalled==='admission'?{operationId:'operation',instanceId:'instance'}:receipt());await turn();
    assert.equal(h.calls.length,count);assert.equal(h.player.active,false);assert.equal(streams(h).length,stalled==='admission'?0:1);
  }
});

test('review: repeated explicit status timeouts retain only one bounded transport at a time',async()=>{
  let active=0,peak=0;
  const h=harness((_url,options)=>new Promise((_resolve,reject)=>{
    active++;peak=Math.max(peak,active);
    options.signal?.addEventListener('abort',()=>{active--;reject(new Error('deadline aborted transport'));},{once:true});
  }));
  h.player.restore(identity,'token');
  for(let n=0;n<3;n++){
    const checking=h.player.recheck('instance');await turn();assert.equal(active,1);h.advance(45001);await checking;
    assert.equal(active,0,'a timed-out control request must not survive and accumulate behind later explicit retries');
    assert.equal(h.player.active,true);assert.equal(h.player.canRecheck,true);assert.equal(streams(h).length,0);
  }
  assert.equal(peak,1);assert.equal(h.calls.length,3);
});

test('review: rejected admission and status headers retire their unread response transports',async()=>{
  for(const kind of ['admission','status']){
    const h=harness(async()=>({ok:false,status:503,json:()=>new Promise(()=>{})}));
    if(kind==='admission')await h.player.play('/api/sessions/session/live','token',1,binding);
    else{h.player.restore(identity,'token');await h.player.recheck('instance');}
    assert.equal(h.calls[0][1].signal?.aborted,true,'an unread error body cannot outlive the cleared control deadline');
    assert.equal(h.player.active,true);assert.equal(h.player.canRecheck,true);assert.equal(streams(h).length,0);
  }
});

// Evaluate the actual post-stream server decision block in isolation. This is a
// source-bound outcome matrix, not an HTTP/native execution qualification.
const serverText=await readFile(new URL('../server.ts',import.meta.url),'utf8');
const liveRuntime=await import('../live.ts');
const receiptRuntime=await import('../operation_receipt.ts');
const safetyRuntime=await import('../safety.ts');
const outcomeStart='const {events,...native}=result;op.view.live!';
const outcomeEnd='},INPUT_BYTES+128*1024,op=>{';
assert.equal(serverText.split(outcomeStart).length,2,'review must identify exactly one Live result block');
const outcomeBlock=serverText.slice(serverText.indexOf(outcomeStart),serverText.indexOf(outcomeEnd,serverText.indexOf(outcomeStart)));
const outcomeContext=vm.createContext({...liveRuntime,...receiptRuntime,...safetyRuntime});
const classify=vm.runInContext(stripTypeScriptTypes(`(function(result,op){${outcomeBlock}})`,{mode:'strip'}),outcomeContext);
const ready={event:'ready',sample_rate:48000,channels:2,block_frames:256,format:'f32le',initial_only:true,backend:'null_callback'};
const closed={event:'closed',cleanup_complete:true,worker_joined:true,provider_live:0};
const nativeOk={nativeStarted:true,nativeClosed:true,cleanupComplete:true,processReaped:true,receiptValid:true,playbackSucceeded:true,reason:'stream_complete',exitCode:0,exitSignal:null,bytes:2048,nativeErrors:[],events:[ready,{event:'start',terminal:'executed',frame:256},closed]};
const noStart={...nativeOk,playbackSucceeded:false,reason:'cancelled',bytes:0,events:[ready,{event:'start',terminal:'cancelled_before_entry',frame:null},{event:'stop',terminal:'unchanged',frame:null},closed]};
const decisions=[
  ['successful playback',nativeOk,false,null],
  ['Stop after playback started',nativeOk,true,'cancelled'],
  ['Stop before native spawn',{nativeStarted:false,nativeClosed:false,cleanupComplete:false,processReaped:false,receiptValid:false,playbackSucceeded:false,reason:'cancelled_before_spawn',exitCode:null,exitSignal:null,bytes:0,nativeErrors:[],events:[]},true,'cancelled'],
  ['explicit cancelled-before-entry Start',noStart,true,'cancelled'],
  ['graceful early cancellation without Start terminal',{...noStart,events:[ready,closed]},true,'cancelled'],
  ['natural completion without Start plus late Cancel stays failed',{...noStart,reason:'stream_complete',events:[ready,closed]},true,'live_failed'],
  ['early preparing cancellation without ready or Start',{...noStart,events:[closed]},true,'cancelled'],
  ['signalled process cannot become cancelled',{...noStart,exitSignal:'SIGTERM'},true,'live_failed'],
  ['native fault wins over Cancel',{...nativeOk,playbackSucceeded:false,reason:'cancelled',nativeErrors:['LiveRuntimeFailure'],events:[...nativeOk.events,{event:'error',error:'LiveRuntimeFailure'}]},true,'live_failed'],
  ['nonzero exit wins over Cancel',{...nativeOk,playbackSucceeded:false,reason:'cancelled',exitCode:2},true,'live_failed'],
  ['PCM budget failure wins over Cancel',{...nativeOk,playbackSucceeded:false,reason:'pcm_rate_limit'},true,'live_failed'],
  ['partial PCM is not graceful cancellation',{...noStart,bytes:1},true,'live_failed'],
  ['malformed receipt outranks Cancel',{...nativeOk,receiptValid:false,playbackSucceeded:false},true,'custody_unknown'],
  ['missing native closure outranks Cancel',{...nativeOk,nativeClosed:false,playbackSucceeded:false},true,'custody_unknown'],
  ['missing reap outranks Cancel',{...nativeOk,processReaped:false,playbackSucceeded:false},true,'custody_unknown'],
  ['raw receipt save failure outranks Cancel',{...nativeOk,reason:'receipt_write_failed'},true,'custody_unknown'],
];
for(const [name,result,cancelRequested,code] of decisions)test('review outcome priority: '+name,()=>{
  const op={control:{cancelRequested},view:{live:{},diagnostics:[]}};let thrown;
  try{classify(structuredClone(result),op);}catch(error){thrown=error;}
  assert.equal(thrown?.code??null,code);
  if(code==='cancelled'&&result.nativeStarted)assert.doesNotMatch(thrown.message,/before work started/i,'post-stream Stop must not claim work never began');
  assert.equal(Boolean(op.control.custodyUnknown),code==='custody_unknown');
  assert.equal(op.view.live.native.nativeStarted,result.nativeStarted);
});

test('review: failed native outcome remains failed in terminal UI copy after explicit Stop',async()=>{
  const failed=receipt({status:'failed',phase:'failed',live:{...receipt().live,native:{...receipt().live.native,playbackSucceeded:false,nativeErrors:['LiveRuntimeFailure'],reason:'cancelled',exitCode:2}}});
  const h=harness(async()=>json(failed));h.player.restore(identity,'token');h.player.stop();await turn();
  assert.equal(h.player.active,false);assert.equal(cancels(h).length,1);assert.equal(streams(h).length,0);
  assert.match(h.messages.at(-1),/浏览器输出已停止/);assert.match(h.messages.at(-1),/实时操作未成功/);
  assert.match(h.messages.at(-1),/原生清理与进程回收已确认/);assert.doesNotMatch(h.messages.at(-1),/实时操作已停止|实时操作已完成|原生音频未启动/);
});

test('review: native error cleanup Cancel does not rewrite failed UI outcome as Stop',async()=>{
  const failed=receipt({status:'failed',phase:'failed',live:{...receipt().live,native:{...receipt().live.native,playbackSucceeded:false,nativeErrors:['LiveRuntimeFailure'],reason:'cancelled',exitCode:2}}});
  const data=new TextEncoder().encode(JSON.stringify({event:'error',error:'LiveRuntimeFailure'})),packet=new Uint8Array(data.length+5);packet[0]=2;new DataView(packet.buffer).setUint32(1,data.length,true);packet.set(data,5);
  let read=false;
  const h=harness(async url=>url.endsWith('/live')?json({operationId:'operation',instanceId:'instance'}):url.endsWith('/live-stream')?{ok:true,headers:{get:()=> 'application/x-bugu-live-v1'},body:{getReader:()=>({read:async()=>read?{done:true}:(read=true,{done:false,value:packet})})}}:json(failed));
  await h.player.play('/api/sessions/session/live','token',1,binding);
  assert.equal(h.player.active,false);assert.equal(cancels(h).length,1);assert.equal(streams(h).length,1);
  assert.match(h.messages.at(-1),/原生实时引擎失败/);assert.match(h.messages.at(-1),/实时操作未成功/);assert.doesNotMatch(h.messages.at(-1),/实时操作已停止|实时操作已完成/);
});
