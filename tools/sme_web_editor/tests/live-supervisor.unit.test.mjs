import test from 'node:test';
import assert from 'node:assert/strict';
import {EventEmitter} from 'node:events';
import {readFile} from 'node:fs/promises';
import {streamLive} from '../live.ts';
import {sha256} from '../safety.ts';
import {fixtureDirectory} from './test-helpers.mjs';
class Response extends EventEmitter{destroyed=false;headersSent=false;writableLength=0;destroy(){this.destroyed=true;this.emit('close');}end(){this.ended=true;}writeHead(){this.headersSent=true;}write(){return true;}cork(){}uncork(){}}
const pin={path:'/usr/bin/true',sha256:sha256(await readFile('/usr/bin/true'))};
test('a reaped child without a native closed receipt is NOT successful cleanup',async()=>{
 const dir=await fixtureDirectory('live-no-receipt');const res=new Response();const result=await streamLive(pin,dir,dir,res,new AbortController().signal);
 assert.equal(result.processReaped,true);assert.equal(result.cleanupComplete,false);assert.equal(res.destroyed,true);assert.equal(JSON.parse(await readFile(`${dir}/live-receipt.json`,'utf8')).cleanupComplete,false);
});
test('abort before spawning produces no claimed native playback or custody',async()=>{
 const dir=await fixtureDirectory('live-pre-abort');const abort=new AbortController();abort.abort();const result=await streamLive(pin,dir,dir,new Response(),abort.signal);assert.equal(result.reason,'cancelled_before_spawn');assert.equal(result.bytes,0);assert.deepEqual(result.events,[]);
});
import {validLiveEvent} from '../live.ts';
test('native event schema rejects null arrays unknown and contradictory identities',()=>{
 for(const v of [null,[],1,'closed',{}, {event:'closed',cleanup_complete:true,worker_joined:true,provider_live:1},{event:'start',terminal:'executed',frame:null},{event:'ready',sample_rate:44100}])assert.equal(validLiveEvent(v),false);
 assert.equal(validLiveEvent({event:'closed',cleanup_complete:true,worker_joined:true,provider_live:0}),true);
 assert.equal(validLiveEvent({event:'start',terminal:'executed',frame:256}),true);
});
import {execFileSync} from 'node:child_process';
import {fileURLToPath} from 'node:url';
const fixtureRoot=await fixtureDirectory('live-protocol-elf');
const fixturePath=`${fixtureRoot}/fixture`;
execFileSync('/usr/bin/cc',['-O0','-o',fixturePath,fileURLToPath(new URL('./live-protocol-fixture.c',import.meta.url))]);
const fixturePin={path:fixturePath,sha256:sha256(await readFile(fixturePath))};
test('closed native custody receipt followed by nonzero exit stays failed and breaks HTTP',async()=>{
 const dir=await fixtureDirectory('live-exit-failed'),res=new Response();const result=await streamLive(fixturePin,'exit-fail',dir,res,new AbortController().signal);
 assert.equal(result.cleanupComplete,true);assert.equal(result.processReaped,true);assert.equal(result.playbackSucceeded,false);assert.equal(result.exitCode,2);assert.equal(res.destroyed,true);assert.notEqual(res.ended,true);
});
test('malformed null receipt fails closed without throwing or losing reap',async()=>{
 const dir=await fixtureDirectory('live-null'),res=new Response();const result=await streamLive(fixturePin,'null',dir,res,new AbortController().signal);
 assert.equal(result.cleanupComplete,false);assert.equal(result.processReaped,true);assert.equal(result.playbackSucceeded,false);assert.equal(result.reason,'invalid_receipt');
});
test('faster-than-realtime producer hits wall-clock PCM budget even with instant consumer',async()=>{
 const dir=await fixtureDirectory('live-fast'),res=new Response();const result=await streamLive(fixturePin,'flood',dir,res,new AbortController().signal);
 assert.equal(result.reason,'pcm_rate_limit');assert.equal(result.playbackSucceeded,false);assert.equal(result.processReaped,true);assert.equal(res.destroyed,true);
});
test('HTTP backpressure stops source without queueing unlimited PCM',async()=>{
 const dir=await fixtureDirectory('live-pressure'),res=new Response();res.writableLength=65536;
 const result=await streamLive(fixturePin,'normal',dir,res,new AbortController().signal);
 assert.equal(result.reason,'browser_backpressure');assert.equal(result.playbackSucceeded,false);assert.equal(result.processReaped,true);assert.equal(res.destroyed,true);
});
import {PcmRateBudget} from '../live.ts';
test('idle time cannot accumulate an unbounded PCM burst allowance',()=>{
 const budget=new PcmRateBudget();assert.equal(budget.allow(2048,0),true);assert.equal(budget.allow(65536,10000),true);assert.equal(budget.allow(1,10000),false);assert.equal(budget.allow(2048,10006),true);
});
test('unterminated stderr tail after valid closed receipt cannot report successful playback',async()=>{
 const dir=await fixtureDirectory('live-tail'),res=new Response();const result=await streamLive(fixturePin,'tail',dir,res,new AbortController().signal);
 assert.equal(result.cleanupComplete,true);assert.equal(result.playbackSucceeded,false);assert.equal(result.reason,'incomplete_receipt');assert.equal(res.destroyed,true);
});

function packets(writes){const data=Buffer.concat(writes),result=[];let at=0;while(at<data.length){assert.ok(at+5<=data.length);const kind=data[at],size=data.readUInt32LE(at+1);assert.ok(at+5+size<=data.length);result.push({kind,payload:data.subarray(at+5,at+5+size)});at+=5+size;}return result;}
test('duration limit forwards bounded tail PCM and Stop/closed before successful EOF',async()=>{
 const dir=await fixtureDirectory('live-duration-tail'),res=new Response(),writes=[];res.write=b=>{writes.push(Buffer.from(b));return true;};
 const result=await streamLive(fixturePin,'graceful',dir,res,new AbortController().signal,100);
 assert.equal(result.reason,'duration_limit');assert.equal(result.playbackSucceeded,true);assert.equal(result.cleanupComplete,true);assert.equal(result.exitCode,0);assert.equal(res.ended,true);assert.equal(res.destroyed,false);
 const decoded=packets(writes);assert.equal(decoded.filter(p=>p.kind===1).reduce((n,p)=>n+p.payload.length,0),4096);
 assert.deepEqual(decoded.filter(p=>p.kind===2).map(p=>JSON.parse(p.payload).event),['ready','start','stop','closed']);
});
test('graceful stop still rejects an over-rate tail instead of granting unbounded drain',async()=>{
 const dir=await fixtureDirectory('live-duration-flood'),res=new Response();const result=await streamLive(fixturePin,'graceful-flood',dir,res,new AbortController().signal,100);
 assert.equal(result.reason,'pcm_rate_limit');assert.equal(result.playbackSucceeded,false);assert.equal(result.processReaped,true);assert.equal(res.destroyed,true);assert.notEqual(res.ended,true);
});
test('internal deadline cannot extend the fixed 120 second limit',async()=>{
 await assert.rejects(()=>streamLive(pin,'','',new Response(),new AbortController().signal,120001),/Invalid live duration/);
});
test('malformed receipt after graceful stop cannot retain a successful duration reason',async()=>{
 const dir=await fixtureDirectory('live-duration-invalid'),res=new Response();const result=await streamLive(fixturePin,'graceful-invalid',dir,res,new AbortController().signal,100);
 assert.equal(result.reason,'invalid_receipt');assert.equal(result.playbackSucceeded,false);assert.equal(result.processReaped,true);assert.equal(res.destroyed,true);
});
test('connected server shutdown also forwards cleanup while retaining all native proof requirements',async()=>{
 const dir=await fixtureDirectory('live-server-tail'),res=new Response(),writes=[],abort=new AbortController();
 res.write=b=>{writes.push(Buffer.from(b));if(b[0]===123&&JSON.parse(b).event==='start')queueMicrotask(()=>abort.abort('server_shutdown'));return true;};
 const result=await streamLive(fixturePin,'graceful',dir,res,abort.signal);
 assert.equal(result.reason,'server_shutdown');assert.equal(result.playbackSucceeded,true);assert.equal(result.processReaped,true);assert.equal(res.ended,true);
 const decoded=packets(writes);assert.equal(decoded.filter(p=>p.kind===1).reduce((n,p)=>n+p.payload.length,0),4096);assert.ok(decoded.some(p=>p.kind===2&&JSON.parse(p.payload).event==='closed'));
});

import {nativeErrorNames} from '../live.ts';
test('public native errors are bounded known names, never inferred underrun or raw unknown text',()=>{
 const names=nativeErrorNames([{event:'error',error:'LiveRuntimeFailure'},{event:'error',error:'LiveRuntimeFailure'},{event:'error',error:'arbitrary private stderr'},{event:'closed'},{event:'error',error:'OutputBackpressure'}]);
 assert.deepEqual(names,['LiveRuntimeFailure','UnknownNativeError','OutputBackpressure']);assert.ok(nativeErrorNames(Array.from({length:64},(_,i)=>({event:'error',error:'unknown'+i}))).length<=8);assert.doesNotMatch(JSON.stringify(names),/underrun|private/);
});
test('native-free abort does not fabricate closed cleanup or process-reap proof',async()=>{
 const dir=await fixtureDirectory('live-no-native-proof'),abort=new AbortController();abort.abort('cancelled');const result=await streamLive(pin,dir,dir,new Response(),abort.signal);assert.equal(result.nativeStarted,false);assert.equal(result.nativeClosed,false);assert.equal(result.cleanupComplete,false);assert.equal(result.processReaped,false);assert.equal(result.receiptValid,false);
});
test('a closed event is distinct from validity of the complete receipt',async()=>{
 const dir=await fixtureDirectory('live-invalid-tail-proof'),result=await streamLive(fixturePin,'tail',dir,new Response(),new AbortController().signal);assert.equal(result.nativeClosed,true);assert.equal(result.cleanupComplete,true);assert.equal(result.processReaped,true);assert.equal(result.receiptValid,false);
});

import {unresolvedLiveCustody} from '../live.ts';
test('server custody rule independently requires receipt validity, native closure and process reap',()=>{
 const healthy={nativeStarted:true,nativeClosed:true,cleanupComplete:true,processReaped:true,receiptValid:true,reason:'stream_complete'};assert.equal(unresolvedLiveCustody(healthy),false);
 for(const field of ['nativeClosed','cleanupComplete','processReaped','receiptValid'])assert.equal(unresolvedLiveCustody({...healthy,[field]:false}),true,field);
 assert.equal(unresolvedLiveCustody({...healthy,reason:'receipt_write_failed'}),true);assert.equal(unresolvedLiveCustody({...healthy,playbackSucceeded:false,reason:'native_failed'}),false);
 assert.equal(unresolvedLiveCustody({nativeStarted:false,nativeClosed:false,cleanupComplete:false,processReaped:false,receiptValid:false,reason:'cancelled_before_spawn'}),false);
});

import {requireLiveOutcome} from '../live.ts';
test('post-stream outcome keeps native faults above Cancel and accepts only clean early cancellation',()=>{
 const ready={event:'ready',sample_rate:48000,channels:2,block_frames:256,format:'f32le',initial_only:true,backend:'null_callback'},closed={event:'closed',cleanup_complete:true,worker_joined:true,provider_live:0};
 const good={nativeStarted:true,nativeClosed:true,cleanupComplete:true,processReaped:true,receiptValid:true,playbackSucceeded:true,reason:'cancelled',exitCode:0,exitSignal:null,bytes:2048,nativeErrors:[],events:[ready,{event:'start',terminal:'executed',frame:256},closed]};
 assert.doesNotThrow(()=>requireLiveOutcome(good,false));assert.throws(()=>requireLiveOutcome(good,true),error=>{assert.equal(error.code,'cancelled');assert.match(error.message,/after native cleanup/);assert.doesNotMatch(error.message,/before work started/);return true;});
 const early={...good,playbackSucceeded:false,bytes:0,events:[ready,closed]};
 for(const events of [[closed],[ready,closed],[ready,{event:'start',terminal:'cancelled_before_entry',frame:null},{event:'stop',terminal:'unchanged',frame:null},closed]])assert.throws(()=>requireLiveOutcome({...early,events},true),{code:'cancelled'});
 const noProcess={...early,nativeStarted:false,nativeClosed:false,cleanupComplete:false,processReaped:false,receiptValid:false,reason:'cancelled_before_spawn',exitCode:null,events:[]};assert.throws(()=>requireLiveOutcome(noProcess,true),{code:'cancelled'});
 for(const failed of [{...good,playbackSucceeded:false,nativeErrors:['LiveRuntimeFailure'],events:[...good.events,{event:'error',error:'LiveRuntimeFailure'}]},{...good,playbackSucceeded:false,exitCode:2},{...good,playbackSucceeded:false,reason:'pcm_rate_limit'},{...good,playbackSucceeded:false,bytes:1},{...early,reason:'stream_complete'}])assert.throws(()=>requireLiveOutcome(failed,true),{code:'live_failed'});
 for(const field of ['nativeClosed','cleanupComplete','processReaped','receiptValid'])assert.throws(()=>requireLiveOutcome({...good,[field]:false},true),{code:'custody_unknown'});assert.throws(()=>requireLiveOutcome({...good,reason:'receipt_write_failed'},true),{code:'custody_unknown'});
});
