import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile,mkdir} from 'node:fs/promises';
import path from 'node:path';
import {GraphEdgeControl,validGraphLiveEvent,graphMusicId,graphLiveBuildSeal} from '../graph_edge_live.ts';
import {validLiveEvent,unresolvedLiveCustody} from '../live.ts';
import {fixtureDirectory} from './test-helpers.mjs';
const binding={edgeNativeId:'0000000000000001',sourceNativeId:'0000000000000002',targetNativeId:'0000000000000003'};
const ready={event:'ready',profile:'bugu.sme.ordinary-graph-edge-live/v1',sample_rate:48000,channels:2,block_frames:256,format:'f32le',initial_only:false,selected_edge:true,backend:'null_callback',edge_id:binding.edgeNativeId,source_state_id:binding.sourceNativeId,target_state_id:binding.targetNativeId};
const view=()=>({schema:'bugu.sme.graph-edge-live-operation/v1',...binding,requestId:'play',instanceId:'instance',revision:2,artifactId:'artifact',edgeId:'edge',sourceStateId:'source',targetStateId:'target',buildOperationId:'build',bundleSha256:'a'.repeat(64),started:true,command:null,native:null});
const body={requestId:'switch',instanceId:'instance',expectedRevision:2,artifactId:'artifact',edgeId:'edge'};
test('graph protocol is exact and binding-aware, old V1 remains strict',()=>{
 assert.equal(validGraphLiveEvent(ready,binding),true);assert.equal(validLiveEvent(ready),false);
 for(const patch of [{profile:'bugu.sme.initial-live/v1'},{edge_id:'0000000000000004'},{source_state_id:'0000000000000004'},{target_state_id:'0000000000000004'},{extra:true},{initial_only:true}])assert.equal(validGraphLiveEvent({...ready,...patch},binding),false);
 const e={event:'transition',sequence:1,edge_id:binding.edgeNativeId,terminal:'executed',frame:96000};assert.equal(validGraphLiveEvent(e,binding),true);assert.equal(validLiveEvent(e),false);
 for(const patch of [{sequence:2},{frame:null},{frame:-1},{frame:1.2},{terminal:'success'},{extra:true}])assert.equal(validGraphLiveEvent({...e,...patch},binding),false);
 assert.equal(validGraphLiveEvent({...e,terminal:'cancelled_before_entry',frame:null},binding),true);
 assert.equal(validGraphLiveEvent({event:'error',error:'failure',cleanup_complete:'true'},binding),false);
});
test('compiler identity uses exact UTF-8 FNV-1a without Number loss',()=>{assert.equal(graphMusicId('hello'),'a430d84680aabd0b');assert.notEqual(graphMusicId('é'),graphMusicId('é'));});
test('single command persists intent before send and exact concurrent retry never resends',async()=>{
 const dir=await fixtureDirectory('graph-command'),v=view();let sends=0,failed=0;const c=new GraphEdgeControl(v,dir,()=>failed++);c.bind(async()=>{assert.deepEqual(JSON.parse(await readFile(path.join(dir,'graph-command-intent.json'),'utf8')),body);sends++;});
 const [a,b]=await Promise.all([c.command(body),c.command({...body})]);assert.equal(a.status,'sent');assert.deepEqual(a,b);assert.equal(sends,1);
 await assert.rejects(()=>c.command({...body,requestId:'other'}),/exact retry/);await assert.rejects(()=>c.command({...body,edgeId:'changed'}),/exact retry/);
 c.observe({event:'transition',sequence:1,edge_id:binding.edgeNativeId,terminal:'executed',frame:96000});c.observe({event:'settled',sequence:1,edge_id:binding.edgeNativeId,frame:103000});assert.equal(await c.finish(),true);assert.equal(v.command.status,'settled');assert.equal(v.command.frame,96000);assert.equal(v.command.settledFrame,103000);assert.equal((await c.command(body)).status,'settled');assert.equal(sends,1);assert.equal(failed,0);
});
test('not-started, stale identity and stopped owners never acquire a command',async()=>{
 for(const mode of ['not-started','stopped','stale']){const dir=await fixtureDirectory('graph-reject'),v=view();let sent=0;const c=new GraphEdgeControl(v,dir,()=>{});c.bind(async()=>sent++);if(mode==='not-started')v.started=false;if(mode==='stopped')c.stop();await assert.rejects(()=>c.command(mode==='stale'?{...body,expectedRevision:3}:body));assert.equal(sent,0);assert.equal(v.command,null);}
});
test('Stop raced with intent persistence records not-sent without native command',async()=>{const dir=await fixtureDirectory('graph-stop-intent'),v=view();let sent=0;const c=new GraphEdgeControl(v,dir,()=>{});c.bind(async()=>sent++);const p=c.command(body);c.stop();assert.equal((await p).status,'cancelled-before-send');assert.equal(await c.finish(),true);assert.equal(sent,0);});
test('intent or terminal persistence failure retains unknown custody',async()=>{
 for(const stage of ['intent','transition']){const dir=await fixtureDirectory('graph-persist-fail'),v=view();let sent=0,failed=0;const c=new GraphEdgeControl(v,dir,()=>failed++);c.bind(async()=>sent++);await mkdir(path.join(dir,`graph-command-${stage}.json`));if(stage==='intent'){await assert.rejects(()=>c.command(body));assert.equal(sent,0);}else{await c.command(body);c.observe({event:'transition',sequence:1,edge_id:binding.edgeNativeId,terminal:'cancelled_before_entry',frame:null});}assert.equal(await c.finish(),false);assert.equal(v.command.status,'unknown');assert.ok(failed>0);}
});
test('cancelled native transition is terminal without fabricated settled',async()=>{const dir=await fixtureDirectory('graph-cancelled'),v=view();const c=new GraphEdgeControl(v,dir,()=>{});c.bind(async()=>{});await c.command(body);c.observe({event:'transition',sequence:1,edge_id:binding.edgeNativeId,terminal:'cancelled_before_entry',frame:null});assert.equal(await c.finish(),true);assert.equal(v.command.status,'terminal');assert.equal(v.command.frame,null);assert.equal(v.command.settledFrame,undefined);});
import {EventEmitter} from 'node:events';
import {execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {streamGraphEdgeLive} from '../graph_edge_live.ts';
import {sha256} from '../safety.ts';
const fixtureRoot=await fixtureDirectory('graph-protocol-elf'),exe=path.join(fixtureRoot,'fixture');
execFileSync('/usr/bin/cc',['-O0','-o',exe,fileURLToPath(new URL('./graph-edge-live-protocol-fixture.c',import.meta.url))]);
const pin={path:exe,sha256:sha256(await readFile(exe))};
class Response extends EventEmitter{destroyed=false;headersSent=false;writableLength=0;writes=[];destroy(){this.destroyed=true;this.emit('close');}end(){this.ended=true;}writeHead(status,headers){this.headersSent=true;this.headers=headers;}write(b){this.writes.push(Buffer.from(b));return true;}cork(){}uncork(){}}
for(const mode of ['normal','off-grid','early-settled','not-submitted'])test(`synthetic graph protocol supervisor ${mode} retains real child cleanup and command evidence`,async()=>{
 const dir=await fixtureDirectory('graph-supervisor'),v=view(),abort=new AbortController(),res=new Response();v.started=false;
 const c=new GraphEdgeControl(v,dir,()=>abort.abort('cancelled'));let request;
 const write=res.write.bind(res);res.write=b=>{const result=write(b);if(b[0]===123){const e=JSON.parse(b);if(e.event==='start')queueMicrotask(()=>{request=c.command(body);});if(e.event==='settled'||e.event==='command_not_submitted')queueMicrotask(()=>abort.abort('cancelled'));}return result;};
 const result=await streamGraphEdgeLive(pin,mode,dir,res,abort.signal,c,2000);await request;
 assert.equal(result.processReaped,true);assert.equal(result.nativeClosed,true);assert.equal(result.cleanupComplete,true);
 if(mode==='normal'||mode==='not-submitted'){assert.equal(result.playbackSucceeded,true);assert.equal(result.receiptValid,true);assert.equal(v.command.status,mode==='normal'?'settled':'not-submitted');assert.equal(res.headers['Content-Type'],'application/x-bugu-graph-edge-live-v1');}
 else{assert.equal(result.playbackSucceeded,false);assert.equal(result.receiptValid,false);assert.equal(res.destroyed,true);assert.equal(result.reason,mode==='off-grid'?'receipt_write_failed':'invalid_event_order');if(mode==='off-grid'){assert.equal(v.command.status,'unknown');assert.equal(unresolvedLiveCustody(result),true);}}
});

test('queued settled cannot overwrite a failed terminal persistence',async()=>{const dir=await fixtureDirectory('graph-sticky-failure'),v=view();const c=new GraphEdgeControl(v,dir,()=>{});c.bind(async()=>{});await c.command(body);await mkdir(path.join(dir,'graph-command-transition.json'));c.observe({event:'transition',sequence:1,edge_id:binding.edgeNativeId,terminal:'executed',frame:96256});c.observe({event:'settled',sequence:1,edge_id:binding.edgeNativeId,frame:102400});assert.equal(await c.finish(),false);assert.equal(v.command.status,'unknown');assert.equal(v.command.settledFrame,undefined);await assert.rejects(()=>readFile(path.join(dir,'graph-command-settled.json')));});

test('saved default V3 route metadata accepts only its V3 bundle evidence, never custom or draft audition',()=>{
 const artifact={routeAudition:{schema:'bugu.sme.route-audition/v1',mode:'default'}},evidence={bundleSha256:'a'.repeat(64)};
 assert.equal(graphLiveBuildSeal(artifact,evidence),evidence.bundleSha256);
 for(const bad of [{},{routeAudition:{...artifact.routeAudition,mode:'custom'}},{routeAudition:{...artifact.routeAudition,schema:'wrong'}},{...artifact,draftAudition:{}}])assert.throws(()=>graphLiveBuildSeal(bad,evidence));
 for(const bad of [undefined,{bundleSha256:'broken'},{bundleSha256:''}])assert.throws(()=>graphLiveBuildSeal(artifact,bad));
});

import {isCancellableOperationKind} from '../operation_guard.ts';
test('operation cancellation capability and route share exhaustive kind policy including graph Live',()=>{
 for(const kind of ['inspect-runtime','inspect-build','runtime-export','export','validate','build','draft-audition','initial-live','graph-edge-live'])assert.equal(isCancellableOperationKind(kind),true,kind);
 for(const kind of ['stinger-attach','media-update','prepare-wav','restore-preparation','check-stems','import','open','command','save-as','checkpoint','create'])assert.equal(isCancellableOperationKind(kind),false,kind);
});
