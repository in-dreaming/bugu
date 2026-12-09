/** Real HTTP/operation receipts with SYNTHETIC subprocess protocols only.
 * This is not native DSP, callback timing, browser playback or audible evidence. */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import path from 'node:path';
import {randomUUID} from 'node:crypto';
import {startServer} from '../server.ts';
import {sha256} from '../safety.ts';
import {OperationReceipt} from '../operation_receipt.ts';
import {LIVE_ADMISSION_MS} from '../live_admission.ts';
import {fixtureDirectory} from './test-helpers.mjs';
const pause=ms=>new Promise(r=>setTimeout(r,ms));
// Synthetic fixture infrastructure budget, not a product latency guarantee.
// Preparation includes subprocess setup and durable receipt observation. Live
// semantics below retain their separate original 7s observation budget.
const PREPARATION_OBSERVER_MS=30_000;
function latch(){let resolve;const promise=new Promise(r=>resolve=r);return {promise,resolve};}
let toolPromise;
async function tool(){return toolPromise??= (async()=>{
 const root=await fixtureDirectory('live-http-tool'),script=path.join(root,'synthetic.mjs'),launcher=path.join(root,'synthetic');
 await fs.writeFile(script,`
import fs from 'node:fs';import path from 'node:path';import crypto from 'node:crypto';
const root=path.resolve(process.cwd(),'../../..'),cfg=JSON.parse(fs.readFileSync(root+'/fixture.json')),args=process.argv.slice(2),arg=k=>args[args.indexOf(k)+1],hash=x=>crypto.createHash('sha256').update(x).digest('hex');
const operation=args.includes('--plan')?'preview':args.includes('build-scene')?'build':args.includes('inspect-scene')?'inspect':args.includes('--output-dir')?'runtime':'live';
fs.appendFileSync(root+'/calls.jsonl',JSON.stringify({operation,pid:process.pid,args})+'\\n');
if(operation==='preview'){
 const text=fs.readFileSync(arg('--plan'),'utf8'),plan=JSON.parse(text),d=cfg.draft;
 d.plan_sha256=hash(text);d.document_revision=plan.actions.at(-1).expected_revision;d.dirty=plan.actions.length>1;d.can_undo=d.dirty;if(d.dirty)d.draft_sha256=hash('dirty');process.stdout.write(JSON.stringify(d));
}else if(operation==='build'){fs.mkdirSync('bundle');fs.writeFileSync('bundle/bank.smebank','SYNTHETIC ONLY');}
else if(operation==='runtime'){
 const out=arg('--output-dir');fs.mkdirSync(out);const wav=Buffer.alloc(44);wav.write('RIFF');wav.write('WAVE',8);fs.writeFileSync(out+'/output.wav',wav);fs.writeFileSync(out+'/report.json',JSON.stringify({schema:'bugu.sme.scene-project-report/v1',result:'passed',worker_joined:true,session_closed:true,provider_destroyed:true,shutdown_resources_observed:true,output_sha256:hash(wav)}));
}else if(operation==='live'){
 const emit=e=>process.stderr.write(JSON.stringify(e)+'\\n');
 if(cfg.mode==='missing'){process.exit(0);}
 emit({event:'ready',sample_rate:48000,channels:2,block_frames:256,format:'f32le',initial_only:true,backend:'null_callback'});
 const beforeStart=cfg.mode.includes('before-start');
 if(!beforeStart){emit({event:'start',terminal:'executed',frame:256});process.stdout.write(Buffer.alloc(2048));}
 if(cfg.mode.startsWith('failure-')){emit({event:'error',error:'LiveRuntimeFailure'});process.exitCode=2;}
 if(cfg.mode==='wait'||cfg.mode.endsWith('-wait')){process.stdin.resume();await new Promise(r=>process.stdin.once('end',r));if(!beforeStart)emit({event:'stop',terminal:'executed',frame:512});}
 emit({event:'closed',cleanup_complete:true,worker_joined:true,provider_live:0});
 if(cfg.mode==='tail')process.stderr.write('truncated');
 if(cfg.mode==='invalid')process.stderr.write('null\\n');
 if(cfg.mode==='failure'){emit({event:'error',error:'LiveRuntimeFailure'});process.exitCode=2;}
}
`);
 const source=launcher+'.c';await fs.writeFile(source,`#include <unistd.h>\n#include <stdlib.h>\nint main(int argc,char **argv){char **a=calloc(argc+2,sizeof(char*));a[0]=${JSON.stringify(await fs.realpath(process.execPath))};a[1]=${JSON.stringify(script)};for(int i=1;i<argc;i++)a[i+1]=argv[i];execv(a[0],a);return 127;}\n`);
 const compiled=await promisify(execFile)('/usr/bin/cc',[source,'-O0','-o',launcher]);await fs.writeFile(launcher+'.compile.log',compiled.stdout+compiled.stderr);return {path:launcher,sha256:sha256(await fs.readFile(launcher))};
})();}
async function fixture(t,{mode='complete',profile='v1',build=true,enabled=true}={}){
 const root=await fixtureDirectory('live-http'),project=path.join(root,'project'),workRoot=path.join(root,'work');await fs.mkdir(project);const source='name = "Synthetic Live operation"\n';await fs.writeFile(path.join(project,'project.toml'),source);
 if(profile==='v2')await fs.writeFile(path.join(project,'scene-author-v1.json'),JSON.stringify({schema:'bugu.sme.scene-author/v2'}));
 const draft={schema:'bugu.sme.web-draft/'+profile,base_project_sha256:sha256(source),draft_sha256:sha256(source),plan_sha256:'0'.repeat(64),document_revision:1,dirty:false,can_undo:false,can_redo:false,published:false,validation_status:'not_run',generation:0,scenes:Array.from({length:4},(_,s)=>({id:'scene-'+s,name:'Scene '+s,layers:Array.from({length:4},(_,l)=>({id:`layer-${s}-${l}`,name:'Layer',sound_id:`sound-${s}-${l}`,sound_name:'Sound',path:`media/${s}-${l}.wav`,gain_db:0}))}))};if(profile==='v2')draft.available_sounds=[];
 await fs.writeFile(path.join(root,'fixture.json'),JSON.stringify({mode,draft}));await fs.writeFile(path.join(root,'calls.jsonl'),'');const pin=await tool();
 const server=await startServer({port:0,workRoot,projects:[{id:'original',name:'Original',path:project}],executables:{author:pin,preview:pin,runtime:pin,...(enabled?{initialLive:pin}:{})}});let closed=false;
 const close=async()=>{if(!closed){closed=true;await server.close();}};t.after(close);
 const headers={'X-Bugu-Token':server.token,'Origin':server.origin,'Content-Type':'application/json'};
 async function api(url,body,signal){const r=await fetch(server.origin+url,{headers,signal,method:body===undefined?'GET':'POST',...(body===undefined?{}:{body:JSON.stringify(body)})});return {status:r.status,value:await r.json()};}
 async function terminal(id,{purpose='live',budgetMs=7000}={}){
  const start=performance.now();let last=null,lastError=null;
  while(performance.now()-start<budgetMs){
   const remaining=Math.max(1,Math.ceil(budgetMs-(performance.now()-start)));
   try{const r=await api('/api/operations/'+id,undefined,AbortSignal.timeout(remaining));last={httpStatus:r.status,operation:r.value};
    assert.equal(r.status,200,JSON.stringify(last));
    if(r.value.status!=='running'&&r.value.receiptStatus!=='pending')return r.value;
   }catch(error){lastError={name:error.name,message:error.message};if(error.name!=='TimeoutError'&&error.name!=='AbortError')throw error;break;}
   const remainingAfter=budgetMs-(performance.now()-start);if(remainingAfter>0)await pause(Math.min(10,remainingAfter));
  }
  throw Error('Terminal receipt deadline '+JSON.stringify({id,purpose,budgetMs,elapsedMs:performance.now()-start,last,lastError}));
 }
 const preparedTerminal=async(id,purpose)=>{const value=await terminal(id,{purpose,budgetMs:PREPARATION_OBSERVER_MS});assert.equal(value.status,'succeeded',JSON.stringify(value));assert.equal(value.receiptStatus,'persisted',JSON.stringify(value));return value;};
 const open=await api('/api/sessions',{requestId:'open',projectId:'original'});assert.equal(open.status,202,JSON.stringify(open));let session=(await preparedTerminal(open.value.operationId,'fixture-open')).session;assert.ok(session);
 let built;if(build){built=await api('/api/sessions/'+session.id+'/build',{requestId:'build',expectedRevision:session.revision});built=await preparedTerminal(built.value.operationId,'fixture-build');assert.equal(built.status,'succeeded',JSON.stringify(built));session=built.session;}
 const instanceId=(await api('/api/recovery')).value.instanceId,url='/api/sessions/'+session.id+'/live';
 const body=(patch={})=>({requestId:randomUUID(),instanceId,expectedRevision:session.revision,...patch});
 const admit=async b=>{const r=await api(url,b??body());assert.equal(r.status,202,JSON.stringify(r));assert.equal(r.value.instanceId,instanceId);return r.value.operationId;};
 const stream=(id,extra={})=>fetch(server.origin+'/api/operations/'+id+'/live-stream',{headers:{'X-Bugu-Token':server.token},...extra});
 const calls=async()=> (await fs.readFile(path.join(root,'calls.jsonl'),'utf8')).trim().split('\n').filter(Boolean).map(JSON.parse);
 return {openOperationId:open.value.operationId,root,workRoot,project,server,close,api,terminal,preparedTerminal,session,built,instanceId,url,body,admit,stream,calls};
}
async function released(f,id){const done=await f.terminal(id);assert.equal(done.receiptStatus,'persisted');assert.deepEqual(done.admission,{activeOperationId:null,poisoned:false});assert.equal(done.session.locked,false);const disk=JSON.parse(await fs.readFile(path.join(f.workRoot,'operations',id,'operation.json')));const {admission,...view}=done;assert.deepEqual(disk,view);return done;}

test('admission is native-free, idempotent, exact-bound and locks the ordinary owner until cancel receipt',async t=>{
 const f=await fixture(t),before=await f.calls(),body=f.body(),id=await f.admit(body);assert.equal(await f.admit(body),id);assert.equal(await f.admit({expectedRevision:body.expectedRevision,instanceId:body.instanceId,requestId:body.requestId}),id);assert.deepEqual(await f.calls(),before);
 const running=(await f.api('/api/operations/'+id)).value;assert.equal(running.live.requestId,body.requestId);assert.equal(running.live.instanceId,f.instanceId);assert.equal(running.live.artifactId,f.session.artifact.id);assert.equal(running.live.revision,f.session.revision);assert.equal(Date.parse(running.live.expiresAt)-Date.parse(running.live.admittedAt),15000);assert.equal(running.live.consumedAt,null);assert.equal(running.live.native,null);
 assert.equal((await f.api('/api/sessions/'+f.session.id)).value.operationId,id);
 assert.equal((await f.api(f.url,{...body,expectedRevision:99})).value.error.code,'request_id_conflict');assert.equal((await f.api(f.url,f.body())).value.error.code,'operation_busy');
 assert.equal((await f.api('/api/operations/'+id+'/cancel',{})).status,200);const done=await released(f,id);assert.equal(done.status,'cancelled');assert.equal(done.live.native,null);assert.deepEqual(await f.calls(),before);assert.equal(await f.admit(body),id);assert.equal((await f.stream(id)).status,409);
 const change=await f.api('/api/sessions/'+f.session.id+'/commands',{requestId:'change',expectedRevision:f.session.revision,action:{type:'gain',layerId:'layer-0-0',expectedGainDb:0,gainDb:-6}});assert.equal((await f.terminal(change.value.operationId)).status,'succeeded');assert.equal(await f.admit(body),id);
});
test('every request binding and Live guard reject before admission',async t=>{
 const f=await fixture(t),before=await f.calls(),dirs=await fs.readdir(path.join(f.workRoot,'operations'));
 for(const patch of [{instanceId:'other'},{expectedRevision:999},{requestId:''},{extra:true},...['requestId','instanceId','expectedRevision'].map(k=>({[k]:undefined}))]){const r=await f.api(f.url,f.body(patch));assert.ok(r.status>=400&&r.status<500,JSON.stringify(r));}
 assert.deepEqual(await f.calls(),before);assert.deepEqual(await fs.readdir(path.join(f.workRoot,'operations')),dirs);
 for(const options of [{build:false},{profile:'v2'},{enabled:false}]){const g=await fixture(t,options),n=await g.calls(),r=await g.api(g.url,g.body());assert.equal(r.status,409);assert.deepEqual(await g.calls(),n);}
});
test('one authenticated GET without Origin consumes once and terminal receipt preserves native facts',async t=>{
 const f=await fixture(t),body=f.body(),id=await f.admit(body);
 const denied=await fetch(f.server.origin+'/api/operations/'+id+'/live-stream');assert.equal(denied.status,401);
 const cross=await f.stream(id,{headers:{'X-Bugu-Token':f.server.token,Origin:'https://other.invalid'}});assert.equal(cross.status,403);
 const responses=await Promise.all([f.stream(id),f.stream(id)]);assert.deepEqual(responses.map(r=>r.status).sort(),[200,409]);const response=responses.find(r=>r.status===200);assert.equal(response.headers.get('Content-Type'),'application/x-bugu-live-v1');assert.ok((await response.arrayBuffer()).byteLength>2048);
 const done=await released(f,id);assert.equal(done.status,'succeeded');assert.equal(done.live.native.nativeStarted,true);assert.equal(done.live.native.nativeClosed,true);assert.equal(done.live.native.receiptValid,true);assert.equal(done.live.native.processReaped,true);assert.equal(done.live.native.playbackSucceeded,true);assert.equal((await f.calls()).filter(c=>c.operation==='live').length,1);assert.equal(await f.admit(body),id);assert.equal((await f.stream(id)).status,409);
});
test('Stop while streaming closes native once, then allows a new explicit admission',async t=>{
 const f=await fixture(t,{mode:'wait'}),id=await f.admit(),r=await f.stream(id),reader=r.body.getReader();await reader.read();const draining=(async()=>{while(!(await reader.read()).done){}})();
 await f.api('/api/operations/'+id+'/cancel',{});await draining;const done=await released(f,id);assert.equal(done.status,'cancelled');assert.equal(done.cancelRequested,true);assert.equal(done.live.native.reason,'cancelled');assert.doesNotMatch(JSON.stringify(done.diagnostics),/cancelled before work started/);assert.equal(done.live.native.nativeClosed,true);assert.equal(done.live.native.processReaped,true);
 const next=await f.admit();assert.notEqual(next,id);await f.api('/api/operations/'+next+'/cancel',{});await released(f,next);assert.equal((await f.calls()).filter(c=>c.operation==='live').length,1);
});
test('unconsumed 15s expiry has no native subprocess and cannot be consumed or replayed',async t=>{
 const f=await fixture(t),original=globalThis.setTimeout;let expire;
 t.mock.method(globalThis,'setTimeout',(callback,delay,...args)=>{if(delay===LIVE_ADMISSION_MS){expire=callback;return original(()=>{},60000);}return original(callback,delay,...args);});
 const body=f.body(),id=await f.admit(body),before=await f.calls();assert.ok(expire);expire();const done=await released(f,id);assert.equal(done.status,'failed');assert.ok(done.diagnostics.some(d=>d.code==='live_admission_expired'));assert.equal(done.live.native,null);assert.deepEqual(await f.calls(),before);assert.equal(await f.admit(body),id);assert.equal((await f.stream(id)).status,409);
});
test('server shutdown cancels unconsumed admission without spawning',async t=>{
 const f=await fixture(t),id=await f.admit(),before=await f.calls();await f.close();const done=JSON.parse(await fs.readFile(path.join(f.workRoot,'operations',id,'operation.json')));assert.equal(done.status,'cancelled');assert.equal(done.live.native,null);assert.deepEqual(await f.calls(),before);assert.ok(await fs.stat(path.join(f.workRoot,'shutdown.json')));
});
test('claimed build tamper rejects before spawn, consumes once and releases with a failed receipt',async t=>{
 const f=await fixture(t),id=await f.admit();await fs.appendFile(path.join(f.workRoot,'operations',f.built.id,'bundle','bank.smebank'),'changed');await f.stream(id).catch(()=>{});const done=await released(f,id);assert.equal(done.status,'failed');assert.ok(done.diagnostics.some(d=>d.code==='live_bundle_changed'));assert.equal(done.live.native,null);assert.ok(done.live.consumedAt);assert.equal((await f.calls()).filter(c=>c.operation==='live').length,0);assert.equal((await f.stream(id)).status,409);
});
for(const mode of ['missing','tail','invalid'])test('missing or corrupt native receipt poisons ownership: '+mode,async t=>{
 const f=await fixture(t,{mode}),id=await f.admit();await f.stream(id).then(r=>r.arrayBuffer()).catch(()=>{});const done=await f.terminal(id);assert.equal(done.status,'failed');assert.equal(done.phase,'custody-unknown');assert.equal(done.admission.poisoned,true);assert.equal(done.admission.activeOperationId,id);assert.equal((await f.api(f.url,f.body())).value.error.code,'custody_unknown');
 if(mode!=='missing'){assert.equal(done.live.native.nativeClosed,true);assert.equal(done.live.native.receiptValid,false);}assert.equal(done.live.native.processReaped,true);
});
test('generic native runtime failure is surfaced by name without claiming underrun and may release proven cleanup',async t=>{
 const f=await fixture(t,{mode:'failure'}),id=await f.admit();await f.stream(id).then(r=>r.arrayBuffer()).catch(()=>{});const done=await released(f,id);assert.equal(done.status,'failed');assert.deepEqual(done.live.native.nativeErrors,['LiveRuntimeFailure']);assert.equal(done.live.native.playbackSucceeded,false);assert.equal(done.live.native.exitCode,2);assert.doesNotMatch(JSON.stringify(done),/underrun/i);
});
test('EOF does not release ownership while final receipt is delayed; cancellation wins before release',async t=>{
 const f=await fixture(t),entered=latch(),release=latch(),original=OperationReceipt.prototype.write;let held=false;
 t.mock.method(OperationReceipt.prototype,'write',async function(value){if(value.kind==='initial-live'&&value.status==='succeeded'&&!held){held=true;entered.resolve();await release.promise;}return original.call(this,value);});
 const id=await f.admit(),r=await f.stream(id);await r.arrayBuffer();await entered.promise;
 try{const view=(await f.api('/api/operations/'+id)).value;assert.equal(view.status,'running');assert.equal(view.phase,'saving-receipt');assert.equal(view.admission.activeOperationId,id);assert.equal((await f.api('/api/sessions/'+f.session.id)).value.locked,true);assert.equal((await f.api(f.url,f.body())).value.error.code,'operation_busy');await f.api('/api/operations/'+id+'/cancel',{});await f.api('/api/operations/'+id+'/cancel',{});}finally{release.resolve();}
 const done=await released(f,id);assert.equal(done.status,'cancelled');assert.equal(done.live.native.playbackSucceeded,true);assert.equal(done.cancelRequested,true);
});
test('terminal persistence failure retains evidence and poisons new admission',async t=>{
 const f=await fixture(t),original=OperationReceipt.prototype.write;
 t.mock.method(OperationReceipt.prototype,'write',function(value){if(value.kind==='initial-live'&&value.status!=='running')return Promise.reject(new Error('Injected final receipt failure'));return original.call(this,value);});
 const body=f.body(),id=await f.admit(body);await f.stream(id).then(r=>r.arrayBuffer()).catch(()=>{});const done=await f.terminal(id);assert.equal(done.status,'failed');assert.equal(done.receiptStatus,'failed');assert.equal(done.admission.poisoned,true);assert.equal((await f.api('/api/sessions/'+f.session.id)).value.locked,true);assert.equal(await f.admit(body),id);assert.equal((await f.api(f.url,f.body())).value.error.code,'custody_unknown');
});

test('duplicate lookup and Cancel during directory readiness serialize without spawning',async t=>{
 const f=await fixture(t),entered=latch(),release=latch(),original=fs.mkdir;let delayed=false;
 const mock=t.mock.method(fs,'mkdir',async function(dir,...args){if(!delayed&&String(dir).startsWith(path.join(f.workRoot,'operations')+path.sep)){delayed=true;entered.resolve();await release.promise;}return original.call(this,dir,...args);});
 const {syncBuiltinESMExports}=await import('node:module');syncBuiltinESMExports();t.after(()=>{mock.mock.restore();syncBuiltinESMExports();});
 const body=f.body(),id=await f.admit(body);await entered.promise;const before=await f.calls();assert.equal(await f.admit(body),id);
 const cancel=f.api('/api/operations/'+id+'/cancel',{});
 try{let visible;for(let n=0;n<100;n++){visible=(await f.api('/api/operations/'+id)).value;if(visible.cancelRequested)break;await pause(5);}assert.equal(visible.cancelRequested,true);assert.equal((await f.stream(id)).status,409);await assert.rejects(fs.stat(path.join(f.workRoot,'operations',id)),{code:'ENOENT'});}finally{release.resolve();}
 assert.equal((await cancel).status,200);const done=await released(f,id);assert.equal(done.status,'cancelled');assert.equal(done.live.native,null);assert.deepEqual(await f.calls(),before);
});
test('claim then Stop during preparation never spawns and never permits another GET',async t=>{
 const f=await fixture(t),entered=latch(),release=latch(),original=OperationReceipt.prototype.write;let held=false;
 t.mock.method(OperationReceipt.prototype,'write',async function(value){if(value.kind==='initial-live'&&value.phase==='live-preparing'&&!held){held=true;entered.resolve();await release.promise;}return original.call(this,value);});
 const id=await f.admit(),stream=f.stream(id).then(r=>r.arrayBuffer()).catch(()=>{});await entered.promise;
 try{assert.equal((await f.stream(id)).status,409);assert.equal((await f.api('/api/operations/'+id+'/cancel',{})).status,200);}finally{release.resolve();}
 await stream;const done=await released(f,id);assert.equal(done.status,'cancelled');assert.equal(done.live.native,null);assert.ok(done.live.consumedAt);assert.equal((await f.calls()).filter(c=>c.operation==='live').length,0);
});


async function readUntilLiveEvent(reader,event){
 let partial=Buffer.alloc(0);
 while(true){const row=await reader.read();assert.equal(row.done,false);partial=Buffer.concat([partial,row.value]);let at=0;
  while(partial.length-at>=5){const kind=partial[at],size=partial.readUInt32LE(at+1);if(partial.length-at<5+size)break;const payload=partial.subarray(at+5,at+5+size);at+=5+size;if(kind===2&&JSON.parse(payload).event===event)return;}
  partial=Buffer.from(partial.subarray(at));
 }
}
for(const mode of ['failure-wait','failure-before-start-wait'])test('native fault outranks in-flight Cancel despite healthy cleanup: '+mode,async t=>{
 const f=await fixture(t,{mode}),id=await f.admit(),r=await f.stream(id),reader=r.body.getReader();await readUntilLiveEvent(reader,'error');
 const draining=(async()=>{try{while(!(await reader.read()).done){}}catch{}})();assert.equal((await f.api('/api/operations/'+id+'/cancel',{})).status,200);await draining;
 const done=await released(f,id);assert.equal(done.status,'failed',JSON.stringify(done));assert.equal(done.cancelRequested,true);assert.equal(done.live.native.nativeClosed,true);assert.equal(done.live.native.processReaped,true);assert.equal(done.live.native.receiptValid,true);assert.equal(done.live.native.exitCode,2);assert.equal(done.live.native.playbackSucceeded,false);assert.deepEqual(done.live.native.nativeErrors,['LiveRuntimeFailure']);assert.ok(done.diagnostics.some(d=>d.code==='live_failed'));assert.doesNotMatch(JSON.stringify(done.diagnostics),/cancelled before work started|underrun/i);
});
test('healthy Stop before an executed native Start remains cancelled rather than failed',async t=>{
 const f=await fixture(t,{mode:'before-start-wait'}),id=await f.admit(),r=await f.stream(id),reader=r.body.getReader();await readUntilLiveEvent(reader,'ready');
 const draining=(async()=>{try{while(!(await reader.read()).done){}}catch{}})();assert.equal((await f.api('/api/operations/'+id+'/cancel',{})).status,200);await draining;
 const done=await released(f,id);assert.equal(done.status,'cancelled');assert.equal(done.live.native.nativeStarted,true);assert.equal(done.live.native.playbackSucceeded,false);assert.equal(done.live.native.exitCode,0);assert.deepEqual(done.live.native.nativeErrors,[]);assert.equal(done.live.native.nativeClosed,true);assert.equal(done.live.native.processReaped,true);assert.doesNotMatch(JSON.stringify(done.diagnostics),/cancelled before work started/);
});

test('HTTP cancellation rejects unknown and noncancellable publication kinds without altering ownership',async t=>{
 const f=await fixture(t),id=await f.admit();
 const unknown=await f.api('/api/operations/'+randomUUID()+'/cancel',{});assert.equal(unknown.status,404);assert.equal(unknown.value.error.code,'not_found');
 const closedOpen=await f.api('/api/operations/'+f.openOperationId+'/cancel',{});assert.equal(closedOpen.status,409);assert.equal(closedOpen.value.error.code,'not_cancellable');
 assert.equal((await f.api('/api/operations/'+id)).value.admission.activeOperationId,id);
 assert.equal((await f.api('/api/operations/'+id+'/cancel',{})).status,200);assert.equal((await released(f,id)).status,'cancelled');
});


test('fixture Build preparation waits for durable HTTP completion while receipt ownership stays locked',async t=>{
 const f=await fixture(t,{build:false}),entered=latch(),release=latch(),original=OperationReceipt.prototype.write;let held=false;
 t.mock.method(OperationReceipt.prototype,'write',async function(value){if(value.kind==='build'&&value.status==='succeeded'&&!held){held=true;entered.resolve();await release.promise;}return original.call(this,value);});
 let completed,timer,primary;let returned=false;
 const boundedApi=(url,body)=>f.api(url,body,AbortSignal.timeout(PREPARATION_OBSERVER_MS));
 // All post-hook assertions and awaits release the latch before t.after(close).
 try{
 const built=await boundedApi('/api/sessions/'+f.session.id+'/build',{requestId:'held-preparation-build',expectedRevision:f.session.revision});assert.equal(built.status,202);
 completed=f.preparedTerminal(built.value.operationId,'fixture-held-build').then(value=>{returned=true;return value;});
 // Observe rejection immediately while preserving it for the final assertion.
 void completed.catch(()=>{});
  await Promise.race([entered.promise,new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error('Build terminal receipt hold was not reached')),PREPARATION_OBSERVER_MS);})]);
  const mid=(await boundedApi('/api/operations/'+built.value.operationId)).value;
  assert.equal(mid.status,'running');assert.equal(mid.phase,'saving-receipt');assert.equal(returned,false);
  // Ordinary Build clears the session operation pointer before final persistence.
  // The authoritative mutation barrier is AdmissionGate.reserve, not that UI field.
  const owner=(await boundedApi('/api/sessions/'+f.session.id)).value;
  const callsBefore=await f.calls(),dirsBefore=(await fs.readdir(path.join(f.workRoot,'operations'))).sort();
  const denied=await boundedApi('/api/sessions/'+f.session.id+'/commands',{requestId:'held-build-gain-denied',expectedRevision:owner.revision,action:{type:'gain',layerId:'layer-0-0',expectedGainDb:0,gainDb:-6}});
  assert.equal(denied.status,409);assert.equal(denied.value.error.code,'operation_busy');
  assert.deepEqual((await boundedApi('/api/sessions/'+f.session.id)).value,owner);
  assert.deepEqual(await f.calls(),callsBefore);assert.deepEqual((await fs.readdir(path.join(f.workRoot,'operations'))).sort(),dirsBefore);
  const stillHeld=(await boundedApi('/api/operations/'+built.value.operationId)).value;
  assert.equal(stillHeld.status,'running');assert.equal(stillHeld.phase,'saving-receipt');assert.equal(returned,false);
 }catch(error){primary=error;throw error;}finally{
  clearTimeout(timer);release.resolve();
  // preparedTerminal has its own 30s monotonic deadline and aborts in-flight GETs.
  // Join even when a prior assertion failed; do not replace that primary error.
  if(completed)try{await completed;}catch(error){if(primary)t.diagnostic('Preparation observer cleanup: '+error.message);else throw error;}
 }
 const done=await completed;assert.equal(done.status,'succeeded');assert.equal(done.receiptStatus,'persisted');
 const owner=(await boundedApi('/api/sessions/'+f.session.id)).value;assert.equal(owner.locked,false);assert.equal(owner.operationId,null);
 const disk=JSON.parse(await fs.readFile(path.join(f.workRoot,'operations',done.id,'operation.json')));assert.equal(disk.status,'succeeded');assert.equal(disk.receiptStatus,'persisted');
});
