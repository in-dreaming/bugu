/** Genuine saved runtime ZIP export, independent extraction and native consumer replay.
 * Usage: node runtime-export-v3.integration.mjs FRESH_ROOT PINS_JSON FIXTURES_JSON
 * No compilation, fake native receipts, original-input writes or device audio.
 * Owned derivative media/history/WAV are temporarily tampered and restored for guards.
 * All intended route/count/binding facts are frozen before native invocation.
 * Follow with portable-export-v3.oracles.py for independent decoded PCM proof.
 */
import assert from 'node:assert/strict';
import {fork,spawn} from 'node:child_process';
import {readFile,writeFile,mkdir,cp,readdir} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';

assert.equal(process.argv.length,5,'Usage: runtime-export-v3.integration.mjs FRESH_ROOT PINS_JSON FIXTURES_JSON');
const here=path.dirname(fileURLToPath(import.meta.url));
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
const fixtures=JSON.parse(await readFile(path.resolve(process.argv[4]),'utf8'));
const hash=b=>createHash('sha256').update(b).digest('hex');
const delay=ms=>new Promise(r=>setTimeout(r,ms));
const readJson=async p=>JSON.parse(await readFile(p,'utf8'));
const persist=async(name,value)=>writeFile(path.join(root,name),JSON.stringify(value,null,2)+'\n');
const STATES=['explore','tension','combat','dialogue'];
const RING=[...STATES,...STATES,'explore'];
const BRANCH_A=['explore','tension','dialogue'];
const BRANCH_B=['explore','combat','dialogue'];
const PREFIX=['explore','tension'];
const ZERO=['explore'];
const CYCLE=['explore','combat','dialogue','explore','tension','dialogue','explore','combat','dialogue'];
const TICKS={explore:3001,tension:3607,combat:4093,dialogue:3840};
// FNV-1a is independently used ONLY to compare author identities to receipts.
function stable(id){let n=14695981039346656037n;for(const b of Buffer.from(id))n=BigInt.asUintN(64,(n^BigInt(b))*1099511628211n);return n.toString(16).padStart(16,'0');}
async function tree(dir){const files=[];let bytes=0;async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const file=path.join(d,e.name);if(e.isDirectory())await walk(file);else{assert.ok(e.isFile(),'Evidence inputs must not contain symlinks.');const data=await readFile(file);bytes+=data.length;files.push([path.relative(dir,file),hash(data)]);}}}await walk(dir);files.sort((a,b)=>a[0].localeCompare(b[0]));return {sha256:hash(JSON.stringify(files)),bytes,files};}
const originals={};for(const name of ['ordinary','cue'])originals[name]=await tree(fixtures[name]);
for(const [role,pin] of Object.entries(pins)){const bytes=await readFile(pin.path);assert.equal(hash(bytes),pin.sha256,role);assert.equal(bytes.subarray(0,4).toString('hex'),'7f454c46');}
const backendNames=(await readdir(path.join(here,'..'))).filter(f=>f.endsWith('.ts')).sort();
async function backendIdentity(){return Object.fromEntries(await Promise.all(backendNames.map(async f=>[f,hash(await readFile(path.join(here,'..',f)))])));}
const backendBefore=await backendIdentity();
await persist('input-identities.json',{fixtures,originals,executables:pins,backendBefore});

const contexts=[],events=[],builds=[],rejections=[],checkpoints=[];let cleanupFailed=false;
// Observe genuine native spawn/close events in the test owner. This changes no
// native argv, executable, output, timing or production code. Polling /proc is
// unreliable when the execution service presents separate PID namespaces.
const childEntry=path.join(root,'observed-native-owner.mjs');
await writeFile(childEntry,`import cp from 'node:child_process';
import {syncBuiltinESMExports} from 'node:module';
import fs,{readFile} from 'node:fs/promises';
let failReceipt=false;const rename=fs.rename;fs.rename=async function(from,to){if(failReceipt&&String(to).endsWith('/operation.json')){const value=JSON.parse(await readFile(from,'utf8'));if(value.kind==='runtime-export'&&value.status==='succeeded'){failReceipt=false;process.send({receiptFailure:{operationId:value.id,exportId:value.runtimeExport.id}});throw Object.assign(Error('Synthetic runtime export receipt EIO'),{code:'EIO'});}}return rename.call(this,from,to);};
const original=cp.spawn;
cp.spawn=function(command,args,options){const child=original.call(this,command,args,options);child.once('spawn',()=>process.send({nativeSpawn:{pid:child.pid,command,args}}));child.once('close',(code,signal)=>{const gone=id=>{try{process.kill(id,0);return false;}catch(e){return e.code==='ESRCH';}};process.send({nativeClose:{pid:child.pid,code,signal,processAbsent:gone(child.pid),groupAbsent:gone(-child.pid)}});});return child;};
syncBuiltinESMExports();
const {startServer}=await import(${JSON.stringify(new URL('../server.ts',import.meta.url).href)});
const server=await startServer(JSON.parse(await readFile(process.argv[2],'utf8')));
process.send({origin:server.origin,token:server.token,pid:process.pid});
process.on('message',async msg=>{if(msg?.injectReceiptFailure){failReceipt=true;process.send({receiptFailureArmed:true});}if(msg==='stop'){await server.close();process.send({stopped:true});process.disconnect();}});
`);

function deadline(promise,ms,label){let timer;return Promise.race([promise,new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error(label)),ms);})]).finally(()=>clearTimeout(timer));}
async function api(c,url,body,status=body===undefined?200:202){const response=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':c.token,...(body===undefined?{}:{Origin:c.origin,'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(15000)});const value=await response.json();assert.equal(response.status,status,`${c.name} ${url}: ${JSON.stringify(value)}`);return value;}
async function launch(name,{recoverFrom,executables=pins,recipe=undefined,projects=[]}={}){
 const config={workRoot:path.join(root,name),executables,projects,recipes:[],...(recoverFrom?{recoverFrom}:{})};
 const configPath=path.join(root,`${name}-config.json`);await writeFile(configPath,JSON.stringify(config)+'\n');
 const child=fork(childEntry,[configPath],{stdio:['ignore','pipe','pipe','ipc']});let stdout='',stderr='',stopPromise;
 child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);
 const exited=new Promise(resolve=>child.once('exit',(code,signal)=>resolve({code,signal})));
 const c={name,config,child,pid:child.pid,nativeSpawns:[],nativeCloses:[],receiptFailures:[],async stop(){if(stopPromise)return stopPromise;stopPromise=(async()=>{
  if(child.exitCode===null&&child.signalCode===null){assert.ok(child.connected,`Lost IPC owner ${child.pid}; preserve root.`);child.send('stop');const result=await deadline(exited,960000,`Owner ${child.pid} graceful cleanup timed out.`);assert.equal(result.code,0,`${name}: ${JSON.stringify(result)} ${stderr}`);}
  await writeFile(path.join(root,`${name}-stdout.log`),stdout);await writeFile(path.join(root,`${name}-stderr.log`),stderr);
  assert.deepEqual(c.nativeSpawns.map(v=>v.pid).sort((a,b)=>a-b),c.nativeCloses.map(v=>v.pid).sort((a,b)=>a-b),'Every real native process must close before its owner stops');assert.ok(c.nativeCloses.every(x=>x.processAbsent&&x.groupAbsent),'Native process/group survived closure');await persist(`${name}-native-processes.json`,{spawned:c.nativeSpawns,closed:c.nativeCloses});
  const inventory=await tree(config.workRoot);assert.ok(inventory.bytes<256*1024*1024,`${name} exceeded bounded root`);
  events.push({event:'stopped',name,pid:child.pid,workBytes:inventory.bytes});await persist('events.json',events);
 })();return stopPromise;}};
 child.on('message',m=>{if(m?.nativeSpawn)c.nativeSpawns.push(m.nativeSpawn);if(m?.nativeClose)c.nativeCloses.push(m.nativeClose);if(m?.receiptFailure)c.receiptFailures.push(m.receiptFailure);});
 contexts.push(c);await persist('owners.json',contexts.map(c=>({name:c.name,pid:c.pid,workRoot:c.config.workRoot})));
 const ready=new Promise((resolve,reject)=>{child.on('message',m=>{if(m?.origin&&m?.token)resolve(m);});child.once('error',reject);});
 Object.assign(c,await deadline(Promise.race([ready,exited.then(r=>{throw Error(`Startup ${name}: ${JSON.stringify(r)} ${stderr}`);})]),30000,`Startup ${name} timed out`));
 c.instanceId=(await api(c,'/api/recovery')).instanceId;events.push({event:'launch',name,pid:c.pid,instanceId:c.instanceId,tokenSha256:hash(c.token)});await persist('events.json',events);return c;
}
async function terminal(c,id,succeeds=true){const until=Date.now()+960000;while(Date.now()<until){const result=await api(c,`/api/operations/${id}`);if(result.status!=='running'&&result.receiptStatus!=='pending'){
 await persist(`${c.name}-${id}.json`,result);events.push({event:'operation',owner:c.name,id,kind:result.kind,status:result.status,phase:result.phase,diagnostics:result.diagnostics});await persist('events.json',events);if(succeeds)assert.equal(result.status,'succeeded',JSON.stringify(result));return result;
 }await delay(50);}throw Error(`Native operation deadline ${id}; retain owner.`);}
const op=async(c,url,body,succeeds=true)=>terminal(c,(await api(c,url,body)).operationId,succeeds);
function facts(s){return {projectId:s.projectId,revision:s.revision,actionCount:s.actionCount,generation:s.generation,saved:s.saved,draft:s.draft};}
const durable=async(c,s)=>readJson(path.join(c.config.workRoot,'sessions',`${s.id}.restart.json`));
function durableFacts(d){return {project:d.project,revision:d.revision,draftHash:d.draftHash,dirty:d.dirty,generation:d.generation,plan:d.plan,v3:d.v3};}
function routeRequest(s,states){return {stateIds:states,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};}
function buildBody(s,name,states){return {requestId:`build-${name}`,expectedRevision:s.revision,...(states?{route:routeRequest(s,states)}:{})};}
async function reject(c,s,label,body,status=400){const before=await readdir(path.join(c.config.workRoot,'operations')),beforeSession=await api(c,`/api/sessions/${s.id}`);const result=await api(c,`/api/sessions/${s.id}/build`,body,status);assert.ok(result.error?.code);assert.deepEqual(await readdir(path.join(c.config.workRoot,'operations')),before,`${label} allocated an operation`);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),beforeSession,`${label} changed session`);rejections.push({label,status,code:result.error.code,beforeOperation:true});await persist('rejections.json',rejections);return result;}
async function command(c,s,type,fields,label){return (await op(c,`/api/sessions/${s.id}/commands`,{requestId:label,expectedRevision:s.revision,action:{type,...fields,...(['undo','redo'].includes(type)?{}:{expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256})}})).session;}
async function save(c,s,name){const result=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:`save-${name.replaceAll(" ","-")}`,expectedRevision:s.revision,name});assert.equal(result.publication.status,'observed');assert.equal(result.publication.registered,true);assert.equal(result.session.draft.dirty,false);return result.session;}
async function create(c,profile,name){const result=await op(c,'/api/projects/create',{recipeId:'recipe',requestId:`create-${name}`,name,profile});assert.equal(result.publication.registered,true);return result;}
async function build(c,s,name,intended,{custom=true,conflictingRoute,negativeRoute,expectedLayers,expectedCounts,expectedTicks}={}){
 assert.ok(intended.length>=1&&intended.length<=9);const expectedRoute=path.join(root,`${name}-expected-route.json`);await writeFile(expectedRoute,JSON.stringify(intended)+'\n');
 let negativeExpectedRoute;if(negativeRoute){assert.equal(negativeRoute.length,intended.length);negativeExpectedRoute=path.join(root,`${name}-wrong-valid-route.json`);await writeFile(negativeExpectedRoute,JSON.stringify(negativeRoute)+'\n');}
 const baseline=facts(s),priorDurable=durableFacts(await durable(c,s)),body=buildBody(s,name,custom?intended:undefined);
 let probe;if(c.downloadProbe)probe=new Promise(resolve=>{const listener=m=>{if(m?.nativeSpawn){c.child.off('message',listener);resolve(m.nativeSpawn);}};c.child.on('message',listener);});
 const accepted=await api(c,`/api/sessions/${s.id}/build`,body);if(probe){const native=await deadline(probe,30000,'Native admission probe');const response=await fetch(c.origin+c.downloadProbe.url,{headers:{'X-Bugu-Token':c.token}});const denied=await response.json();assert.equal(response.status,409);assert.equal(denied.error.code,'download_busy');guards.push({label:name+'-download-blocked-during-native-build',native,noNativeDownload:true});c.downloadProbe=undefined;}assert.equal((await api(c,`/api/sessions/${s.id}/build`,body)).operationId,accepted.operationId);
 if(conflictingRoute)await reject(c,s,`${name}-inflight-changed-route`,{...body,route:routeRequest(s,conflictingRoute)},409);
 const result=await terminal(c,accepted.operationId,false),dir=path.join(c.config.workRoot,'operations',result.id);
 const expectedEdges=intended.slice(1).map((to,i)=>{const edge=s.draft.edges.find(e=>e.from===intended[i]&&e.to===to);assert.ok(edge);return edge.id;});
 const expectedExitTicks=expectedTicks;
 const expectedStop=Math.floor(intended.slice(0,-1).reduce((sum,id)=>sum+(expectedExitTicks?expectedExitTicks[s.draft.states.findIndex(st=>st.id===id)]*25:96000),0)/256)*256+51200;
 const selected=expectedLayers;assert.ok(selected?.length);assert.deepEqual(s.draft.states.map(st=>st.layers.length),expectedCounts);const actual=s.draft.states.flatMap(st=>st.layers.map(l=>({id:l.id,sound:l.sound_id,gainDb:l.gain_db,segment:st.segment_id})));assert.deepEqual(actual,selected,'Authored bindings must match predeclared intentions before build');await persist(`${name}-frozen-expectations.json`,{intended,expectedCounts,expectedLayers,expectedTicks});
 const evidence={name,status:result.status,operationId:result.id,revision:s.revision,mode:custom?'custom':'default',project:path.join(dir,'input-project'),bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,intendedStateIds:intended,intendedEdgeIds:expectedEdges,negativeExpectedRoute,expectedExitTicks,expectedStateTrackCounts:expectedCounts,expectedLayers:selected,expectedStopAtFrame:expectedStop,sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,wavSha256:null,independentPcmOracleRun:false};
 builds.push(evidence);await persist('builds-progress.json',builds);assert.equal(result.status,'succeeded',JSON.stringify(result));
 assert.deepEqual(facts(result.session),baseline,'Custom build changed source, default draft, revision or history');assert.deepEqual(durableFacts(await durable(c,s)),priorDurable,'Audition leaked into durable plan/history');assert.equal((await durable(c,s)).plan.route,undefined);
 assert.equal((await api(c,`/api/sessions/${s.id}/build`,body)).operationId,result.id);
 if(conflictingRoute)await reject(c,result.session,`${name}-completed-changed-route`,{...body,route:routeRequest(s,conflictingRoute)},409);
 const artifact=result.artifact;assert.ok(artifact);assert.deepEqual(artifact,result.session.artifact);
 const a=artifact.routeAudition;assert.deepEqual(Object.keys(a).sort(),['schema','mode','stateIds','edgeIds','sourceSha256','policySha256','scriptSha256','provenanceSha256','routeBindingSha256','planSha256','stopAtFrame'].sort());
 assert.equal(a.schema,'bugu.sme.route-audition/v1');assert.equal(a.mode,evidence.mode);assert.deepEqual(a.stateIds,intended);assert.deepEqual(a.edgeIds,expectedEdges);assert.equal(a.sourceSha256,evidence.sourceSha256);assert.equal(a.policySha256,evidence.policySha256);assert.equal(a.stopAtFrame,expectedStop);
 const planBytes=await readFile(path.join(dir,'build-plan.json')),plan=JSON.parse(planBytes);assert.equal(hash(planBytes),a.planSha256);assert.deepEqual(plan.route,custom?intended:undefined);assert.deepEqual(plan.actions,[]);
 if(custom){const preview=await readJson(path.join(dir,'route-preview.stdout.log'));assert.deepEqual(preview.route,{state_ids:intended,edge_ids:expectedEdges});assert.equal(preview.plan_sha256,a.planSha256);assert.equal(preview.draft_sha256,a.sourceSha256);assert.equal(preview.policy_sha256,a.policySha256);assert.equal(preview.script_sha256,a.scriptSha256);assert.equal(preview.provenance_sha256,a.provenanceSha256);assert.equal(preview.route_binding_sha256,a.routeBindingSha256);}
 const scriptBytes=await readFile(path.join(evidence.bundle,'scene-script.json')),provenanceBytes=await readFile(path.join(evidence.bundle,'preview-provenance.json')),script=JSON.parse(scriptBytes),provenance=JSON.parse(provenanceBytes);
 assert.equal(hash(scriptBytes),a.scriptSha256);assert.equal(hash(provenanceBytes),a.provenanceSha256);assert.equal(provenance.route_binding_sha256,a.routeBindingSha256);assert.deepEqual(provenance.route_state_ids,intended.map(stable));assert.deepEqual(provenance.route_edge_ids,expectedEdges.map(stable));
 assert.equal(script.actions.at(-1).action,'stop');assert.equal(script.actions.at(-1).at_frame,expectedStop);assert.equal(script.actions.at(-1).deadline_frame,expectedStop+50944);
 const runtime=await readJson(path.join(evidence.render,'report.json'));assert.equal(runtime.result,'passed');assert.equal(runtime.route_state_count,intended.length);assert.equal(runtime.route_edge_count,intended.length-1);assert.deepEqual(runtime.route_state_ids,intended.map(stable));assert.equal(runtime.script_actions_completed,intended.length+1);
 const stop=runtime.requests.at(-1);assert.equal(stop.operation,'stop');assert.equal(stop.terminal,'executed');assert.ok(stop.submitted_frame>=expectedStop&&stop.settled_frame<=expectedStop+50944);
 for(const key of ['worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','host_completion_observation_complete'])assert.equal(runtime[key],true,key);
 for(const key of ['shutdown_sample_leases','shutdown_live_instances','provider_live','host_completion_dropped'])assert.equal(runtime[key],0,key);
 assert.equal(runtime.provider_opened,16);assert.equal(runtime.provider_closed,16);assert.equal(runtime.host_completion_count,intended.reduce((n,id)=>n+expectedCounts[s.draft.states.findIndex(st=>st.id===id)],0));
 const response=await fetch(c.origin+artifact.url,{headers:{'X-Bugu-Token':c.token},signal:AbortSignal.timeout(15000)});assert.equal(response.status,200);const wav=Buffer.from(await response.arrayBuffer());assert.equal(hash(wav),artifact.sha256);assert.equal(hash(wav),runtime.output_sha256);assert.equal(wav.subarray(8,12).toString(),'WAVE');
 Object.assign(evidence,{wavSha256:hash(wav),routeAudition:a,stopReceipt:stop,renderedFrames:runtime.rendered_frames,allSixteenSourcesResolved:runtime.resolved_sources.length===16,stopAndDrainageVerified:true});await persist('builds-progress.json',builds);return {s:result.session,evidence,artifact};
}
const STEMS=['harmony','bass','motif','percussion'];
const BASE=STATES.flatMap((state,i)=>STEMS.map((stem,j)=>({id:`layer-${i*4+j}-${stem}`,sound:`sound-${i*4+j}-${stem}`,gainDb:0,segment:`segment-${i}-${state}`})));
const REMOVED=BASE.slice(1),ADDED=[...BASE.slice(1,4),{id:'membership-harmony',sound:'sound-0-harmony',gainDb:0,segment:'segment-0-explore'},...BASE.slice(4)];
const GAIN=ADDED.map(l=>l.id==='membership-harmony'?{...l,gainDb:-12}:l);

function layer(s,id){const st=s.draft.states.find(st=>st.layers.some(l=>l.id===id));assert.ok(st);return {st,l:st.layers.find(l=>l.id===id)};}
function removeFields(s,id){const {st,l}=layer(s,id);return {stateId:st.id,segmentId:st.segment_id,layerId:id,expectedSoundId:l.sound_id,expectedGainDb:l.gain_db,expectedLayerCount:st.layers.length};}
function invariant(s){const cap=s.draft.layer_membership_edit;assert.equal(cap.schema,'bugu.sme.layer-membership-edit/v1');assert.equal(cap.min_tracks,1);assert.equal(cap.max_tracks,4);assert.equal(cap.max_total_tracks,16);const active=s.draft.states.flatMap(st=>st.layers.map(l=>l.sound_id));assert.equal(new Set([...active,...cap.available_sound_ids]).size,16);assert.equal(active.length+cap.available_sound_ids.length,16);}
async function member(c,s,type,fields,name){const next=await command(c,s,type,fields,name);invariant(next);assert.equal(next.draft.document_revision,s.draft.document_revision+1);assert.equal(next.artifact,null);return next;}

const ROUTE=['explore','tension','combat'];
const PORTABLE=REMOVED.map(l=>l.id==='layer-1-bass'?{...l,gainDb:-12}:l);
const intentions={routes:{default:RING,custom:ROUTE},layers:PORTABLE,counts:[3,4,4,4],cueTicks:[3001,3840,3840,3840],buildNames:['ordinary-default','ordinary-custom','cue-default','cue-custom']};
await persist('test-intentions.json',intentions);
const exportsEvidence=[],guards=[];
function exportBody(s,id){return {requestId:id,expectedRevision:s.revision,artifactId:s.artifact?.id??'no-current-artifact',expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};}
async function rejectExport(c,s,label,body=exportBody(s,label)){
 const before=await api(c,`/api/sessions/${s.id}`),spawns=c.nativeSpawns.length;
 const r=await fetch(c.origin+`/api/sessions/${s.id}/export-runtime`,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/json'},body:JSON.stringify(body)}),v=await r.json();
 if(r.status===202){const t=await terminal(c,v.operationId,false);assert.equal(t.status,'failed',label);assert.equal(t.runtimeExport,undefined);assert.equal((await fetch(c.origin+`/api/runtime-exports/${t.id}`,{headers:{'X-Bugu-Token':c.token}})).status,404);}
 else assert.ok([400,409,422].includes(r.status),`${label}: ${r.status} ${JSON.stringify(v)}`);
 assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.equal(c.nativeSpawns.length,spawns);
 guards.push({label,httpStatus:r.status,code:v.error?.code??'failed-operation',noNativeWork:true,unchangedSession:true});await persist('guards.json',guards);
}
async function tamperGuard(c,s,file,label,descriptor){const original=await readFile(file);try{const changed=Buffer.from(original);changed[changed.length-1]^=1;await writeFile(file,changed);await rejectExport(c,s,label);if(descriptor){const r=await fetch(c.origin+descriptor.url,{headers:{'X-Bugu-Token':c.token}});assert.notEqual(r.status,200,label+' download');}}finally{await writeFile(file,original);}assert.equal(hash(await readFile(file)),hash(original));}
async function python(args,label){const child=spawn('python3',[path.join(here,'runtime-export-v3.oracles.py'),...args],{stdio:['ignore','pipe','pipe']});let stdout='',stderr='';child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);const result=await deadline(new Promise((resolve,reject)=>{child.once('error',reject);child.once('close',(code,signal)=>resolve({code,signal}));}),960000,'Independent qualification deadline');await writeFile(path.join(root,`${label}-python.log`),stdout+stderr);assert.equal(result.code,0,stdout+stderr);}
async function performExport(c,s,b){
 const name=b.name,project=(await durable(c,s)).project.path,sourceBefore=await tree(project),before=await api(c,`/api/sessions/${s.id}`),diskBefore=durableFacts(await durable(c,s)),spawns=c.nativeSpawns.length;
 const body=exportBody(s,`export-${name}`),url=`/api/sessions/${s.id}/export-runtime`,accepted=await api(c,url,body);assert.equal((await api(c,url,body)).operationId,accepted.operationId);
 const result=await terminal(c,accepted.operationId),e=result.runtimeExport;assert.ok(e);assert.equal(result.kind,'runtime-export');assert.equal(e.schema,'bugu.sme.runtime-export/v1');assert.equal(e.mediaType,'application/zip');assert.equal(e.revision,s.revision);assert.equal(e.artifactId,s.artifact.id);assert.equal(e.sourceSha256,s.draft.draft_sha256);assert.equal(e.routeBindingSha256,s.artifact.routeAudition.routeBindingSha256);
 assert.equal((await api(c,url,body)).operationId,result.id);await rejectExport(c,s,`${name}-request-collision`,{...body,expectedRevision:s.revision+1});assert.equal(c.nativeSpawns.length,spawns);
 assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.deepEqual(durableFacts(await durable(c,s)),diskBefore);assert.deepEqual(await tree(project),sourceBefore);
 assert.equal((await fetch(c.origin+e.url)).status,401);const download=await fetch(c.origin+e.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(download.status,200);const bytes=Buffer.from(await download.arrayBuffer());assert.equal(bytes.length,e.bytes);assert.equal(hash(bytes),e.sha256);assert.ok(bytes.length<=24*1024*1024);assert.equal(bytes.includes(Buffer.from(c.token)),false);
 const zip=path.join(root,`${name}.zip`);await writeFile(zip,bytes);const extract=path.join(root,`${name}-extracted`),input={name,zip,extract,sourceProject:project,build:b,session:s,export:e,pins,forbidden:[root,fixtures.ordinary,fixtures.cue,pins.projectV3.path]};
 const inputPath=path.join(root,`${name}-inspection-input.json`);await writeFile(inputPath,JSON.stringify(input,null,2)+'\n');await python(['inspect',inputPath],name);
 exportsEvidence.push({...input,forbidden:undefined,inspection:path.join(extract,'inspection.json'),noNativeWorkers:true,unchangedSourceSessionHistory:true});await persist('exports.json',exportsEvidence);return {...e,operationId:result.id};
}
try{
 for(const name of ['ordinary','cue']){
  const owned=path.join(root,`${name}-owned-source`);await cp(fixtures[name],owned,{recursive:true,errorOnExist:true});const sourceBefore=await tree(owned);
  let previousExport;const c=await launch(`${name}-owner`,{projects:[{id:name,name,path:owned}]});let s=(await op(c,'/api/sessions',{projectId:name,requestId:`open-${name}`})).session;
  await rejectExport(c,s,`${name}-no-build`);
  for(const mode of ['default','custom']){
   const id=`${name}-${mode}`,built=await build(c,s,id,intentions.routes[mode],{custom:mode==='custom',expectedLayers:PORTABLE,expectedCounts:intentions.counts,expectedTicks:name==='cue'?intentions.cueTicks:undefined});s=built.s;
   for(const [label,change] of [['revision',{expectedRevision:s.revision+1}],['source',{expectedSourceSha256:'0'.repeat(64)}],['policy',{expectedPolicySha256:'0'.repeat(64)}],['artifact',{artifactId:'00000000-0000-0000-0000-000000000000'}],['path',{outputPath:'/tmp/escape.zip'}],['route',{route:ROUTE}]])await rejectExport(c,s,`${id}-invalid-${label}`,{...exportBody(s,`${id}-${label}`),...change});
   if(previousExport){assert.equal((await fetch(c.origin+previousExport.url,{headers:{'X-Bugu-Token':c.token}})).status,409);guards.push({label:`${id}-changed-route-old-export-denied`});}
   const e=await performExport(c,s,built.evidence);previousExport=e;c.downloadProbe=e;
   const dir=path.dirname(built.evidence.bundle);
   for(const file of [path.join(built.evidence.bundle,'scene-script.json'),path.join(built.evidence.render,'report.json'),path.join(dir,'build-plan.json'),path.join(dir,'build-v3.stdout.log'),path.join(dir,'operation.json')])await tamperGuard(c,s,file,`${id}-tamper-${path.basename(file)}`,e);
   const exportDir=path.join(c.config.workRoot,'operations',e.operationId);const receiptPath=path.join(exportDir,'operation.json'),receipt=await readFile(receiptPath);try{await writeFile(receiptPath,Buffer.from('{}'));assert.notEqual((await fetch(c.origin+e.url,{headers:{'X-Bugu-Token':c.token}})).status,200);}finally{await writeFile(receiptPath,receipt);}guards.push({label:`${id}-tampered-export-operation-denied`});const ef=await tree(exportDir);const zipped=ef.files.find(([f])=>f.endsWith('.zip'));assert.ok(zipped);const zipPath=path.join(exportDir,zipped[0]),old=await readFile(zipPath);try{await writeFile(zipPath,Buffer.from('tampered zip'));assert.notEqual((await fetch(c.origin+e.url,{headers:{'X-Bugu-Token':c.token}})).status,200);}finally{await writeFile(zipPath,old);}guards.push({label:`${id}-tampered-zip-download-denied`});
   const cancelled=await api(c,`/api/sessions/${s.id}/export-runtime`,exportBody(s,`${id}-cancel`));await api(c,`/api/operations/${cancelled.operationId}/cancel`,{},200);const cancellation=await terminal(c,cancelled.operationId,false);assert.equal(cancellation.status,'cancelled');assert.equal(cancellation.runtimeExport,undefined);assert.equal((await fetch(c.origin+`/api/runtime-exports/${cancelled.operationId}`,{headers:{'X-Bugu-Token':c.token}})).status,404);guards.push({label:`${id}-cancelled-not-served`});
  }
  if(name==='ordinary'){const before=await api(c,`/api/sessions/${s.id}`),spawns=c.nativeSpawns.length;const armed=new Promise(resolve=>{const listener=m=>{if(m?.receiptFailureArmed){c.child.off('message',listener);resolve();}};c.child.on('message',listener);});c.child.send({injectReceiptFailure:true});await deadline(armed,5000,'Receipt injection arm');const failed=await op(c,`/api/sessions/${s.id}/export-runtime`,exportBody(s,'synthetic-receipt-eio'),false);assert.equal(failed.status,'failed');assert.equal(failed.receiptStatus,'failed');assert.equal(failed.runtimeExport,undefined);assert.ok(failed.diagnostics.some(d=>d.code==='receipt_persistence_failed'));assert.equal(c.receiptFailures.length,1);assert.equal((await fetch(c.origin+`/api/runtime-exports/${c.receiptFailures[0].exportId}`,{headers:{'X-Bugu-Token':c.token}})).status,404);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.equal(c.nativeSpawns.length,spawns);guards.push({label:'synthetic-final-receipt-EIO',synthetic:true,fault:c.receiptFailures[0],noNativeWork:true,downloadDenied:true});}
  s=await command(c,s,'set-layer-gain',{stateId:'explore',segmentId:'segment-0-explore',layerId:'layer-1-bass',expectedGainDb:-12,gainDb:-9},`${name}-dirty`);await rejectExport(c,s,`${name}-dirty`);
  const audition=await op(c,`/api/sessions/${s.id}/draft-audition`,{requestId:`${name}-draft-audition`,expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,route:routeRequest(s,ROUTE)});s=audition.session;assert.ok(s.artifact.draftAudition);await rejectExport(c,s,`${name}-draft-audition-artifact`);
  await c.stop();assert.deepEqual(await tree(owned),sourceBefore);
  const restart=await launch(`${name}-restart`,{recoverFrom:c.config.workRoot,projects:[{id:name,name,path:owned}]});assert.notEqual(restart.token,c.token);assert.equal(restart.nativeSpawns.length,0);assert.equal((await fetch(restart.origin+previousExport.url,{headers:{'X-Bugu-Token':restart.token}})).status,404);const recovery=await api(restart,'/api/recovery');if(name==='ordinary'){assert.equal(recovery.diskRecovery.status,'blocked');guards.push({label:'synthetic-receipt-failure-blocks-recovery',synthetic:true});}else{assert.equal(recovery.diskRecovery.status,'available');const candidate=recovery.diskRecovery.candidates.find(x=>x.id===s.id);assert.ok(candidate&&!candidate.blocked);const restored=(await op(restart,'/api/recovery/restore',{candidateId:candidate.id,requestId:`restore-${name}`})).session;assert.equal(restored.artifact,null);assert.ok(!restart.nativeSpawns.some(x=>x.command===pins.runtimeV3.path||x.args.includes('build')));await rejectExport(restart,restored,`${name}-restored-without-build`);}await restart.stop();guards.push({label:`${name}-restart-no-export-no-automatic-build`,explicitRestoreArtifactReset:name==='cue'});
 }
 for(const name of ['ordinary','cue'])assert.deepEqual(await tree(fixtures[name]),originals[name]);for(const pin of Object.values(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256);
 assert.deepEqual(await backendIdentity(),backendBefore,'Backend changed during qualification; rerun fresh.');
 await persist('report.json',{status:'passed',recordedIndependentRouteIntentions:true,independentPcmOracleRun:false,builds,exports:exportsEvidence,guards,events});console.log('PASS: genuine runtime handoff export, independent extraction and fresh runtime replay.');
}catch(error){await persist('failure.json',{error:String(error),stack:error.stack,builds,exports:exportsEvidence,guards,events});throw error;}finally{const cleanup=[];for(const c of contexts){try{await c.stop();cleanup.push({name:c.name,pid:c.pid,status:'stopped'});}catch(error){cleanupFailed=true;cleanup.push({name:c.name,pid:c.pid,status:'unconfirmed',error:String(error)});}}await persist('cleanup.json',cleanup);if(cleanupFailed)throw Error('Unconfirmed cleanup; preserve evidence.');}
