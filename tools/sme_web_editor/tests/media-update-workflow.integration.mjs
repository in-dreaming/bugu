/** Real HTTP/native single media update lifecycle. No browser/device claim.
 * Usage: node media-update-workflow.integration.mjs FRESH_ROOT PINS_JSON FIXTURES_JSON
 * Follow only AFTER all owners stop with media-update-workflow.oracles.py REPORT ORACLE_PIN.
 */
import assert from 'node:assert/strict';
import {loadCatalog} from '../restart.ts';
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
async function backendIdentity(){const backendNames=(await readdir(path.join(here,'..'))).filter(f=>f.endsWith('.ts')).sort();return Object.fromEntries(await Promise.all(backendNames.map(async f=>[f,hash(await readFile(path.join(here,'..',f)))])));}
const backendBefore=await backendIdentity();
const harnessNames=['media-update-workflow.integration.mjs','media-update-workflow.oracles.py'];
const harnessBefore=Object.fromEntries(await Promise.all(harnessNames.map(async n=>[n,hash(await readFile(path.join(here,n)))])));
await mkdir(path.join(root,'frozen-harnesses'));for(const n of harnessNames)await writeFile(path.join(root,'frozen-harnesses',n),await readFile(path.join(here,n)));
const inputSeals={};for(const profile of ['ordinary','cue'])inputSeals[profile]=await tree(fixtures[profile]);
inputSeals.replacement=hash(await readFile(fixtures.replacement));inputSeals.oldZip=hash(await readFile(fixtures.oldZip));
for(const [role,pin] of Object.entries(pins)){const bytes=await readFile(pin.path);assert.equal(hash(bytes),pin.sha256,role);assert.equal(bytes.subarray(0,4).toString('hex'),'7f454c46');}
assert.ok(pins.mediaUpdateV3);assert.equal(Object.keys(pins).length,10);
for(const profile of ['ordinary','cue']){const j=await readJson(path.join(fixtures[profile],'.sme-v3-history/journal.json'));assert.ok(j.generations.length>0,'Need genuine saved history');}
await persist('input-identities.json',{fixtures,inputSeals,pins,backendBefore,harnessBefore});
const contexts=[],events=[],builds=[],updates=[],exportsEvidence=[],directProcesses=[],privateURLs=[];let cleanupFailed=false,continuedCatalog=null;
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
 const c={name,config,child,pid:child.pid,nativeSpawns:[],nativeCloses:[],custody:[],async stop(){if(stopPromise)return stopPromise;stopPromise=(async()=>{
  if(child.exitCode===null&&child.signalCode===null){assert.ok(child.connected,`Lost IPC owner ${child.pid}; preserve root.`);child.send('stop');const result=await deadline(exited,960000,`Owner ${child.pid} graceful cleanup timed out.`);assert.equal(result.code,0,`${name}: ${JSON.stringify(result)} ${stderr}`);}
  await writeFile(path.join(root,`${name}-stdout.log`),stdout);await writeFile(path.join(root,`${name}-stderr.log`),stderr);
  assert.deepEqual(c.nativeSpawns.map(v=>v.pid).sort((a,b)=>a-b),c.nativeCloses.map(v=>v.pid).sort((a,b)=>a-b),'Every real native process must close before its owner stops');await persist(`${name}-native-processes.json`,{spawned:c.nativeSpawns,closed:c.nativeCloses,custody:c.custody,ownerExited:true});
  assert.equal(c.custody.length,c.nativeSpawns.length);assert.ok(c.custody.every(x=>x.pidAbsent&&x.groupAbsent));
  const inventory=await tree(config.workRoot);assert.ok(inventory.bytes<256*1024*1024,`${name} exceeded bounded root`);
  events.push({event:'stopped',name,pid:child.pid,workBytes:inventory.bytes});await persist('events.json',events);
 })();return stopPromise;}};
 child.on('message',m=>{if(m?.nativeSpawn)c.nativeSpawns.push(m.nativeSpawn);if(m?.nativeClose)c.nativeCloses.push(m.nativeClose);if(m?.custody)c.custody=m.custody;});
 contexts.push(c);await persist('owners.json',contexts.map(c=>({name:c.name,pid:c.pid,workRoot:c.config.workRoot})));
 const ready=new Promise((resolve,reject)=>{child.on('message',m=>{if(m?.origin&&m?.token)resolve(m);});child.once('error',reject);});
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
const ROUTE=['explore','dialogue','explore'];
const STEMS=['harmony','bass','motif','percussion'];
const LAYERS=STATES.flatMap((state,i)=>STEMS.map((stem,j)=>({id:`layer-${i*4+j}-${stem}`,sound:`sound-${i*4+j}-${stem}`,gainDb:i*4+j===1?-9:0,segment:`segment-${i}-${state}`}))).slice(1);
const intent={states:STATES,route:ROUTE,layers:LAYERS,counts:[3,4,4,4],gainDb:-9,target:'sound-1-bass',layout:{state:'explore',x:223,y:556},continuedLayout:{state:'explore',x:224,y:557},cueTicks:[3101,3840,3840,3840],baseExtraEdges:[{id:'audition-explore-combat',from:'explore',to:'combat'},{id:'audition-tension-dialogue',from:'tension',to:'dialogue'}],newEdge:{id:'media-explore-dialogue',from:'explore',to:'dialogue'}};
await persist('test-intentions.json',intent);
async function render(c,s,name,profile,saved=false){
 const d=await durable(c,s),expectedRoute=path.join(root,name+'-route.json');await writeFile(expectedRoute,JSON.stringify(ROUTE)+'\n');
 assert.deepEqual(s.draft.states.map(st=>st.layers.length),intent.counts);assert.deepEqual(s.draft.states.flatMap(st=>st.layers.map(l=>({id:l.id,sound:l.sound_id,gainDb:l.gain_db,segment:st.segment_id}))),LAYERS);
 const request={requestId:name,expectedRevision:s.revision,...(!saved?{expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256}:{}),route:{stateIds:ROUTE,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}};
 await persist(name+'-intent.json',{request,intent,plan:d.plan,semantics:semantics(s.draft)});
 const result=await op(c,`/api/sessions/${s.id}/${saved?'build':'draft-audition'}`,request),dir=path.join(c.config.workRoot,'operations',result.id);
 const runtime=await readJson(path.join(dir,'render/report.json'));assert.equal(runtime.result,'passed');assert.equal(runtime.provider_opened,16);assert.equal(runtime.provider_closed,16);
 for(const key of ['worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','host_completion_observation_complete'])assert.equal(runtime[key],true,key);
 for(const key of ['shutdown_sample_leases','shutdown_live_instances','provider_live','host_completion_dropped'])assert.equal(runtime[key],0,key);
 const b={name,profile,project:s.draft.source_dirty?null:d.project.path,originalProject:d.project.path,operationId:result.id,bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,intendedStateIds:ROUTE,expectedStateTrackCounts:intent.counts,expectedLayers:[LAYERS[0],LAYERS.find(l=>l.segment==='segment-3-dialogue')],allExpectedLayers:LAYERS,...(profile==='cue'?{expectedExitTicks:intent.cueTicks}:{}),sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,wavSha256:result.artifact.sha256,routeAudition:result.artifact.routeAudition,semantics:semantics(s.draft)};
 privateURLs.push(result.artifact.url,c.origin+result.artifact.url);const response=await fetch(c.origin+result.artifact.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(response.status,200);assert.equal(hash(Buffer.from(await response.arrayBuffer())),b.wavSha256);
 builds.push(b);await persist('builds-progress.json',builds);return {s:result.session,b,d};
}
async function sourceWitness(c,rendered){
 const {b,d}=rendered,dir=path.join(root,b.name+'-source-witness');await mkdir(dir);const plan=path.join(dir,'plan.json');await writeFile(plan,JSON.stringify(d.plan)+'\n');
 b.project=path.join(dir,'project');await direct([pins.projectV3.path,'--operation','save','--project',path.join(c.config.workRoot,'operations',b.operationId,'input-project'),'--plan',plan,'--output-dir',b.project],b.name+'-witness');
 assert.equal(hash(await readFile(path.join(b.project,'project.toml'))),b.sourceSha256);
}
async function update(c,s,profile){
 const wav=await readFile(fixtures.replacement),before=structuredClone(s),d=await durable(c,s),beforeTree=await tree(d.project.path);
 const m={schema:'bugu.sme.media-update-upload/v1',requestId:'replace-one',name:profile+' replacement copy',expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true,soundId:intent.target,filename:'replacement.wav',bytes:wav.length,sha256:hash(wav),license:'User declares ownership of replacement recording; not independently verified'};
 const mb=Buffer.from(JSON.stringify(m)),head=Buffer.alloc(12);head.write('BUGUMED1');head.writeUInt32LE(mb.length,8);const body=Buffer.concat([head,mb,wav]);
 const r=await fetch(c.origin+`/api/sessions/${s.id}/update-media`,{method:'POST',headers:{Origin:c.origin,'Content-Type':'application/octet-stream','X-Bugu-Token':c.token,'X-Bugu-Request-Id':m.requestId,'X-Bugu-Import-Name':encodeURIComponent(m.name),'X-Bugu-Instance-Id':c.instanceId,'X-Bugu-Archive-Bytes':String(body.length),'X-Bugu-Archive-Sha256':hash(body),'X-Bugu-Media-Manifest':encodeURIComponent(JSON.stringify(m))},body,signal:AbortSignal.timeout(20000)});const accepted=await r.json();assert.equal(r.status,202,JSON.stringify(accepted));
 const result=await terminal(c,accepted.operationId);s=result.session;const output=path.join(c.config.workRoot,result.project.location);
 assert.equal(s.id,before.id);assert.equal(s.revision,before.revision+1);assert.notEqual(s.projectId,before.projectId);assert.equal(s.draft.generation,0);assert.equal(s.draft.document_revision,1);assert.equal(s.draft.can_undo,false);assert.equal(s.draft.can_redo,false);assert.equal(s.actionCount,0);assert.deepEqual(semantics(s.draft),semantics(before.draft));assert.deepEqual(await tree(d.project.path),beforeTree);
 const ledger=await readJson(path.join(output,'media-source-ledger.json'));assert.equal(ledger.sources.length,16);const row=ledger.sources.find(e=>e.sound===intent.target);assert.equal(row.sha256,m.sha256);assert.equal(row.license,m.license);assert.equal(hash(await readFile(path.join(output,row.path))),m.sha256);
 const record={profile,output,original:d.project.path,beforeTree,manifest:m,before,after:s,ledger,operationId:result.id,originalPlan:d.plan};updates.push(record);await persist('updates.json',updates);return s;
}
async function importZip(c,bytes,name){const r=await fetch(c.origin+'/api/projects/import',{method:'POST',headers:{Origin:c.origin,'Content-Type':'application/zip','X-Bugu-Token':c.token,'X-Bugu-Request-Id':name,'X-Bugu-Import-Name':encodeURIComponent(name),'X-Bugu-Instance-Id':c.instanceId,'X-Bugu-Archive-Bytes':String(bytes.length),'X-Bugu-Archive-Sha256':hash(bytes)},body:bytes,signal:AbortSignal.timeout(20000)});const a=await r.json();assert.equal(r.status,202,JSON.stringify(a));return terminal(c,a.operationId);}
async function exportZip(c,s,b){const r=await op(c,`/api/sessions/${s.id}/export`,{requestId:'portable',expectedRevision:s.revision,artifactId:s.artifact.id,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});const response=await fetch(c.origin+r.portableExport.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(response.status,200);const bytes=Buffer.from(await response.arrayBuffer());assert.equal(hash(bytes),r.portableExport.sha256);
 privateURLs.push(r.portableExport.url,c.origin+r.portableExport.url);const secrets=[...contexts.flatMap(x=>[x.token,x.origin]),...privateURLs,root,...Object.values(fixtures),...Object.values(pins).map(x=>x.path)];for(const secret of secrets)assert.equal(bytes.includes(Buffer.from(secret)),false);
 const zip=path.join(root,'cue-updated.zip');await writeFile(zip,bytes);exportsEvidence.push({zip,sha256:hash(bytes),sourceProject:(await durable(c,s)).project.path,wavSha256:b.wavSha256,actualSecretsAudited:secrets.length,auditedTokenSha256:contexts.map(x=>hash(x.token)),auditedPrivateURLSha256:privateURLs.map(hash),auditStoredArchiveBytes:true});return bytes;}
try{
 for(const profile of ['ordinary','cue']){
  const project=path.join(root,profile+'-original');await cp(fixtures[profile],project,{recursive:true,errorOnExist:true});assert.deepEqual(await tree(project),inputSeals[profile]);
  const c=await launch(profile+'-update',{project});let s=(await op(c,'/api/sessions',{requestId:'open',projectId:'source'})).session;
  assert.equal(s.draft.can_undo,true,'Fixture must retain real saved history');
  s=await command(c,s,'set-layer-gain',{stateId:'explore',segmentId:'segment-0-explore',layerId:'layer-1-bass',expectedGainDb:-12,gainDb:-9});
  s=await command(c,s,'add-edge',{edgeId:intent.newEdge.id,fromId:intent.newEdge.from,toId:intent.newEdge.to});
  s=await command(c,s,'set-node-position',{stateId:'explore',x:223,y:556});
  if(profile==='cue')s=await command(c,s,'set-exit-cue',{stateId:'explore',segmentId:'segment-0-explore',cueId:'exit-0-explore',expectedTick:3001,tick:3101});
  assert.equal(s.draft.source_dirty,true);const pre=await render(c,s,profile+'-before',profile);s=pre.s;await sourceWitness(c,pre);
  s=await update(c,s,profile);if(profile==='ordinary'){const post=await render(c,s,profile+'-after',profile);s=post.s;assert.notEqual(pre.b.wavSha256,post.b.wavSha256);await c.stop();continue;}
  s=await command(c,s,'set-node-position',{stateId:'explore',x:224,y:557});const edited=await render(c,s,'cue-edit-audition',profile);s=edited.s;assert.notEqual(pre.b.wavSha256,edited.b.wavSha256);
  s=(await op(c,`/api/sessions/${s.id}/save-as`,{requestId:'save-updated',expectedRevision:s.revision,name:'Updated cue continued'})).session;edited.b.project=(await durable(c,s)).project.path;assert.equal(hash(await readFile(path.join(edited.b.project,'project.toml'))),edited.b.sourceSha256);
  const built=await render(c,s,'cue-saved-build',profile,true);s=built.s;assert.equal(built.b.wavSha256,edited.b.wavSha256);const bytes=await exportZip(c,s,built.b);await c.stop();
  const catalog=await loadCatalog(c.config.workRoot);assert.equal(catalog.view.status,'available');assert.equal(catalog.candidates.get(s.id).project.id,s.projectId);continuedCatalog={view:catalog.view,sessionId:s.id,revision:s.revision,projectId:s.projectId,mediaReceiptStillValidAfterSaveAs:true};await persist('cue-continued-catalog.json',continuedCatalog);
  const imp=await launch('cue-import'),imported=await importZip(imp,bytes,'updated-cue');assert.deepEqual(semantics(imported.session.draft),semantics(s.draft));assert.equal(imported.session.draft.draft_sha256,s.draft.draft_sha256);await imp.stop();
  const resumed=await launch('cue-restart',{recoverFrom:imp.config.workRoot}),view=await api(resumed,'/api/recovery');const candidate=view.diskRecovery.candidates.find(x=>x.id===imported.session.id);assert.equal(candidate.blocked,false);
  let rs=(await op(resumed,'/api/recovery/restore',{candidateId:candidate.id,requestId:'restore'})).session;assert.deepEqual(rs.draft,imported.session.draft);assert.equal(rs.artifact,null);rs=await command(resumed,rs,'set-node-position',{stateId:'explore',x:225,y:558});assert.equal(rs.draft.source_dirty,true);rs=await command(resumed,rs,'undo');assert.deepEqual(semantics(rs.draft),semantics(s.draft));await resumed.stop();
 }
 for(const profile of ['ordinary','cue'])assert.deepEqual(await tree(fixtures[profile]),inputSeals[profile]);assert.equal(hash(await readFile(fixtures.replacement)),inputSeals.replacement);assert.equal(hash(await readFile(fixtures.oldZip)),inputSeals.oldZip);
 for(const u of updates)assert.deepEqual(await tree(u.original),u.beforeTree);
 assert.deepEqual(await backendIdentity(),backendBefore,'Backend changed during qualification');for(const [role,pin] of Object.entries(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256,role);for(const n of harnessNames)assert.equal(hash(await readFile(path.join(here,n))),harnessBefore[n]);
 const bytes=(await tree(root)).bytes;assert.ok(bytes<=260*1024*1024,`Main evidence exceeds agreed 260MiB: ${bytes}`);await persist('report.json',{status:'passed',fixtures,inputSeals,builds,updates,exports:exportsEvidence,events,directProcesses,allOwnersAndNativeClosedAndAbsent:true,independentPcmOracleRun:false,actualEvidenceBytes:bytes,ownerCount:contexts.length,productionNativeInvocations:contexts.reduce((n,c)=>n+c.nativeSpawns.length,0),oldZipHashPreserved:inputSeals.oldZip,continuedCatalog,coverage:{ordinary:['saved-history fixture','dirty graph/layout/gain','media update','before/after audition PCM'],cue:['saved-history fixture','dirty graph/layout/gain/exitCue','media update','before PCM','continued layout edit/audition','saveAs','saved build','ZIP export/import','fresh owner recovery/edit/undo','post-SaveAs source catalog unblocked']},limitations:['No real browser or device audio','Independent PCM oracle runs separately after owner shutdown','Second/unchanged media and history boundaries owned by separate native matrix']});
}catch(e){await persist('failure.json',{message:String(e),stack:e.stack,events,builds,updates});throw e;}finally{for(const c of contexts){try{await c.stop();}catch(e){cleanupFailed=true;await persist(c.name+'-cleanup-failure.json',{message:String(e)});}}if(cleanupFailed)process.exitCode=1;}
