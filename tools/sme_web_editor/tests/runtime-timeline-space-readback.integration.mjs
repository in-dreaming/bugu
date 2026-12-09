/** Real HTTP/native saved runtime timeline readback lifecycle. No browser/device claim.
 * Usage: node runtime-timeline-space-readback.integration.mjs FRESH_ROOT PINS_JSON FIXTURES_JSON
 * Exactly ten native calls, two Builds, no compiler or independent PCM oracle.
 */
import assert from 'node:assert/strict';
import {qualifyTimelineUI} from './runtime-timeline-dom-harness.mjs';
import {fork,spawn} from 'node:child_process';
import {readFile,writeFile,mkdir,cp,readdir,lstat} from 'node:fs/promises';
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
const harnessNames=['runtime-timeline-space-readback.integration.mjs','runtime-timeline-dom-harness.mjs','runtime-timeline-ui-harness.mjs'];
const harnessBefore=Object.fromEntries(await Promise.all(harnessNames.map(async n=>[n,hash(await readFile(path.join(here,n)))])));
await mkdir(path.join(root,'frozen-harnesses'));for(const n of harnessNames)await writeFile(path.join(root,'frozen-harnesses',n),await readFile(path.join(here,n)));
const inputSeals={};for(const profile of ['ordinary','cue'])inputSeals[profile]=await tree(fixtures[profile]);

for(const [role,pin] of Object.entries(pins)){const bytes=await readFile(pin.path);assert.equal(hash(bytes),pin.sha256,role);assert.equal(bytes.subarray(0,4).toString('hex'),'7f454c46');}
assert.ok(pins.mediaUpdateV3);assert.equal(Object.keys(pins).length,10);
for(const profile of ['ordinary','cue']){const j=await readJson(path.join(fixtures[profile],'.sme-v3-history/journal.json'));assert.ok(j.generations.length>0,'Need genuine saved history');}
await persist('input-identities.json',{fixtures,inputSeals,pins,backendBefore,harnessBefore});
const contexts=[],events=[],builds=[],directProcesses=[],guards=[],uiEvidence=[];let cleanupFailed=false,continuedCatalog=null;
const childEntry=path.join(root,'observed-native-owner.mjs');
await writeFile(childEntry,`import cp from 'node:child_process';
import {syncBuiltinESMExports} from 'node:module';
import {readFile} from 'node:fs/promises';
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
 const c={name,config,child,pid:child.pid,nativeSpawns:[],nativeCloses:[],custody:[],async stop(){if(stopPromise)return stopPromise;stopPromise=(async()=>{
  if(child.exitCode===null&&child.signalCode===null){assert.ok(child.connected,`Lost IPC owner ${child.pid}; preserve root.`);child.send('stop');const result=await deadline(exited,960000,`Owner ${child.pid} graceful cleanup timed out.`);assert.equal(result.code,0,`${name}: ${JSON.stringify(result)} ${stderr}`);}
  assert.equal(gone(child.pid),true,`Owner ${child.pid} survives exit`);await writeFile(path.join(root,`${name}-stdout.log`),stdout);await writeFile(path.join(root,`${name}-stderr.log`),stderr);
  assert.deepEqual(c.nativeSpawns.map(v=>v.pid).sort((a,b)=>a-b),c.nativeCloses.map(v=>v.pid).sort((a,b)=>a-b),'Every real native process must close before its owner stops');await persist(`${name}-native-processes.json`,{spawned:c.nativeSpawns,closed:c.nativeCloses,custody:c.custody,ownerExited:true});
  assert.equal(c.custody.length,c.nativeSpawns.length);assert.ok(c.custody.every(x=>x.pidAbsent&&x.groupAbsent));
  const inventory=await tree(config.workRoot);assert.ok(inventory.bytes<256*1024*1024,`${name} exceeded bounded root`);
  events.push({event:'stopped',name,pid:child.pid,workBytes:inventory.bytes});await persist('events.json',events);
 })();return stopPromise;}};
 child.on('message',m=>{if(m?.nativeSpawn)c.nativeSpawns.push(m.nativeSpawn);if(m?.nativeClose)c.nativeCloses.push(m.nativeClose);if(m?.custody)c.custody=m.custody;});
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
assert.ok(fixtures.declarations,'Readback requires independently audited downloaded package declarations.');
for(const profile of ['ordinary','cue']){
 const d=fixtures.declarations[profile];assert.ok(d&&/^[0-9a-f]{64}$/.test(d.portableSha256));assert.equal(d.initialState,'tension');assert.deepEqual(d.route,['tension','combat','dialogue']);assert.equal(d.sources.length,16);assert.equal(new Set(d.sources.map(x=>x.path)).size,16);
 assert.equal(hash(await readFile(path.join(fixtures[profile],'project.toml'))),d.sourceSha256);assert.equal(hash(await readFile(path.join(fixtures[profile],'author-spec.json'))),d.policySha256);
 for(const row of d.sources){assert.ok(typeof row.path==='string'&&!path.isAbsolute(row.path)&&!row.path.split('/').includes('..'));const bytes=await readFile(path.join(fixtures[profile],row.path));assert.equal(bytes.length,row.bytes);assert.equal(hash(bytes),row.sha256);}
}
const intent={initial:'tension',counts:[3,4,4,4],route:['tension','combat','dialogue'],nativeCalls:10,savedBuilds:2,scope:'Post-Space-readback restored source/tools HTTP + production DOM/VM only; no new PCM oracle, compilation, browser or device claim.'};await persist('test-intentions.json',intent);
const stable=id=>{let n=14695981039346656037n;for(const b of Buffer.from(id))n=BigInt.asUintN(64,(n^BigInt(b))*1099511628211n);return n.toString(16).padStart(16,'0');};
try{
 for(const profile of ['ordinary','cue']){
  const c=await launch(profile+'-readback-owner',{project:fixtures[profile]});assert.equal((await api(c,'/api/bootstrap')).capabilities.runtimeTimelineV1,true);let s=(await op(c,'/api/sessions',{projectId:'source',requestId:'open'})).session;assert.equal(c.nativeSpawns.length,2);assert.equal(s.draft.initial_state,intent.initial);assert.deepEqual(s.draft.states.map(st=>st.layers.length),intent.counts);const declared=fixtures.declarations[profile];assert.equal(s.draft.draft_sha256,declared.sourceSha256);assert.equal(s.draft.policy_sha256,declared.policySha256);
  const result=await op(c,`/api/sessions/${s.id}/build`,{requestId:'custom',expectedRevision:s.revision,route:{stateIds:intent.route,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}});s=result.session;assert.equal(c.nativeSpawns.length,5);assert.deepEqual(s.artifact.routeAudition.stateIds,intent.route);
  const inspection=await op(c,`/api/sessions/${s.id}/inspect-runtime`,{requestId:'inspect',expectedRevision:s.revision,artifactId:s.artifact.id,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});const v=inspection.runtimeTimeline;assert.ok(v);for(const key of ['artifactSha256','reportSha256','routeBindingSha256'])assert.equal(v[key],declared[key]);assert.equal(v.projectV3Sha256,pins.projectV3.sha256);assert.equal(v.runtimeV3Sha256,pins.runtimeV3.sha256);assert.equal(inspection.receiptStatus,'persisted');assert.equal(c.nativeSpawns.length,5);
  const render=path.join(c.config.workRoot,'operations',result.id,'render'),raw=await readJson(path.join(render,'report.json')),wav=await readFile(path.join(render,'output.wav'));assert.deepEqual(raw.route_state_ids,intent.route.map(stable));assert.equal(v.reportSha256,hash(await readFile(path.join(render,'report.json'))));assert.equal(v.artifactSha256,hash(wav));assert.equal(v.renderedFrames,(wav.length-44)/4);assert.deepEqual(v.occurrences.map(o=>o.stateId),intent.route);assert.deepEqual(v.occurrences.map(o=>o.entryFrame),raw.stages.map(o=>o.entry_frame));assert.deepEqual(v.requests.map(r=>[r.submittedFrame,r.acceptedRenderFrame,r.acceptedControlTick,r.effectiveFrame,r.terminalObservedFrame,r.settledFrame]),raw.requests.map(r=>[r.submitted_frame,r.accepted_render_frame,r.accepted_control_tick,r.effective_frame,r.terminal_observed_frame,r.settled_frame]));
  const ui=await qualifyTimelineUI(c,s,v,{repeat:false,custom:true});uiEvidence.push({profile,...ui});assert.equal(c.nativeSpawns.length,5);const record={profile,sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,artifactSha256:v.artifactSha256,reportSha256:v.reportSha256,routeBindingSha256:v.routeBindingSha256,projectV3Sha256:v.projectV3Sha256,runtimeV3Sha256:v.runtimeV3Sha256};builds.push(record);await persist(profile+'-timeline.json',v);await persist('progress.json',{builds,uiEvidence});await c.stop();
 }
 for(const profile of ['ordinary','cue'])assert.deepEqual(await tree(fixtures[profile]),inputSeals[profile]);assert.deepEqual(await backendIdentity(),backendBefore);for(const [role,pin] of Object.entries(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256,role);for(const n of harnessNames)assert.equal(hash(await readFile(path.join(here,n))),harnessBefore[n]);assert.equal(contexts.reduce((n,c)=>n+c.nativeSpawns.length,0),10);
 await persist('report.json',{status:'passed',builds,uiEvidence,events,nativeCalls:10,savedBuilds:2,allOwnersAndNativeClosedAndAbsent:true,inputSeals,packageDeclarations:fixtures.declarations,backendBefore,harnessBefore,scope:intent.scope});
}catch(e){await persist('failure.json',{message:String(e),stack:e.stack,events,builds,uiEvidence});throw e;}finally{for(const c of contexts){try{await c.stop();}catch(e){cleanupFailed=true;await persist(c.name+'-cleanup-failure.json',{message:String(e)});}}if(cleanupFailed)process.exitCode=1;}
