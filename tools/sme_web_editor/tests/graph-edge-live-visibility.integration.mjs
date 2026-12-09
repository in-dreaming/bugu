/** Visibility-v2 diagnostic-only copy of the frozen ordinary V3 HTTP workload.
 * Records client received-frame timing without changing production server or protocol.
 * This perturbed diagnostic run cannot retrospectively explain an earlier k1 run. */
import assert from 'node:assert/strict';
import {fork,execFile} from 'node:child_process';
import {once} from 'node:events';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {fileURLToPath} from 'node:url';
import {scanTree} from '../safety.ts';
import {parseVisibilitySidecar,VISIBILITY_SIDECAR_MAX_BYTES} from './graph-live-visibility-parser.mjs';
assert.equal(process.argv.length,4,'Usage: graph-edge-live-visibility.integration.mjs NEW_ROOT CONFIG_JSON');
assert.equal(process.env.BUGU_DIAGNOSTIC_RUN_APPROVED,'one-visibility-v2-workload','Explicit coordinator run authorization required');
const root=path.resolve(process.argv[2]);await fs.mkdir(root,{mode:0o700});
const config=JSON.parse(await fs.readFile(process.argv[3],'utf8')),pins=config.executables,fixtures={recipe:config.recipe};
const hash=b=>createHash('sha256').update(b).digest('hex'),delay=()=>new Promise(r=>setTimeout(r,20));
const secrets=[];
const scrub=v=>typeof v==='string'?secrets.reduce((t,key)=>t.replaceAll(key,'[redacted]'),v):Array.isArray(v)?v.map(scrub):v&&typeof v==='object'?Object.fromEntries(Object.entries(v).filter(([k])=>!/token|authorization|cookie|password|secret/i.test(k)).map(([k,x])=>[k,scrub(x)])):v;
const persist=(n,v)=>fs.writeFile(path.join(root,n),JSON.stringify(scrub(v),null,2)+'\n');
const identities={};for(const [role,pin] of Object.entries(pins)){assert.equal(hash(await fs.readFile(pin.path)),pin.sha256);identities[role]=pin;}
const contexts=[],events=[],rejections=[];
// Refuse accidental production execution: this workload requires a separate pinned launcher and diagnostic ELF.
assert.ok(config.diagnostic?.executable&&config.diagnostic?.launcher,'Explicit diagnostic pins required');
assert.deepEqual(pins.graphEdgeLiveV1,config.diagnostic.launcher);
for(const pin of [config.diagnostic.executable,config.diagnostic.launcher]){assert.ok(path.isAbsolute(pin.path));assert.equal((await fs.lstat(pin.path)).isSymbolicLink(),false);assert.equal(hash(await fs.readFile(pin.path)),pin.sha256);}
assert.notEqual(config.diagnostic.executable.path,config.diagnostic.launcher.path);
await persist('diagnostic-pins.json',config.diagnostic);
function traceRecorder(){const rows=[];return {rows,add(kind,fields={}){assert.ok(rows.length<32768,'Diagnostic client trace limit exceeded');rows.push({sequence:rows.length,kind,monotonicNs:process.hrtime.bigint().toString(),...fields});}};}

const sourceFiles=['server.ts','contracts.ts','web/app.ts','graph_edge_live.ts','graph_v3.ts','stem_upload.ts','graph_creation.ts','tests/graph-edge-live-workflow.integration.mjs','tests/graph-edge-live-diagnostic.integration.mjs','tests/graph-live-diagnostic-parser.mjs','tests/graph-edge-live-visibility.integration.mjs','tests/graph-live-visibility-parser.mjs'];
const sourceRoot=fileURLToPath(new URL('../',import.meta.url));
const sourceHashes=async()=>Object.fromEntries(await Promise.all(sourceFiles.map(async p=>[p,hash(await fs.readFile(path.join(sourceRoot,p)))])));
const beforeSource=await sourceHashes();await persist('inputs.json',{pins:identities,fixtures,sourceHashes:beforeSource});
const childEntry=path.join(root,'owner.mjs');
await fs.writeFile(childEntry,`import cp from 'node:child_process';import {syncBuiltinESMExports} from 'node:module';import {readFile} from 'node:fs/promises';import {appendFileSync} from 'node:fs';
const ledger=process.argv[2]+'.process-ledger.jsonl';const record=m=>{appendFileSync(ledger,JSON.stringify(m)+'\\n');process.send(m);};
const native=[],spawn=cp.spawn;cp.spawn=function(command,args,options){const p=spawn.call(this,command,args,options);p.once('spawn',()=>{native.push(p.pid);record({spawn:{pid:p.pid,command,args,cwd:options?.cwd}});});p.once('close',(code,signal)=>record({close:{pid:p.pid,code,signal}}));return p;};syncBuiltinESMExports();
const {startServer}=await import(${JSON.stringify(new URL('../server.ts',import.meta.url).href)});const s=await startServer(JSON.parse(await readFile(process.argv[2],'utf8')));record({owner:{pid:process.pid}});process.send({ready:{origin:s.origin,token:s.token,pid:process.pid}});
process.on('message',async m=>{if(m==='stop'){await s.close();const absent=pid=>{try{process.kill(pid,0);return false;}catch(e){return e.code==='ESRCH';}};process.send({stopped:native.map(pid=>({pid,processAbsent:absent(pid),groupAbsent:absent(-pid)}))});process.disconnect();}});`);
async function launch(name,projects=[],recoverFrom){
 const config={workRoot:path.join(root,name),executables:pins,projects,...(recoverFrom?{recoverFrom}:{})};const configFile=path.join(root,name+'.json');await fs.writeFile(configFile,JSON.stringify(config));
 const child=fork(childEntry,[configFile],{stdio:['ignore','pipe','pipe','ipc']});const messages=[],logs=[];child.stdout.on('data',b=>logs.push(b));child.stderr.on('data',b=>logs.push(b));
 let resolve,reject;const ready=new Promise((a,b)=>{resolve=a;reject=b;});child.on('message',m=>{if(m.ready)resolve(m.ready);else messages.push(m);});child.once('exit',code=>{if(code!==0){void fs.writeFile(path.join(root,name+'-startup.log'),scrub(Buffer.concat(logs).toString()));reject(Error('Owner failed '+code+': '+Buffer.concat(logs).toString()));}});
 let startupTimer;const started=await Promise.race([ready,new Promise((_,reject)=>{startupTimer=setTimeout(()=>{child.kill('SIGKILL');reject(Error('Owner startup timeout'));},30000);})]).finally(()=>clearTimeout(startupTimer));secrets.push(started.token);const c={...started,name,config,messages,closed:false,async stop(){if(c.closed)return;const exit=once(child,'exit');child.send('stop');let cleanupTimer;const [code,signal]=await Promise.race([exit,new Promise((_,reject)=>{cleanupTimer=setTimeout(()=>{child.kill('SIGKILL');reject(Error('Owner cleanup timeout'));},30000);})]).finally(()=>clearTimeout(cleanupTimer));assert.equal(code,0);assert.equal(signal,null);c.closed=true;await fs.writeFile(path.join(root,name+'.log'),scrub(Buffer.concat(logs).toString()));await persist(name+'-processes.json',messages);const stopped=messages.find(m=>m.stopped);assert.ok(stopped);assert.ok(stopped.stopped.every(p=>p.processAbsent&&p.groupAbsent));}};contexts.push(c);c.instanceId=(await api(c,'/api/recovery')).instanceId;return c;
}
async function collectSidecars(){
 const reports=[];
 for(const c of contexts){
  const children=c.messages.filter(m=>m.spawn?.command===config.diagnostic.launcher.path).map(m=>m.spawn);
  for(const child of children){
   const expected='graph-edge-visibility-diagnostic-'+child.pid+'.jsonl',dir=child.cwd;assert.ok(typeof dir==='string'&&dir.startsWith(c.config.workRoot+path.sep));
   const names=(await fs.readdir(dir)).filter(n=>n.startsWith('graph-edge-visibility-diagnostic-'));assert.deepEqual(names,[expected],'Exactly one PID-bound sidecar per exclusive operation cwd');
   const file=path.join(dir,expected),stat=await fs.lstat(file);assert.equal(stat.isSymbolicLink(),false);assert.equal(stat.isFile(),true);assert.equal(stat.mode&0o777,0o600);assert.ok(stat.size>0&&stat.size<=VISIBILITY_SIDECAR_MAX_BYTES);
   const raw=await fs.readFile(file);const parsed=parseVisibilitySidecar(raw,child.pid);assert.ok(c.messages.some(m=>m.close?.pid===child.pid&&m.close.code===0&&m.close.signal===null),'Diagnostic native process must exit normally');
   const op=JSON.parse(await fs.readFile(path.join(dir,'operation.json'),'utf8'));
   if(/^play-[01]$/.test(op.graphLive?.requestId)){const cfg=parsed.visibility.header.config;assert.ok(cfg,'Normal Play must configure selected source handle');const ev=JSON.parse(await fs.readFile(path.join(root,op.graphLive.requestId,'events.json'),'utf8'));const starts=ev.filter(e=>e.event==='start'&&e.terminal==='executed');assert.equal(starts.length,1);const cue=BigInt(starts[0].frame)+96000n;assert.equal(BigInt(cfg.first_cue),cue);assert.equal(BigInt(cfg.window_start),cue-4096n);assert.equal(BigInt(cfg.window_end),cue+512n);assert.equal(parsed.anchor.footer.first_cue,cfg.first_cue);}
   reports.push({operationId:path.basename(dir),pid:child.pid,path:path.relative(root,file),sha256:hash(raw),bytes:raw.length,...parsed});
  }
 }
 await persist('diagnostic-sidecars.json',{schema:'bugu.sme.graph-live-visibility-sidecars/v2',samePidAssociation:'Pinned ELF launcher execs pinned diagnostic ELF; PID and exclusive cwd match durable spawn ledger',sidecars:reports});
 return reports.length;
}
async function api(c,url,body,status=body===undefined?200:202,headers={}){
 const r=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':c.token,...(body===undefined?{}:{Origin:c.origin,'Content-Type':'application/json'}),...headers},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(30000)});const v=await r.json();assert.equal(r.status,status,JSON.stringify(v));if(status>=400){assert.match(r.headers.get('content-type')||'',/^application\/json/);assert.equal(r.headers.get('x-bugu-source-sha256'),null);rejections.push({route:url,status,error:v.error?.code});}return v;
}
async function terminal(c,id){for(let i=0;i<15000;i++){const v=await api(c,'/api/operations/'+id);if(v.status!=='running'){assert.equal(v.status,'succeeded',JSON.stringify(v));events.push({owner:c.name,kind:v.kind,id:v.id});return v;}await delay();}throw Error('Timeout');}
async function op(c,url,body){const v=await api(c,url,body);return terminal(c,v.operationId);}
async function command(c,s,type,values={}){return (await op(c,`/api/sessions/${s.id}/commands`,{requestId:'command-'+events.length,expectedRevision:s.revision,action:{type,...values,...(!['undo','redo'].includes(type)?{expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}:{})}})).session;}


const recipe=JSON.parse(await fs.readFile(config.recipe,'utf8')),inputRoot=path.dirname(config.recipe),inputBefore=await scanTree(inputRoot,20*1024*1024),buffers=[],scenes=[];
for(const scene of recipe.scenes){const stems=[];for(const stem of scene.stems){const bytes=await fs.readFile(path.join(inputRoot,stem.path));assert.equal(bytes.length,768044);buffers.push(bytes);stems.push({name:stem.name,filename:path.basename(stem.path),bytes:bytes.length,sha256:hash(bytes),license:stem.license});}scenes.push({name:scene.name,stems});}
const manifest={schema:'bugu.sme.stem-upload/v1',profile:'graph-v3',scenes};const json=Buffer.from(JSON.stringify(manifest)),header=Buffer.alloc(12);header.write('BUGUSTM1');header.writeUInt32LE(json.length,8);const upload=Buffer.concat([header,json,...buffers]);
await persist('upload-manifest.json',{manifest,sha256:hash(upload)});
const run=(cmd,args)=>new Promise((resolve,reject)=>execFile(cmd,args,{timeout:120000,maxBuffer:1024*1024},(e,stdout,stderr)=>e?reject(Object.assign(e,{stdout,stderr})):resolve({stdout,stderr})));
async function waitFor(fn,label,ms=45000){const until=Date.now()+ms;while(Date.now()<until){const x=await fn();if(x)return x;await delay();}throw Error('Timeout: '+label);}
let summary={status:'running',diagnosticOnly:true,priorRunCausality:'Selected-handle visibility window in this diagnostic round only; cannot retrospectively attribute prior runs or generalize to all layers',limits:['One selected initial edge per Play only','No physical device, browser, performance or full multi-transition Live acceptance']};
try{
 const c=await launch('owner');
 const response=await fetch(c.origin+'/api/projects/from-stems',{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/octet-stream','X-Bugu-Request-Id':'create-graph-live','X-Bugu-Import-Name':'Graph edge Live verification','X-Bugu-Archive-Sha256':hash(upload),'X-Bugu-Archive-Bytes':String(upload.length),'X-Bugu-Instance-Id':c.instanceId},body:upload,signal:AbortSignal.timeout(30000)});const accepted=await response.json();assert.equal(response.status,202,JSON.stringify(accepted));let s=(await terminal(c,accepted.operationId)).session;
 const a=s.draft.states.find(x=>x.id===s.draft.initial_state),layer=a.layers[0];
 s=await command(c,s,'set-layer-gain',{stateId:a.id,segmentId:a.segment_id,layerId:layer.id,expectedGainDb:layer.gain_db,gainDb:-6});
 s=await command(c,s,'add-edge',{edgeId:'live-branch',fromId:a.id,toId:s.draft.states[2].id});
 s=(await op(c,`/api/sessions/${s.id}/save-as`,{requestId:'save-graph-live',expectedRevision:s.revision,name:'Graph Live saved'})).session;
 s=(await op(c,'/api/sessions',{requestId:'reopen-graph-live',projectId:s.projectId})).session;
 const built=await op(c,`/api/sessions/${s.id}/build`,{requestId:'build-graph-live',expectedRevision:s.revision});s=built.session;
 const bundle=path.join(c.config.workRoot,'operations',built.id,'bundle'),bank=path.join(bundle,'bank.smebank'),reference=path.join(root,'independent-reference');
 assert.equal(hash(await fs.readFile(config.reference.path)),config.reference.sha256);await persist('reference-export.json',await run(config.reference.path,['--bank',bank,'--output-dir',reference]));
 const bundleHash=hash(await fs.readFile(bank));const edges=s.draft.edges.filter(e=>e.from===s.draft.initial_state);assert.equal(edges.length,2);

 // Admission never implies native playback; cancellation before stream must spawn nothing.
 await api(c,'/api/operations/00000000-0000-4000-8000-000000000000/cancel',{},404);
 await api(c,'/api/operations/'+accepted.operationId+'/cancel',{},409);
 const preCount=c.messages.filter(x=>x.spawn).length;
 const preBody={requestId:'cancel-before-stream',instanceId:c.instanceId,expectedRevision:s.revision,edgeId:edges[0].id};
 const preRoute=`/api/sessions/${s.id}/graph-edge-live`,pre=await api(c,preRoute,preBody);
 await api(c,'/api/operations/'+pre.operationId+'/cancel',{},200);
 const preFinal=await waitFor(async()=>{const v=await api(c,'/api/operations/'+pre.operationId);return v.status!=='running'&&v;},'native-free cancel');
 assert.equal(preFinal.status,'cancelled');assert.equal(preFinal.receiptStatus,'persisted');assert.equal(preFinal.graphLive.native,null);assert.equal(preFinal.graphLive.consumedAt,null);assert.equal(c.messages.filter(x=>x.spawn).length,preCount);assert.equal(preFinal.admission.poisoned,false);assert.equal(preFinal.admission.activeOperationId,null);assert.deepEqual(await api(c,preRoute,preBody),pre);await persist('cancel-before-stream.json',preFinal);
 for(let index=0;index<edges.length;index++){
  const edge=edges[index],tag='play-'+index,dir=path.join(root,tag);await fs.mkdir(dir);const admission={requestId:tag,instanceId:c.instanceId,expectedRevision:s.revision,edgeId:edge.id},route=`/api/sessions/${s.id}/graph-edge-live`;
  const admitted=await api(c,route,admission);assert.deepEqual(await api(c,route,admission),admitted);const base='/api/operations/'+admitted.operationId;
  const initial=await api(c,base);const body={requestId:'transition-'+index,instanceId:c.instanceId,expectedRevision:s.revision,artifactId:initial.graphLive.artifactId,edgeId:edge.id};
  await api(c,base+'/graph-edge-live-command',body,409);
  const stream=await fetch(c.origin+base+'/graph-live-stream',{headers:{'X-Bugu-Token':c.token},signal:AbortSignal.timeout(45000)});assert.equal(stream.status,200);assert.match(stream.headers.get('content-type'),/^application\/x-bugu-graph-edge-live-v1/);
  const reader=stream.body.getReader(),pcm=[],receipts=[],wire=[],trace=traceRecorder();let pending=Buffer.alloc(0),frames=0,readError,packetSequence=0;
  trace.add('stream_headers',{operationId:admitted.operationId,receivedPcmFrames:0});
  const reading=(async()=>{try{while(true){const {done,value}=await reader.read();if(done)break;const b=Buffer.from(value);wire.push(b);pending=Buffer.concat([pending,b]);while(pending.length>=5){const kind=pending[0],n=pending.readUInt32LE(1);assert.ok(n<=8192);if(pending.length<5+n)break;const payload=pending.subarray(5,5+n);pending=pending.subarray(5+n);if(kind===1){assert.equal(n%8,0);pcm.push(payload);const before=frames;frames+=n/8;trace.add('pcm_packet',{packetSequence:packetSequence++,bytes:n,receivedPcmFramesBefore:before,receivedPcmFramesAfter:frames});}else{assert.equal(kind,2);const event=JSON.parse(payload.toString());receipts.push(event);trace.add('native_event',{packetSequence:packetSequence++,receivedPcmFrames:frames,nativeEventIndex:receipts.length-1,event});}}}assert.equal(pending.length,0);}catch(e){readError=e;}})();
  try{
   await waitFor(()=>{if(readError)throw readError;const start=receipts.find(x=>x.event==='start');return start&&frames>=start.frame+8192;},'actual Start');
   await api(c,base+'/graph-live-stream',undefined,409);
   await api(c,base+'/graph-edge-live-command',{...body,artifactId:'stale-artifact'},409);
   trace.add('transition_post_before',{requestId:body.requestId,receivedPcmFrames:frames,nativeEventCount:receipts.length});
   let commandResponse;try{commandResponse=await api(c,base+'/graph-edge-live-command',body);}catch(error){trace.add('transition_post_error',{requestId:body.requestId,receivedPcmFrames:frames,nativeEventCount:receipts.length,error:String(error)});throw error;}
   trace.add('transition_post_after',{requestId:body.requestId,receivedPcmFrames:frames,nativeEventCount:receipts.length,response:commandResponse});
   await fs.writeFile(path.join(dir,'client-command-timing.json'),JSON.stringify({schema:'bugu.sme.graph-live-client-timing/v1',clock:'process.hrtime.bigint; ordering within this client process only',framesMeaning:'PCM frames already received and parsed by this client, not native command acceptance',records:trace.rows.filter(x=>x.kind.startsWith('transition_post'))},null,2));
   await api(c,base+'/graph-edge-live-command',body);
   await api(c,base+'/graph-edge-live-command',{...body,requestId:'second-command'},409);
   await waitFor(()=>{if(readError)throw readError;const t=receipts.find(x=>x.event==='transition'),settled=receipts.find(x=>x.event==='settled');return t&&settled&&frames>=t.frame+6000+32768;},'transition and target replenishment');
   await api(c,base+'/cancel',{},200);await reading;if(readError)throw readError;
   const final=await waitFor(async()=>{const v=await api(c,base);return v.status!=='running'&&v;},'terminal cleanup');
   const {admission:gateView,...persistedView}=final;assert.deepEqual(JSON.parse(await fs.readFile(path.join(c.config.workRoot,'operations',admitted.operationId,'operation.json'),'utf8')),persistedView);assert.equal(final.receiptStatus,'persisted');assert.equal(final.status,'cancelled',JSON.stringify(final));assert.equal(final.graphLive.command.status,'settled');assert.equal(final.admission.poisoned,false);assert.equal(final.admission.activeOperationId,null);assert.equal(final.graphLive.native.cleanupComplete,true);assert.equal(final.graphLive.native.processReaped,true);assert.deepEqual(final.graphLive.native.nativeErrors,[]);
   assert.equal(final.graphLive.native.bytes,Buffer.concat(pcm).length);assert.equal((await api(c,'/api/sessions/'+s.id)).locked,false);await api(c,base+'/graph-edge-live-command',body);
   await fs.writeFile(path.join(dir,'events.json'),JSON.stringify(receipts,null,2));await fs.writeFile(path.join(dir,'capture.f32le'),Buffer.concat(pcm));await fs.writeFile(path.join(dir,'wire.bin'),Buffer.concat(wire));await fs.writeFile(path.join(dir,'operation.json'),JSON.stringify(final,null,2));
   await persist(tag+'-oracle-process.json',await run('python3',[path.resolve(sourceRoot,'../../scripts/verify_graph_edge_live_pcm.py'),'--reference-dir',reference,'--pcm',path.join(dir,'capture.f32le'),'--events',path.join(dir,'events.json'),'--bank',bank,'--expected-edge',initial.graphLive.edgeNativeId,'--report',path.join(dir,'pcm-report.json')]));
   assert.equal(hash(await fs.readFile(bank)),bundleHash);
  }finally{await api(c,base+'/cancel',{},200).catch(()=>{});await reading;await fs.writeFile(path.join(dir,'client-trace.json'),JSON.stringify({schema:'bugu.sme.graph-live-client-trace/v1',clock:'process.hrtime.bigint; no wall-clock or native-clock equivalence assumed',records:trace.rows},null,2));await fs.writeFile(path.join(dir,'events.json'),JSON.stringify(receipts,null,2));await fs.writeFile(path.join(dir,'capture.f32le'),Buffer.concat(pcm));await fs.writeFile(path.join(dir,'wire.bin'),Buffer.concat(wire));}
 }

 // Independent HTTP Stop/command race: completion is factual, never assumed executed.
 const race=await api(c,`/api/sessions/${s.id}/graph-edge-live`,{requestId:'http-stop-race',instanceId:c.instanceId,expectedRevision:s.revision,edgeId:edges[0].id}),rb='/api/operations/'+race.operationId,rv=await api(c,rb);
 const rs=await fetch(c.origin+rb+'/graph-live-stream',{headers:{'X-Bugu-Token':c.token},signal:AbortSignal.timeout(45000)});assert.equal(rs.status,200);const rr=rs.body.getReader(),raceWire=[];let raceReadError;
 const raceReading=(async()=>{try{for(;;){const x=await rr.read();if(x.done)break;raceWire.push(Buffer.from(x.value));}}catch(e){raceReadError=String(e);}})();
 await waitFor(async()=>(await api(c,rb)).graphLive.started,'race Start');
 const cb={requestId:'race-transition',instanceId:c.instanceId,expectedRevision:s.revision,artifactId:rv.graphLive.artifactId,edgeId:edges[0].id};
 const results=await Promise.allSettled([api(c,rb+'/graph-edge-live-command',cb),api(c,rb+'/cancel',{},200)]);await raceReading;
 const rf=await waitFor(async()=>{const v=await api(c,rb);return v.status!=='running'&&v;},'race cleanup');
 await persist('http-stop-race.json',{results:results.map(x=>x.status==='fulfilled'?x:{status:x.status,reason:String(x.reason)}),operation:rf,readError:raceReadError});await fs.writeFile(path.join(root,'http-stop-race.wire.bin'),Buffer.concat(raceWire));
 assert.equal(rf.admission.poisoned,false);assert.equal(rf.admission.activeOperationId,null);assert.equal(rf.graphLive.native.cleanupComplete,true);assert.equal(rf.graphLive.native.processReaped,true);assert.equal(raceReadError,undefined);
 const rc=rf.graphLive.command;if(results[0].status==='fulfilled')assert.ok(rc,'accepted command must persist');assert.equal(results[1].status,'fulfilled');if(rc)assert.ok(['cancelled-before-send','not-submitted','terminal','settled'].includes(rc.status),JSON.stringify(rc));
 if(rc?.status==='terminal'||rc?.status==='settled')assert.ok(['executed','cancelled_before_entry','unchanged'].includes(rc.terminal));
 for(const pin of [config.diagnostic.executable,config.diagnostic.launcher])assert.equal(hash(await fs.readFile(pin.path)),pin.sha256);
 assert.deepEqual(await sourceHashes(),beforeSource);assert.deepEqual(await scanTree(inputRoot,20*1024*1024),inputBefore);summary={...summary,status:'passed',plays:2,edges:edges.map(e=>e.id),bundleSha256:bundleHash};
}catch(e){summary={...summary,status:'failed',error:String(e),stack:e.stack,stdout:e.stdout,stderr:e.stderr};process.exitCode=1;}finally{for(const c of contexts)try{await c.stop();}catch(e){summary={...summary,status:'failed',cleanupError:String(e)};process.exitCode=1;}for(const c of contexts)await persist(c.name+'-ipc-final.json',c.messages);try{summary.diagnosticSidecars=await collectSidecars();if(summary.status==='passed')assert.equal(summary.diagnosticSidecars,3,'Two Plays and one HTTP race require three sidecars');}catch(error){summary={...summary,status:'failed',sidecarError:String(error)};process.exitCode=1;}await persist('rejections.json',rejections);await persist('summary.json',summary);}
