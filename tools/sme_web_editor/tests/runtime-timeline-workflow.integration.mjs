/** Real HTTP/native saved runtime timeline lifecycle. No browser/device claim.
 * Usage: node runtime-timeline-workflow.integration.mjs FRESH_ROOT PINS_JSON FIXTURES_JSON
 * Follow only AFTER all owners stop with runtime-timeline-workflow.oracles.py REPORT_JSON ORACLE_PIN_JSON.
 */
import assert from 'node:assert/strict';
import {qualifyTimelineUI} from './runtime-timeline-dom-harness.mjs';
import {fork,spawn} from 'node:child_process';
import {readFile,writeFile,mkdir,cp,readdir,lstat,unlink} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';
assert.equal(process.argv.length,5);
const here=path.dirname(fileURLToPath(import.meta.url)),root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(process.argv[3],'utf8')).executables,fixtures=JSON.parse(await readFile(process.argv[4],'utf8'));
const hash=b=>createHash('sha256').update(b).digest('hex'),delay=ms=>new Promise(r=>setTimeout(r,ms));
const readJson=async p=>JSON.parse(await readFile(p,'utf8'));
const persist=(n,v)=>writeFile(path.join(root,n),JSON.stringify(v,null,2)+'\n');
async function tree(dir){const files=[];let bytes=0;async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const file=path.join(d,e.name);if(e.isDirectory())await walk(file);else{assert.ok(e.isFile(),'Evidence inputs must not contain symlinks.');assert.equal((await lstat(file)).nlink,1,'No hard-linked evidence: '+file);const data=await readFile(file);bytes+=data.length;files.push([path.relative(dir,file),hash(data)]);}}}await walk(dir);files.sort((a,b)=>a[0].localeCompare(b[0]));return {sha256:hash(JSON.stringify(files)),bytes,files};}
async function backendIdentity(){const backendNames=(await readdir(path.join(here,'..'))).filter(f=>f.endsWith('.ts')).sort();return {backend:Object.fromEntries(await Promise.all(backendNames.map(async f=>[f,hash(await readFile(path.join(here,'..',f)))]))),web:await tree(path.join(here,'../web')),builder:hash(await readFile(path.join(here,'../build-web.mjs')))};}
const backendBefore=await backendIdentity();
const harnessNames=['runtime-timeline-workflow.integration.mjs','runtime-timeline-workflow.oracles.py','runtime-timeline-dom-harness.mjs','runtime-timeline-ui-harness.mjs','runtime-export-v3.oracles.py','portable-export-v3.oracles.py','media-update-workflow.oracles.py'];
const harnessBefore=Object.fromEntries(await Promise.all(harnessNames.map(async n=>[n,hash(await readFile(path.join(here,n)))])));
await mkdir(path.join(root,'frozen-harnesses'));for(const n of harnessNames)await writeFile(path.join(root,'frozen-harnesses',n),await readFile(path.join(here,n)));
const inputSeals={};for(const profile of ['ordinary','cue'])inputSeals[profile]=await tree(fixtures[profile]);

for(const [role,pin] of Object.entries(pins)){const bytes=await readFile(pin.path);assert.equal(hash(bytes),pin.sha256,role);assert.equal(bytes.subarray(0,4).toString('hex'),'7f454c46');}
assert.ok(pins.mediaUpdateV3);assert.equal(Object.keys(pins).length,10);
for(const profile of ['ordinary','cue']){const j=await readJson(path.join(fixtures[profile],'.sme-v3-history/journal.json'));assert.ok(j.generations.length>0,'Need genuine saved history');}
await persist('input-identities.json',{fixtures,inputSeals,pins,backendBefore,harnessBefore});
const contexts=[],events=[],builds=[],directProcesses=[],guards=[],runtimeExports=[],portableExports=[],uiEvidence=[],reviews=[];let cleanupFailed=false,continuedCatalog=null;
const childEntry=path.join(root,'observed-native-owner.mjs');
await writeFile(childEntry,`import cp from 'node:child_process';
import {syncBuiltinESMExports} from 'node:module';
import {readFile} from 'node:fs/promises';
import fs from 'node:fs/promises';
import path from 'node:path';
// Test-only, next matching inspect write. Every fault is acknowledged and consumed once.
let armed=null,releaseFault=null;
const originalOpen=fs.open,originalRename=fs.rename;
process.on('message',message=>{
 if(message?.armFault){if(armed||releaseFault)throw Error('Cannot overlap fault probes');armed=message.armFault;process.send({faultEvent:{event:'armed',...armed}});}
 if(message?.releaseFault){if(!releaseFault||releaseFault.id!==message.releaseFault)throw Error('Wrong fault release');const release=releaseFault;releaseFault=null;release.resolve();}
 if(message?.abortFault){if(armed?.id===message.abortFault)armed=null;if(releaseFault?.id===message.abortFault){const release=releaseFault;releaseFault=null;release.resolve();}process.send({faultEvent:{event:'aborted',id:message.abortFault}});}
});
async function triggered(file,kind){const fault=armed;armed=null;process.send({faultEvent:{event:'triggered',...fault,file,kind}});await new Promise(resolve=>{releaseFault={id:fault.id,resolve};});process.send({faultEvent:{event:'released',...fault,file,kind}});}
fs.open=async function(file,flags,...rest){if(armed?.kind==='cancel-pause'&&flags==='wx'&&path.basename(String(file))==='runtime-timeline.json')await triggered(String(file),'cancel-pause');return originalOpen.call(this,file,flags,...rest);};
fs.rename=async function(from,to){if(armed?.kind==='receipt-eio'&&path.basename(String(to))==='operation.json'){const value=JSON.parse(await readFile(from,'utf8'));if(value.kind==='inspect-runtime'&&value.status==='succeeded'&&value.receiptStatus==='persisted'&&value.runtimeTimeline){await triggered(String(to),'receipt-eio');const error=new Error('Test-only one-shot final inspection receipt EIO');error.code='EIO';throw error;}}return originalRename.call(this,from,to);};
const observed=[],original=cp.spawn;
cp.spawn=function(command,args,options){const child=original.call(this,command,args,options);child.once('spawn',()=>{observed.push(child.pid);process.send({nativeSpawn:{pid:child.pid,command,args}});});child.once('close',(code,signal)=>process.send({nativeClose:{pid:child.pid,code,signal}}));return child;};
syncBuiltinESMExports();
const {startServer}=await import(${JSON.stringify(new URL('../server.ts',import.meta.url).href)});
const server=await startServer(JSON.parse(await readFile(process.argv[2],'utf8')));
process.send({origin:server.origin,token:server.token,pid:process.pid});
process.on('message',async msg=>{if(msg==='stop'){await server.close();const gone=id=>{try{process.kill(id,0);return false;}catch(e){return e.code==='ESRCH';}};process.send({stopped:true,custody:observed.map(pid=>({pid,pidAbsent:gone(pid),groupAbsent:gone(-pid)}))});process.disconnect();}});
`);

function deadline(promise,ms,label){let timer;return Promise.race([promise,new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error(label)),ms);})]).finally(()=>clearTimeout(timer));}
async function api(c,url,body,status=body===undefined?200:202){const response=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':c.token,...(body===undefined?{}:{Origin:c.origin,'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(15000)});const value=await response.json();assert.equal(response.status,status,`${c.name} ${url}: ${JSON.stringify(value)}`);return value;}
async function launch(name,{recoverFrom,executables=pins,project}={}){
 const config={workRoot:path.join(root,name),executables,projects:project?[{id:'source',name:'Saved original',path:project}]:[],...(recoverFrom?{recoverFrom}:{})};
 const configPath=path.join(root,`${name}-config.json`);await writeFile(configPath,JSON.stringify(config)+'\n');
 const child=fork(childEntry,[configPath],{stdio:['ignore','pipe','pipe','ipc']});let stdout='',stderr='',stopPromise;
 child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);
 const exited=new Promise(resolve=>child.once('exit',(code,signal)=>resolve({code,signal})));
 // Arm readiness synchronously after fork, before any awaited ownership receipt.
 const ready=new Promise((resolve,reject)=>{child.on('message',m=>{if(m?.origin&&m?.token)resolve(m);});child.once('error',reject);});
 ready.catch(()=>{}); // Preserve rejection for the awaited race without an interim unhandled rejection.
 const c={name,config,child,pid:child.pid,nativeSpawns:[],nativeCloses:[],custody:[],faultEvents:[],async stop(){if(stopPromise)return stopPromise;stopPromise=(async()=>{
  if(child.exitCode===null&&child.signalCode===null){assert.ok(child.connected,`Lost IPC owner ${child.pid}; preserve root.`);child.send('stop');const result=await deadline(exited,960000,`Owner ${child.pid} graceful cleanup timed out.`);assert.equal(result.code,0,`${name}: ${JSON.stringify(result)} ${stderr}`);}
  assert.equal(gone(child.pid),true,`Owner ${child.pid} survives exit`);await writeFile(path.join(root,`${name}-stdout.log`),stdout);await writeFile(path.join(root,`${name}-stderr.log`),stderr);
  assert.deepEqual(c.nativeSpawns.map(v=>v.pid).sort((a,b)=>a-b),c.nativeCloses.map(v=>v.pid).sort((a,b)=>a-b),'Every real native process must close before its owner stops');await persist(`${name}-native-processes.json`,{spawned:c.nativeSpawns,closed:c.nativeCloses,custody:c.custody,faultEvents:c.faultEvents,ownerExited:true});
  assert.equal(c.custody.length,c.nativeSpawns.length);assert.ok(c.custody.every(x=>x.pidAbsent&&x.groupAbsent));
  const inventory=await tree(config.workRoot);assert.ok(inventory.bytes<256*1024*1024,`${name} exceeded bounded root`);
  events.push({event:'stopped',name,pid:child.pid,workBytes:inventory.bytes});await persist('events.json',events);
 })();return stopPromise;}};
 child.on('message',m=>{if(m?.nativeSpawn)c.nativeSpawns.push(m.nativeSpawn);if(m?.nativeClose)c.nativeCloses.push(m.nativeClose);if(m?.custody)c.custody=m.custody;if(m?.faultEvent)c.faultEvents.push(m.faultEvent);});
 contexts.push(c);await persist('owners.json',contexts.map(c=>({name:c.name,pid:c.pid,workRoot:c.config.workRoot})));
 Object.assign(c,await deadline(Promise.race([ready,exited.then(r=>{throw Error(`Startup ${name}: ${JSON.stringify(r)} ${stderr}`);})]),30000,`Startup ${name} timed out`));
 c.instanceId=(await api(c,'/api/recovery')).instanceId;events.push({event:'launch',name,pid:c.pid,instanceId:c.instanceId,tokenSha256:hash(c.token)});await persist('events.json',events);return c;
}
async function terminal(c,id,succeeds=true){const until=Date.now()+960000;while(Date.now()<until){const result=await api(c,`/api/operations/${id}`);if(result.status!=='running'&&result.receiptStatus!=='pending'){
 await persist(`${c.name}-${id}.json`,result);events.push({event:'operation',owner:c.name,id,kind:result.kind,status:result.status,phase:result.phase,diagnostics:result.diagnostics});await persist('events.json',events);if(succeeds)assert.equal(result.status,'succeeded',JSON.stringify(result));return result;
 }await delay(50);}throw Error(`Native operation deadline ${id}; retain owner.`);}
const op=async(c,url,body,succeeds=true)=>terminal(c,(await api(c,url,body)).operationId,succeeds);
const durable=async(c,s)=>readJson(path.join(c.config.workRoot,'sessions',`${s.id}.restart.json`));
const semantics=d=>({states:d.states,edges:d.edges,initial:d.initial_state,route:d.route,layout:d.author_layout,cue:d.cue_timing});
async function command(c,s,type,fields={},label=crypto.randomUUID()){return (await op(c,`/api/sessions/${s.id}/commands`,{requestId:label,expectedRevision:s.revision,action:{type,...fields,...(['undo','redo'].includes(type)?{}:{expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256})}})).session;}
const gone=id=>{try{process.kill(id,0);return false;}catch(e){return e.code==='ESRCH';}};
async function direct(args,label){
 const child=spawn(args[0],args.slice(1),{stdio:['ignore','pipe','pipe'],detached:true});let stdout='',stderr='';child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);
 const closed=new Promise((resolve,reject)=>{child.once('error',reject);child.once('close',(code,signal)=>resolve({code,signal}));});let timedOut=false,outcome;try{outcome=await deadline(closed,300000,label+' timeout; preserve evidence');}catch(error){timedOut=true;try{process.kill(-child.pid,'SIGTERM');}catch(e){if(e.code!=='ESRCH')throw e;}try{outcome=await deadline(closed,5000,label+' TERM close timeout');}catch{try{process.kill(-child.pid,'SIGKILL');}catch(e){if(e.code!=='ESRCH')throw e;}outcome=await deadline(closed,5000,label+' KILL close timeout');}}
 await writeFile(path.join(root,label+'.stdout.log'),stdout);await writeFile(path.join(root,label+'.stderr.log'),stderr);
 const receipt={argv:args,pid:child.pid,timedOut,...outcome,pidAbsent:gone(child.pid),groupAbsent:gone(-child.pid)};await persist(label+'-process.json',receipt);assert.equal(timedOut,false,label+' timed out');assert.equal(outcome.code,0,label+': '+stderr);assert.ok(receipt.pidAbsent&&receipt.groupAbsent);directProcesses.push({label,...receipt});await persist('direct-processes.json',directProcesses);return {stdout,receipt};
}

const STATES=['explore','tension','combat','dialogue'];
const STEMS=['harmony','bass','motif','percussion'];
const LAYERS=STATES.flatMap((state,i)=>STEMS.map((stem,j)=>({id:`layer-${i*4+j}-${stem}`,sound:`sound-${i*4+j}-${stem}`,gainDb:i*4+j===1?-12:0,segment:`segment-${i}-${state}`}))).slice(1);
const intent={states:STATES,initial:'tension',counts:[3,4,4,4],layers:LAYERS,cueTicks:[3001,3203,3507,3809],routes:{default:['tension','combat','dialogue','explore','tension','combat','dialogue','explore','tension'],zero:['tension'],custom:['tension','combat','dialogue']},wrongLegalSameLengthRoute:['tension','dialogue','explore'],limits:{ownersSerial:true,workRootBytes:256*1024*1024,savedBuilds:6,ownerNativeCalls:22,freshHandoffConsumers:2,positivePcmOracles:6,negativePcmOracles:1,totalNativeCalls:31},scope:'Actual native HTTP and production DOM/VM workflow; not browser, audible output or performance qualification.'};
await persist('test-intentions.json',intent);
for(const [mode,route] of Object.entries(intent.routes))await persist(mode+'-expected-route.json',route);
await persist('wrong-legal-same-length-route.json',intent.wrongLegalSameLengthRoute);
const stable=id=>{let n=14695981039346656037n;for(const b of Buffer.from(id))n=BigInt.asUintN(64,(n^BigInt(b))*1099511628211n);return n.toString(16).padStart(16,'0');};
const body=(s,id)=>({requestId:id,expectedRevision:s.revision,artifactId:s.artifact?.id??'no-current-artifact',expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});
const facts=s=>JSON.stringify({projectId:s.projectId,revision:s.revision,actionCount:s.actionCount,generation:s.generation,saved:s.saved,draft:s.draft});
const durableFacts=d=>({project:d.project,revision:d.revision,draftHash:d.draftHash,dirty:d.dirty,generation:d.generation,plan:d.plan,v3:d.v3});
async function download(c,url){const r=await fetch(c.origin+url,{headers:{'X-Bugu-Token':c.token}});assert.equal(r.status,200);return Buffer.from(await r.arrayBuffer());}
async function reject(c,s,label,changes={}){
 const before=await api(c,`/api/sessions/${s.id}`),n=c.nativeSpawns.length;
 const r=await fetch(c.origin+`/api/sessions/${s.id}/inspect-runtime`,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/json'},body:JSON.stringify({...body(s,'guard-'+hash(label).slice(0,24)),...changes})}),v=await r.json();
 if(r.status===202){const t=await terminal(c,v.operationId,false);assert.equal(t.status,'failed',label);assert.equal(t.runtimeTimeline,undefined,label);}else {assert.ok([400,409,422].includes(r.status),label+': '+JSON.stringify(v));assert.notEqual(v.error?.code,'invalid_id',label);}
 assert.equal(c.nativeSpawns.length,n,'Inspection must not spawn native');assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);
 guards.push({label,status:r.status,code:v.error?.code??'failed-operation',noNativeWork:true,unchangedSession:true});await persist('guards.json',guards);
}
async function build(c,s,profile,mode){
 const route=intent.routes[mode],name=profile+'-'+mode,before=facts(s),n=c.nativeSpawns.length;
 assert.equal(s.draft.initial_state,intent.initial);assert.deepEqual(s.draft.states.map(st=>st.layers.length),intent.counts);assert.deepEqual(s.draft.states.flatMap(st=>st.layers.map(l=>({id:l.id,sound:l.sound_id,gainDb:l.gain_db,segment:st.segment_id}))),intent.layers);
 const request={requestId:name,expectedRevision:s.revision,...(mode!=='default'?{route:{stateIds:route,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}}:{})};
 const accepted=await api(c,`/api/sessions/${s.id}/build`,request);assert.equal((await api(c,`/api/sessions/${s.id}/build`,request)).operationId,accepted.operationId);
 const r=await terminal(c,accepted.operationId),dir=path.join(c.config.workRoot,'operations',r.id);assert.equal(facts(r.session),before);assert.equal(c.nativeSpawns.length-n,mode==='default'?2:3);
 const a=r.artifact;assert.deepEqual(a.routeAudition.stateIds,route);assert.equal(a.routeAudition.mode,mode==='default'?'default':'custom');
 const raw=await readJson(path.join(dir,'render/report.json'));assert.equal(raw.result,'passed');assert.deepEqual(raw.route_state_ids,route.map(stable));assert.equal(raw.initial_state_id,stable(intent.initial));
 const wav=await download(c,a.url);assert.equal(hash(wav),a.sha256);assert.equal(wav.length,44+4*raw.rendered_frames);
 const b={name,profile,mode,operationId:r.id,project:path.join(dir,'input-project'),bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute:path.join(root,mode+'-expected-route.json'),intendedStateIds:route,expectedStateTrackCounts:intent.counts,expectedLayers:intent.layers,...(profile==='cue'?{expectedExitTicks:intent.cueTicks}:{}),sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,wavSha256:a.sha256,routeAudition:a.routeAudition,session:r.session};
 builds.push(b);await persist('builds-progress.json',builds);return {s:r.session,b};
}
async function inspect(c,s,b){
 const n=c.nativeSpawns.length,before=await api(c,`/api/sessions/${s.id}`),disk=await durable(c,s),sourceTree=await tree(disk.project.path),wavBefore=hash(await readFile(path.join(b.render,'output.wav')));
 const request=body(s,'inspect-'+b.name),url=`/api/sessions/${s.id}/inspect-runtime`,accepted=await api(c,url,request);assert.equal((await api(c,url,request)).operationId,accepted.operationId);
 const r=await terminal(c,accepted.operationId);assert.equal(r.kind,'inspect-runtime');assert.ok(r.runtimeTimeline);assert.equal(r.receiptStatus,'persisted');assert.equal((await api(c,url,request)).operationId,r.id);
 assert.equal(c.nativeSpawns.length,n);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.deepEqual(durableFacts(await durable(c,s)),durableFacts(disk));assert.deepEqual(await tree(disk.project.path),sourceTree);assert.equal(hash(await readFile(path.join(b.render,'output.wav'))),wavBefore);
 const output=path.join(root,b.name+'-timeline.json');await persist(path.basename(output),r.runtimeTimeline);const evidence={name:b.name,operationId:r.id,output,operation:r,session:s,build:b,sourceTreeSha256:sourceTree.sha256,noNativeWork:true,unchangedSourceHistoryWav:true};reviews.push(evidence);await persist('reviews.json',reviews);return r;
}
async function tamper(c,s,b,review,file,label,replace){
 const original=await readFile(file);try{await writeFile(file,replace?replace(original):Buffer.concat([original,Buffer.from(' ')]));await reject(c,s,label);const old=await api(c,`/api/operations/${review.id}`);assert.equal(old.runtimeTimeline,undefined,'Old projection must be rechecked: '+label);}finally{await writeFile(file,original);}assert.equal(hash(await readFile(file)),hash(original));
}
async function retainedReviewTamper(c,s,b,r,file,label){
 const original=await readFile(file),before=await api(c,`/api/sessions/${s.id}`),n=c.nativeSpawns.length;
 try{await writeFile(file,Buffer.concat([original,Buffer.from(' ')]));const old=await api(c,`/api/operations/${r.id}`);assert.equal(old.runtimeTimeline,undefined,label);assert.ok(old.diagnostics.some(d=>d.code==='runtime_timeline_unavailable'));}finally{await writeFile(file,original);}
 assert.equal(c.nativeSpawns.length,n);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.ok((await api(c,`/api/operations/${r.id}`)).runtimeTimeline,'Restored exact bytes become re-verifiable');guards.push({label,noNativeWork:true,oldProjectionSuppressed:true,exactRestorationVerified:true});await persist('guards.json',guards);
}
async function waitFault(c,id,event){const until=Date.now()+30000;while(Date.now()<until){const found=c.faultEvents.find(x=>x.id===id&&x.event===event);if(found)return found;await delay(10);}throw Error('Fault probe did not reach '+event+' '+id);}
async function lifecycleFault(c,s,b,kind){
 const id=crypto.randomUUID(),before=await api(c,`/api/sessions/${s.id}`),disk=durableFacts(await durable(c,s)),source=await tree((await durable(c,s)).project.path),wav=hash(await readFile(path.join(b.render,'output.wav'))),n=c.nativeSpawns.length;
 c.child.send({armFault:{id,kind}});await waitFault(c,id,'armed');let released=false,accepted;
 try{
  accepted=await api(c,`/api/sessions/${s.id}/inspect-runtime`,body(s,'fault-'+id));const triggered=await waitFault(c,id,'triggered');assert.equal(path.dirname(triggered.file),path.join(c.config.workRoot,'operations',accepted.operationId));assert.equal(path.basename(triggered.file),kind==='cancel-pause'?'runtime-timeline.json':'operation.json');
  const pending=await api(c,`/api/operations/${accepted.operationId}`);assert.equal(pending.runtimeTimeline,undefined);assert.equal(pending.status,'running');if(kind==='receipt-eio'){assert.equal(pending.phase,'saving-receipt');assert.equal(pending.cancellable,false);}
  if(kind==='cancel-pause'){const cancelled=await api(c,`/api/operations/${accepted.operationId}/cancel`,{},200);assert.equal(cancelled.cancelRequested,true);assert.equal(cancelled.runtimeTimeline,undefined);}
  c.child.send({releaseFault:id});released=true;await waitFault(c,id,'released');const result=await terminal(c,accepted.operationId,false);assert.equal(result.status,kind==='cancel-pause'?'cancelled':'failed');assert.equal(result.runtimeTimeline,undefined);assert.equal(result.receiptStatus,kind==='cancel-pause'?'persisted':'failed');
  if(kind==='receipt-eio')assert.ok(result.diagnostics.some(d=>d.code==='receipt_persistence_failed'));
  const stored=await readJson(path.join(c.config.workRoot,'operations',result.id,'operation.json'));assert.equal(stored.runtimeTimeline,undefined);assert.equal(stored.status,result.status);assert.equal(c.faultEvents.filter(x=>x.id===id&&x.event==='triggered').length,1);assert.equal(c.nativeSpawns.length,n);
  assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.deepEqual(durableFacts(await durable(c,s)),disk);assert.deepEqual(await tree((await durable(c,s)).project.path),source);assert.equal(hash(await readFile(path.join(b.render,'output.wav'))),wav);
  const restored=await op(c,`/api/sessions/${s.id}/inspect-runtime`,body(s,'after-'+id));assert.ok(restored.runtimeTimeline);assert.equal(c.nativeSpawns.length,n);guards.push({label:b.name+'-'+kind,testOnlyOneShotFsInstrumentation:true,matchedOperation:accepted.operationId,triggeredExactlyOnce:true,hiddenWhilePending:true,finalStatus:result.status,receiptStatus:result.receiptStatus,noNativeWork:true,sourceHistoryWavUnchanged:true,freshInspectionRecovered:true});await persist('guards.json',guards);
 }finally{if(!released){c.child.send({abortFault:id});await waitFault(c,id,'aborted');}}
}
async function handoffs(c,s,b){
 const n=c.nativeSpawns.length;
 for(const type of ['runtime','portable']){
  const endpoint=type==='runtime'?'export-runtime':'export',r=await op(c,`/api/sessions/${s.id}/${endpoint}`,body(s,b.name+'-'+type)),e=type==='runtime'?r.runtimeExport:r.portableExport,bytes=await download(c,e.url);assert.equal(hash(bytes),e.sha256);assert.equal(bytes.length,e.bytes);assert.equal(bytes.includes(Buffer.from(c.token)),false);
  const zip=path.join(root,b.name+'-'+type+'.zip');await writeFile(zip,bytes);const entry={name:b.name,zip,extract:path.join(root,b.name+'-'+type+'-extracted'),sourceProject:(await durable(c,s)).project.path,build:b,wav:path.join(b.render,'output.wav'),session:s,export:e,pins,forbidden:[root,fixtures.ordinary,fixtures.cue,pins.projectV3.path,c.token]},inputPath=path.join(root,b.name+'-'+type+'-inspection-input.json');await persist(path.basename(inputPath),entry);(type==='runtime'?runtimeExports:portableExports).push({inputPath,...entry,forbidden:entry.forbidden.filter(x=>x!==c.token)});
 }
 assert.equal(c.nativeSpawns.length,n);await persist('handoffs.json',{runtimeExports,portableExports});
}
try{
 for(const profile of ['ordinary','cue']){
  const owned=path.join(root,profile+'-source');await cp(fixtures[profile],owned,{recursive:true,errorOnExist:true});const sealed=await tree(owned),c=await launch(profile+'-owner',{project:owned});
  assert.equal((await api(c,'/api/bootstrap')).capabilities.runtimeTimelineV1,true);
  let s=(await op(c,'/api/sessions',{projectId:'source',requestId:'open'})).session;assert.equal(c.nativeSpawns.length,2);await reject(c,s,profile+'-no-build');let prior;
  for(const mode of ['default','zero','custom']){
   const built=await build(c,s,profile,mode);s=built.s;const b=built.b;
   if(prior){const old=await api(c,`/api/operations/${prior.id}`);assert.equal(old.runtimeTimeline,undefined,'Rebuild retires older projection');}
   const r=await inspect(c,s,b);prior=r;
   for(const [label,patch] of [['revision',{expectedRevision:s.revision+1}],['source',{expectedSourceSha256:'0'.repeat(64)}],['policy',{expectedPolicySha256:'0'.repeat(64)}],['artifact',{artifactId:'00000000-0000-0000-0000-000000000000'}],['path',{reportPath:'/tmp/untrusted-report.json'}],['raw',{rawReport:{}}],['route',{route:intent.wrongLegalSameLengthRoute}]])await reject(c,s,b.name+'-'+label,patch);
   await reject(c,s,b.name+'-request-collision',{...body(s,'inspect-'+b.name),expectedRevision:s.revision+1});
   const n=c.nativeSpawns.length,ui=await qualifyTimelineUI(c,s,r.runtimeTimeline,{repeat:mode==='default',custom:mode!=='default'});assert.equal(c.nativeSpawns.length,n);uiEvidence.push({name:b.name,...ui});await persist('ui-evidence.json',uiEvidence);
   if(mode==='custom'){
    if(profile==='ordinary')for(const kind of ['cancel-pause','receipt-eio'])await lifecycleFault(c,s,b,kind);
    for(const [directory,file] of [[r.id,'runtime-timeline.json'],[r.id,'operation.json'],[b.operationId,'operation.json']])await retainedReviewTamper(c,s,b,r,path.join(c.config.workRoot,'operations',directory,file),b.name+'-retained-'+directory+'-'+file);
    for(const file of ['report.json','artifacts.json','script.json','bundle-manifest.json','scene-policy.json','preview-provenance.json'])await tamper(c,s,b,r,path.join(b.render,file),b.name+'-changed-'+file);
    const extra=path.join(b.render,'unlisted-extra.txt');try{await writeFile(extra,'must not be trusted\n');await reject(c,s,b.name+'-unexpected-output');assert.equal((await api(c,`/api/operations/${r.id}`)).runtimeTimeline,undefined);}finally{await unlink(extra);}
    await handoffs(c,s,b);
   }
  }
  const before=s,n=c.nativeSpawns.length;s=await command(c,s,'set-initial-state',{expectedInitialStateId:'tension',initialStateId:'combat'},profile+'-edit');assert.equal(c.nativeSpawns.length,n+1);assert.equal(s.artifact,null);assert.equal((await api(c,`/api/operations/${prior.id}`)).runtimeTimeline,undefined);await reject(c,s,profile+'-dirty',body(before,profile+'-old-artifact-after-edit'));assert.deepEqual(await tree(owned),sealed);assert.equal(c.nativeSpawns.length,11);await c.stop();
  const restarted=await launch(profile+'-restart',{recoverFrom:c.config.workRoot});const oldResponse=await fetch(restarted.origin+`/api/operations/${prior.id}`,{headers:{'X-Bugu-Token':restarted.token}}),old=await oldResponse.json();assert.ok([200,404].includes(oldResponse.status));assert.equal(old.runtimeTimeline,undefined,'Restart never restores current projection');assert.equal(restarted.nativeSpawns.length,0);guards.push({label:profile+'-restart-no-old-review',noNativeWork:true,httpStatus:oldResponse.status});await restarted.stop();
 }
 for(const profile of ['ordinary','cue'])assert.deepEqual(await tree(fixtures[profile]),inputSeals[profile]);assert.deepEqual(await backendIdentity(),backendBefore);for(const [role,pin] of Object.entries(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256,role);for(const n of harnessNames)assert.equal(hash(await readFile(path.join(here,n))),harnessBefore[n]);
 const count=contexts.reduce((n,c)=>n+c.nativeSpawns.length,0);assert.equal(count,22);assert.equal(builds.length,6);
 await persist('report.json',{status:'passed',fixtures,inputSeals,pins,builds,reviews,runtimeExports,portableExports,guards,uiEvidence,events,allOwnersAndNativeClosedAndAbsent:true,ownerCount:contexts.length,productionNativeInvocations:count,independentPcmOracleRun:false,limitations:['Receipt cancellation/finalization probes use test-only synthetic filesystem pause/EIO; not real storage failure or native cancellation','Production app and renderer in HTTP-backed DOM/VM, not actual browser layout, download or seek implementation','Independent PCM oracle separate; start/stop boundaries excluded','Recorded report settlement is not a fresh per-action retirement observation; comparison windows are not audible lifetime','No failed-Build, Live, physical-device or performance qualification']});
}catch(e){await persist('failure.json',{message:String(e),stack:e.stack,events,builds,guards,uiEvidence});throw e;}finally{for(const c of contexts){try{await c.stop();}catch(e){cleanupFailed=true;await persist(c.name+'-cleanup-failure.json',{message:String(e)});}}if(cleanupFailed)process.exitCode=1;}
