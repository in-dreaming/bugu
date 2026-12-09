// Synthetic production controller protocol/lifecycle tests; not browser or PCM qualification.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import {readFile} from 'node:fs/promises';
import {stripTypeScriptTypes} from 'node:module';
import {waitForUi} from './ui-async-test-support.mjs';
const source=stripTypeScriptTypes(await readFile(new URL('../web/graph_edge_live.ts',import.meta.url),'utf8'),{mode:'strip'}).replace(/^import .*;\s*$/gm,'').replace(/^export /gm,'')+'\nglobalThis.Player=GraphEdgeLivePlayer;';
const ready={event:'ready',profile:'bugu.sme.ordinary-graph-edge-live/v1',sample_rate:48000,channels:2,block_frames:256,format:'f32le',initial_only:false,selected_edge:true,backend:'null_callback',edge_id:'1111111111111111',source_state_id:'2222222222222222',target_state_id:'3333333333333333'};
const deferred=()=>{let resolve,reject;const promise=new Promise((a,b)=>{resolve=a;reject=b;});return {promise,resolve,reject};};
const json=value=>({ok:true,json:async()=>value});
function harness({commandResponse=null,receiptChange=x=>x,bindingChange=x=>x}={}){
 const calls=[],messages=[],identities=[],contexts=[];let reader=null,ended=false,cancelled=false,admit=null,command=null,n=0;
 class AudioContext{constructor(){this.sampleRate=48000;this.currentTime=0;this.state='suspended';contexts.push(this);}async resume(){this.state='running';}async close(){this.state='closed';}}
 const native={nativeStarted:true,nativeClosed:true,cleanupComplete:true,processReaped:true,receiptValid:true,playbackSucceeded:true};
 const graph=()=>({schema:'bugu.sme.graph-edge-live-operation/v1',...admit,revision:admit.expectedRevision,artifactId:'artifact',edgeId:'edge',sourceStateId:'source',targetStateId:'target',edgeNativeId:ready.edge_id,sourceNativeId:ready.source_state_id,targetNativeId:ready.target_state_id,consumedAt:reader?'now':null,native:cancelled?native:null,started:!!reader,command});
 function operation(){const x={id:'operation',kind:'graph-edge-live',sessionId:'session',status:cancelled?'cancelled':'running',phase:cancelled?'cancelled':'live-streaming',receiptStatus:'persisted',cancellable:!cancelled,finishedAt:cancelled?'2026-11-17T01:00:00Z':undefined,admission:{poisoned:false,activeOperationId:cancelled?null:'operation'},graphLive:graph()};return cancelled?receiptChange(x):bindingChange(x);}
 function end(){if(reader&&!ended){ended=true;reader.close();}}
 async function fetch(url,options={}){
  calls.push({url,options});
  if(url.endsWith('/graph-edge-live')){admit=JSON.parse(options.body);cancelled=false;reader=null;ended=false;return json({operationId:'operation',instanceId:admit.instanceId});}
  if(url.endsWith('/cancel')){cancelled=true;end();return json({});}
  if(url.endsWith('/graph-edge-live-command')){if(options.method==='POST'){const body=JSON.parse(options.body);command={requestId:body.requestId,sequence:1,status:'sent'};return commandResponse?commandResponse(command):json(command);}return json(command);}
  if(url.endsWith('/graph-live-stream')){const body=new ReadableStream({start(c){reader=c;options.signal?.addEventListener('abort',end,{once:true});}});return {ok:true,headers:new Headers({'Content-Type':'application/x-bugu-graph-edge-live-v1'}),body};}
  return json(operation());
 }
 const ctx=vm.createContext({AudioContext,AbortController,TextDecoder,Uint8Array,DataView,Number,Error,JSON,Promise,Date,performance,setTimeout,setInterval,clearInterval,fetch,crypto:{randomUUID:()=>`cmd-${++n}`}});vm.runInContext(source,ctx);
 const p=new ctx.Player(m=>messages.push(m),id=>identities.push(id));
 function event(e){const data=Buffer.from(JSON.stringify(e)),head=Buffer.alloc(5);head[0]=2;head.writeUInt32LE(data.length,1);reader.enqueue(new Uint8Array(Buffer.concat([head,data])));}
 return {p,calls,messages,identities,contexts,event,operation,end,async start(){const priorReader=reader;const play=p.play('/api/sessions/session/graph-edge-live','secret',2,{instanceId:'instance',requestId:'play-'+(++n),artifactId:'artifact',edgeId:'edge'});await waitForUi(()=>(reader&&reader!==priorReader)||!p.active,'stream admission');return {play};},async ready(){const run=await this.start();event(ready);event({event:'start',terminal:'executed',frame:1024});await waitForUi(()=>p.canTransition,'executed Start');return run;},async stop(run){p.stop();await run.play;await waitForUi(()=>!p.active,'persisted close');}};
}
test('one transition requires Start, binds exact identity, distinguishes executed and settled, then allows new Play only after close',async()=>{
 const h=harness(),run=await h.start();assert.equal(h.p.canTransition,false);await h.p.transition();assert.equal(h.calls.filter(x=>x.url.endsWith('-command')).length,0);
 h.event(ready);h.event({event:'start',terminal:'executed',frame:1024});await waitForUi(()=>h.p.canTransition);
 const a=h.p.transition();const b=h.p.transition();await Promise.all([a,b]);const commands=h.calls.filter(x=>x.url.endsWith('-command')&&x.options.method==='POST');assert.equal(commands.length,1);assert.deepEqual(JSON.parse(commands[0].options.body),{requestId:'cmd-2',instanceId:'instance',expectedRevision:2,artifactId:'artifact',edgeId:'edge'});
 h.event({event:'transition',sequence:1,edge_id:ready.edge_id,terminal:'executed',frame:97024});await waitForUi(()=>h.p.transitionStatus==='executed');assert.equal(h.p.canTransition,false);assert.match(h.messages.at(-1),/等待 settled/);
 h.event({event:'settled',sequence:1,edge_id:ready.edge_id,frame:103168});await waitForUi(()=>h.p.transitionStatus==='settled');await h.p.transition();assert.equal(h.calls.filter(x=>x.url.endsWith('-command')).length,1);
 await h.stop(run);const next=await h.ready();assert.equal(h.p.canTransition,true);await h.stop(next);assert.equal(h.calls.filter(x=>x.url.endsWith('/graph-live-stream')).length,2);
});
for(const mutation of ['wrong-ready','wrong-edge','duplicate-transition','early-settled','settled-before-executed','off-grid-transition','before-onset-transition','not-submitted-without-start'])test(`strict graph stream rejects ${mutation} and safely closes`,async()=>{
 const h=harness(),run=await h.start();
 if(mutation==='wrong-ready')h.event({...ready,target_state_id:ready.source_state_id});
 else if(mutation==='not-submitted-without-start'){h.event(ready);h.event({event:'command_not_submitted',sequence:1,edge_id:ready.edge_id,reason:'stopped_before_ticket'});}
 else{h.event(ready);h.event({event:'start',terminal:'executed',frame:1024});await waitForUi(()=>h.p.canTransition);await h.p.transition();
 const t={event:'transition',sequence:1,edge_id:ready.edge_id,terminal:'executed',frame:97024};
 if(mutation==='wrong-edge')h.event({...t,edge_id:'4444444444444444'});
 if(mutation==='duplicate-transition'){h.event(t);h.event(t);}
 if(mutation==='off-grid-transition')h.event({...t,frame:97025});
 if(mutation==='before-onset-transition')h.event({...t,frame:1024});
 if(mutation==='early-settled'){h.event(t);h.event({event:'settled',sequence:1,edge_id:ready.edge_id,frame:96001});}
 if(mutation==='settled-before-executed')h.event({event:'settled',sequence:1,edge_id:ready.edge_id,frame:103168});}
 await run.play;await waitForUi(()=>!h.p.active);assert.ok(h.calls.some(x=>x.url.endsWith('/cancel')));assert.ok(h.messages.some(x=>/无效|重复|音乐边界/.test(x)));
});
test('unknown command response stops playback and never resubmits the command',async()=>{
 const h=harness({commandResponse:()=>{throw Error('connection lost');}}),run=await h.ready();await h.p.transition();await h.stop(run);await h.p.transition();assert.equal(h.calls.filter(x=>x.url.endsWith('-command')&&x.options.method==='POST').length,1);
});
test('late command acceptance after Stop cannot restore transition or audio ownership',async()=>{
 const gate=deferred(),h=harness({commandResponse:()=>gate.promise}),run=await h.ready();const sending=h.p.transition();await waitForUi(()=>h.calls.some(x=>x.url.endsWith('-command')));h.p.stop();await run.play;gate.resolve(json({requestId:'cmd-2',sequence:1,status:'sent'}));await sending;assert.equal(h.p.active,false);assert.equal(h.p.canTransition,false);assert.equal(h.calls.filter(x=>x.url.endsWith('/graph-live-stream')).length,1);
});
test('restored command identity never resumes stream or replays command, even on explicit reconciliation',async()=>{
 const h=harness(),run=await h.ready();await h.p.transition();const saved=h.p.identity;await h.stop(run);
 assert.equal(h.p.restore(saved,'secret'),true);const before=h.calls.length;await h.p.recheck('instance');assert.equal(h.p.active,false);assert.ok(h.calls.slice(before).every(x=>!x.url.endsWith('/graph-live-stream')&&!x.url.endsWith('-command')&&!x.url.endsWith('/graph-edge-live')));
});
test('changed frozen graph binding rejects before stream consumption',async()=>{
 const h=harness({bindingChange:x=>({...x,graphLive:{...x.graphLive,edgeId:'other'}})});const run=await h.start();await run.play;assert.equal(h.calls.some(x=>x.url.endsWith('/graph-live-stream')),false);assert.equal(h.p.active,false);
});
test('stopped-before-ticket is explicit non-submission, never an executed or settled transition',async()=>{
 const h=harness(),run=await h.ready();await h.p.transition();h.event({event:'command_not_submitted',sequence:1,edge_id:ready.edge_id,reason:'stopped_before_ticket'});await waitForUi(()=>h.p.transitionStatus==='not-executed');assert.match(h.messages.at(-1),/转场未提交/);assert.equal(h.p.canTransition,false);await h.stop(run);
});
test('legacy saved identity and a malformed graph identity cannot become graph owners',()=>{
 const h=harness();assert.equal(h.p.restore({schema:'bugu.sme.browser-live-owner/v1'},'secret'),false);assert.equal(h.p.active,false);
});
