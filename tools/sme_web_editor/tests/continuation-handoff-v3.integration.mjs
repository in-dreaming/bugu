/** Genuine saved Build quality review, independent raw JSON projection and consumer replay.
 * Usage: node continuation-handoff-v3.integration.mjs FRESH_ROOT PINS_JSON RECIPE_JSON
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

assert.equal(process.argv.length,5,'Usage: continuation-handoff-v3.integration.mjs FRESH_ROOT PINS_JSON RECIPE_JSON');
const here=path.dirname(fileURLToPath(import.meta.url));
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
const recipePath=path.resolve(process.argv[4]),recipeRoot=path.dirname(recipePath),recipe=JSON.parse(await readFile(recipePath,'utf8')); const fixtures={ordinary:recipeRoot,cue:recipeRoot};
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
const harnessNames=['continuation-handoff-v3.integration.mjs','continuation-handoff-v3.oracles.py','continuation-handoff-quality.oracles.py','runtime-export-v3.oracles.py','portable-export-v3.oracles.py'];const harnessBefore=Object.fromEntries(await Promise.all(harnessNames.map(async f=>[f,hash(await readFile(path.join(here,f)))])));await mkdir(path.join(root,'frozen-harnesses'));for(const f of harnessNames)await writeFile(path.join(root,'frozen-harnesses',f),await readFile(path.join(here,f)));
await persist('input-identities.json',{fixtures,originals,executables:pins,backendBefore,harnessBefore});

const contexts=[],events=[],builds=[],rejections=[],checkpoints=[];let cleanupFailed=false;
// Observe genuine native spawn/close events in the test owner. This changes no
// native argv, executable, output, timing or production code. Polling /proc is
// unreliable when the execution service presents separate PID namespaces.
const directProcesses=[],frozenSources=[]; const childEntry=path.join(root,'observed-native-owner.mjs');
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
async function launch(name,{recoverFrom,executables=pins,recipe=undefined,projects=[]}={}){
 const config={workRoot:path.join(root,name),executables,projects,recipes:[],...(recoverFrom?{recoverFrom}:{})};
 const configPath=path.join(root,`${name}-config.json`);await writeFile(configPath,JSON.stringify(config)+'\n');
 const child=fork(childEntry,[configPath],{stdio:['ignore','pipe','pipe','ipc']});let stdout='',stderr='',stopPromise;
 child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);
 const exited=new Promise(resolve=>child.once('exit',(code,signal)=>resolve({code,signal})));
 const c={name,config,child,pid:child.pid,nativeSpawns:[],nativeCloses:[],custody:[],receiptFailures:[],async stop(){if(stopPromise)return stopPromise;stopPromise=(async()=>{
  if(child.exitCode===null&&child.signalCode===null){assert.ok(child.connected,`Lost IPC owner ${child.pid}; preserve root.`);child.send('stop');const result=await deadline(exited,960000,`Owner ${child.pid} graceful cleanup timed out.`);assert.equal(result.code,0,`${name}: ${JSON.stringify(result)} ${stderr}`);}
  await writeFile(path.join(root,`${name}-stdout.log`),stdout);await writeFile(path.join(root,`${name}-stderr.log`),stderr);
  assert.deepEqual(c.nativeSpawns.map(v=>v.pid).sort((a,b)=>a-b),c.nativeCloses.map(v=>v.pid).sort((a,b)=>a-b),'Every real native process must close before its owner stops');assert.equal(c.custody.length,c.nativeSpawns.length);assert.ok(c.custody.every(x=>x.pidAbsent&&x.groupAbsent),'Native process/group survived closure');await persist(`${name}-native-processes.json`,{spawned:c.nativeSpawns,closed:c.nativeCloses,custody:c.custody,ownerExited:true});
  const inventory=await tree(config.workRoot);assert.ok(inventory.bytes<256*1024*1024,`${name} exceeded bounded root`);
  events.push({event:'stopped',name,pid:child.pid,workBytes:inventory.bytes});await persist('events.json',events);
 })();return stopPromise;}};
 child.on('message',m=>{if(m?.custody)c.custody=m.custody;if(m?.nativeSpawn)c.nativeSpawns.push(m.nativeSpawn);if(m?.nativeClose)c.nativeCloses.push(m.nativeClose);if(m?.receiptFailure)c.receiptFailures.push(m.receiptFailure);});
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
const intentions={routes:{default:RING,custom:ROUTE},layers:PORTABLE,counts:[3,4,4,4],cueTicks:[3001,3840,3840,3840],buildNames:['ordinary-custom','cue-custom'],layoutBefore:{stateId:'explore',x:123,y:456},layoutAfter:{stateId:'explore',x:222,y:333},removedEdge:'edge-3-dialogue',defaultRoute:STATES,checkpointGeneration:0,savedGeneration:1};
await persist('test-intentions.json',{...intentions,quality:{schema:'bugu.sme.build-quality/v1',sourceCount:16,assignedSources:15,unassignedSources:1,sourceQuality:'not_reported',nativeBankGeneration:1,sourceGeneration:1,storedStageCount:32,rawParsing:'Independent Python exact integers; all projected metrics compared directly',requiredGuards:['revision','source','policy','artifact','path','raw','route','exact-retry','request-collision','Build-input-custody','source-custody','retained-quality-custody','cancel','synthetic-native-failure','synthetic-final-receipt-EIO','dirty','draft-audition','history-only','old-review'],limitations:['Genuine uploads composed with recovery, checkpoint and handoff','DC warning is a genuine native observation from a generated source; silence/short availability parser guards remain synthetic','No browser/device/Live claim','No new native compilation or PCM oracle']}});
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
const reviews=[];
const inspectBody=exportBody;
async function rejectInspect(c,s,label,body=inspectBody(s,'quality-guard-'+hash(label).slice(0,24))){
 const before=await api(c,`/api/sessions/${s.id}`),spawns=c.nativeSpawns.length;
 const r=await fetch(c.origin+`/api/sessions/${s.id}/inspect-build`,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/json'},body:JSON.stringify(body)}),v=await r.json();
 if(r.status===202){const t=await terminal(c,v.operationId,false);assert.equal(t.status,'failed',label);assert.equal(t.buildQuality,undefined);}
 else {assert.ok([400,409,422].includes(r.status),`${label}: ${r.status} ${JSON.stringify(v)}`);assert.notEqual(v.error?.code,'invalid_id',label+' must reach intended guard');if(!label.endsWith('request-collision'))assert.notEqual(v.error?.code,'request_id_conflict',label+' must not collide with another request');}
 assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.equal(c.nativeSpawns.length,spawns);
 guards.push({label,httpStatus:r.status,code:v.error?.code??'failed-operation',noNativeWork:true,unchangedSession:true});await persist('guards.json',guards);
}
async function inspect(c,s,b){
 const before=await api(c,`/api/sessions/${s.id}`),diskBefore=durableFacts(await durable(c,s)),spawns=c.nativeSpawns.length;
 const body=inspectBody(s,`inspect-${b.name}`),url=`/api/sessions/${s.id}/inspect-build`,accepted=await api(c,url,body);
 assert.equal((await api(c,url,body)).operationId,accepted.operationId);
 const result=await terminal(c,accepted.operationId);assert.equal(result.kind,'inspect-build');assert.ok(result.buildQuality);assert.equal(result.buildQuality.schema,'bugu.sme.build-quality/v1');
 assert.equal((await api(c,url,body)).operationId,result.id);await rejectInspect(c,s,`${b.name}-request-collision`,{...body,expectedRevision:s.revision+1});
 assert.equal(c.nativeSpawns.length,spawns+1,'One genuine inspector, no build/runtime replay');const native=c.nativeSpawns.at(-1);assert.equal(native.command,pins.author.path);assert.ok(native.args.includes('inspect'));
 assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.deepEqual(durableFacts(await durable(c,s)),diskBefore);
 const dir=path.join(c.config.workRoot,'operations',result.id),files=await tree(dir);
 const logs=files.files.filter(([f])=>f.endsWith('.stdout.log'));assert.equal(logs.length,1);const raw=path.join(dir,logs[0][0]);
 const captured=files.files.filter(([f])=>f.endsWith('.smebank'));assert.equal(captured.length,1);const bank=path.join(dir,captured[0][0]);
 const record={name:b.name,raw,bank,operation:result,session:s,build:b,pins,project:(await durable(c,s)).project.path,native};const input=path.join(root,`${b.name}-quality-input.json`);await persist(`${b.name}-quality-input.json`,record);
 const child=spawn('python3',[path.join(here,'continuation-handoff-quality.oracles.py'),input],{stdio:['ignore','pipe','pipe']});let output='';child.stdout.on('data',b=>output+=b);child.stderr.on('data',b=>output+=b);const code=await deadline(new Promise((resolve,reject)=>{child.once('error',reject);child.once('close',resolve);}),30000,'Python quality verification');await writeFile(path.join(root,`${b.name}-quality-python.log`),output);assert.equal(code,0,output);
 reviews.push({name:b.name,operationId:result.id,raw,bank,independentPython:true,all16Sources:true,unchangedSourceSessionHistory:true});await persist('reviews.json',reviews);return result;
}
const gone=id=>{try{process.kill(id,0);return false;}catch(e){return e.code==='ESRCH';}};
async function direct(args,label){
 const child=spawn(args[0],args.slice(1),{stdio:['ignore','pipe','pipe'],detached:true});let stdout='',stderr='';child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);
 const closed=new Promise((resolve,reject)=>{child.once('error',reject);child.once('close',(code,signal)=>resolve({code,signal}));});let timedOut=false,outcome;try{outcome=await deadline(closed,300000,label+' timeout; preserve evidence');}catch(error){timedOut=true;try{process.kill(-child.pid,'SIGTERM');}catch(e){if(e.code!=='ESRCH')throw e;}try{outcome=await deadline(closed,5000,label+' TERM close timeout');}catch{try{process.kill(-child.pid,'SIGKILL');}catch(e){if(e.code!=='ESRCH')throw e;}outcome=await deadline(closed,5000,label+' KILL close timeout');}}
 await writeFile(path.join(root,label+'.stdout.log'),stdout);await writeFile(path.join(root,label+'.stderr.log'),stderr);
 const receipt={argv:args,pid:child.pid,timedOut,...outcome,pidAbsent:gone(child.pid),groupAbsent:gone(-child.pid)};directProcesses.push({label,...receipt});await persist('direct-processes.json',directProcesses);await persist(label+'-process.json',receipt);assert.equal(timedOut,false,label+' timed out');assert.equal(outcome.code,0,label+': '+stderr);assert.ok(receipt.pidAbsent&&receipt.groupAbsent);return {stdout,receipt};
}
function content(d){return {source:d.draft_sha256,policy:d.policy_sha256,states:d.states,edges:d.edges,initialState:d.initial_state,route:d.route,layout:d.author_layout,cue:d.cue_timing};}
async function checkpoint(c,s,name){
 const previous=s,d=await durable(c,s),before=await tree(d.project.path),planText=JSON.stringify(d.plan)+'\n';
 const body={requestId:'checkpoint-'+name,name,expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true};
 const url=`/api/sessions/${s.id}/checkpoint`;
 const accepted=await api(c,url,body);assert.equal((await api(c,url,body)).operationId,accepted.operationId);
 await api(c,`/api/operations/${accepted.operationId}/cancel`,{},409);
 const result=await terminal(c,accepted.operationId),dir=path.join(c.config.workRoot,'operations',result.id);s=result.session;
 assert.equal(result.receiptStatus,'persisted');assert.equal(result.publication.status,'observed');assert.equal(result.publication.registered,true);
 assert.equal(s.id,previous.id);assert.equal(s.revision,previous.revision+1);assert.notEqual(s.projectId,previous.projectId);assert.deepEqual(content(s.draft),content(previous.draft));
 assert.equal(s.draft.generation,0);assert.equal(s.draft.document_revision,1);assert.equal(s.draft.saved_revision,1);assert.equal(s.actionCount,0);assert.equal(s.draft.dirty,false);assert.equal(s.draft.can_undo,false);assert.equal(s.draft.can_redo,false);assert.equal(s.artifact,null);assert.equal(s.validation.status,'not_run');
 assert.deepEqual(await tree(d.project.path),before);assert.deepEqual(await tree(path.join(dir,'input-project')),before);
 assert.equal(await readFile(path.join(dir,'checkpoint-plan.json'),'utf8'),planText);
 const output=(await durable(c,s)).project.path;const outputTree=await tree(output);
 const retained=t=>t.files.filter(([n])=>!n.startsWith('.sme-v3-history/')&&!['project.toml','source-provenance-v3.json'].includes(n));
 assert.deepEqual(retained(outputTree),retained(before));assert.equal(hash(await readFile(path.join(output,'project.toml'))),previous.draft.draft_sha256);
 const reader=await direct([pins.projectV3.path,'--operation','read','--project',output],name+'-old-reader');const read=JSON.parse(reader.stdout);assert.equal(read.generation,0);assert.equal(read.can_undo,false);assert.equal(read.can_redo,false);
 const receipt=await readJson(path.join(dir,'checkpoint-receipt.json'));assert.equal(receipt.after_project_sha256,previous.draft.draft_sha256);assert.equal(receipt.current_project_sha256,previous.draft.draft_sha256);assert.equal(receipt.before_project_sha256,hash(await readFile(path.join(d.project.path,'project.toml'))));assert.equal(receipt.before_journal_sha256,hash(await readFile(path.join(d.project.path,'.sme-v3-history/journal.json'))));assert.equal(receipt.after_journal_sha256,hash(await readFile(path.join(output,'.sme-v3-history/journal.json'))));assert.equal(receipt.plan_sha256,hash(planText));assert.equal(receipt.plan_actions,d.plan.actions.length);assert.equal(receipt.source_generation,previous.draft.generation);assert.equal(receipt.history_reset,true);assert.equal(receipt.old_history_migrated,false);assert.equal(receipt.original_modified,false);assert.equal(receipt.history_actions,0);const newJournal=await readJson(path.join(output,'.sme-v3-history/journal.json'));assert.deepEqual(newJournal.generations,[]);assert.equal(newJournal.origin_source_sha256,previous.draft.draft_sha256);
 const count=c.nativeSpawns.length;assert.equal((await api(c,url,body)).operationId,result.id);assert.equal(c.nativeSpawns.length,count);await api(c,url,{...body,name:name+' conflict'},409);
 checkpoints.push({label:name,operationId:result.id,originalProject:d.project.path,originalTree:before,output,outputTree,beforeDraft:previous.draft,afterDraft:s.draft,plan:d.plan,receipt,oldReader:read,noncancellable:true,exactRetryNoNewNative:true});await persist('checkpoints.json',checkpoints);await freeze(c,s);return s;
}

async function freeze(c,s){const p=(await durable(c,s)).project.path;frozenSources.push({path:p,tree:await tree(p)});}
const originalSources=await Promise.all(recipe.scenes.flatMap(st=>st.stems).map(async st=>({...st,data:await readFile(path.join(recipeRoot,st.path))})));
assert.equal(originalSources.length,16);assert.equal(Object.keys(pins).length,10);
function uploadBytes(profile){const manifest={schema:'bugu.sme.stem-upload/v1',profile,scenes:STATES.map((name,i)=>({name,stems:STEMS.map((name,j)=>{const st=originalSources[i*4+j];return {name,filename:`${i}-${name}.wav`,bytes:st.data.length,sha256:hash(st.data),license:st.license};})}))};const m=Buffer.from(JSON.stringify(manifest)),h=Buffer.alloc(12);h.write('BUGUSTM1');h.writeUInt32LE(m.length,8);return {manifest,bytes:Buffer.concat([h,m,...originalSources.map(st=>st.data)])};}
const uploads={};for(const name of ['ordinary','cue']){uploads[name]=uploadBytes(name==='cue'?'graph-cue-v3':'graph-v3');await persist(name+'-upload-intentions.json',uploads[name].manifest);}
await persist('source-freeze.json',{backendBefore,harnessBefore,pins,intentionsSha256:hash(await readFile(path.join(root,'test-intentions.json'))),createdBeforeAnyServer:true});
async function upload(c,name){const {bytes}=uploads[name],id='upload-'+name,headers={'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/octet-stream','X-Bugu-Request-Id':id,'X-Bugu-Import-Name':encodeURIComponent(name+' continuation source'),'X-Bugu-Archive-Sha256':hash(bytes),'X-Bugu-Archive-Bytes':String(bytes.length),'X-Bugu-Instance-Id':c.instanceId};const send=()=>fetch(c.origin+'/api/projects/from-stems',{method:'POST',headers,body:bytes});const response=await send(),v=await response.json();assert.equal(response.status,202,JSON.stringify(v));const r=await terminal(c,v.operationId);assert.equal((await (await send()).json()).operationId,r.id);assert.equal((await api(c,'/api/bootstrap')).projects.length,1);return r.session;}
async function sources(c,s,name){const body={expectedRevision:s.revision,expectedSourceSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256},catalog=await api(c,`/api/sessions/${s.id}/media-catalog`,body,200);await persist(name+'-catalog.json',catalog);const source=(await durable(c,s)).project.path,prov=await readJson(path.join(source,'source-provenance.json'));assert.equal(prov.sources.length,16);assert.equal(prov.license_scope,'user_declarations_not_independently_verified');for(let i=0;i<16;i++){const row=prov.sources[i],original=originalSources[i];assert.equal(row.sha256,hash(original.data));assert.equal(row.license,original.license);assert.equal(hash(await readFile(path.join(source,row.path))),row.sha256);}const sound=prov.sources[0];const r=await fetch(c.origin+`/api/sessions/${s.id}/source-audition`,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/json'},body:JSON.stringify({...body,soundId:'sound-0-harmony',expectedFileSha256:sound.sha256})});assert.equal(r.status,200);assert.deepEqual(Buffer.from(await r.arrayBuffer()),originalSources[0].data);await persist(name+'-source-proof.json',{all16ExactOriginalBytes:true,declarationsPreserved:true,unassignedHarmonyAuditionExactBytes:true,catalog});}
try{
 for(const name of ['ordinary','cue']){
  let c=await launch(name+'-author'),s=await upload(c,name);await freeze(c,s);
  assert.deepEqual(s.draft.states.flatMap(st=>st.layers.map(l=>({id:l.id,sound:l.sound_id,gainDb:l.gain_db,segment:st.segment_id}))),BASE);
  s=await command(c,s,'remove-layer',{stateId:'explore',segmentId:'segment-0-explore',layerId:'layer-0-harmony',expectedSoundId:'sound-0-harmony',expectedGainDb:0,expectedLayerCount:4},name+'-remove');
  s=await command(c,s,'set-layer-gain',{stateId:'explore',segmentId:'segment-0-explore',layerId:'layer-1-bass',expectedGainDb:0,gainDb:-12},name+'-gain');
  s=await command(c,s,'remove-edge',{edgeId:'edge-3-dialogue',expectedFrom:'dialogue',expectedTo:'explore'},name+'-topology');
  s=await command(c,s,'set-node-position',intentions.layoutBefore,name+'-layout');
  if(name==='cue')s=await command(c,s,'set-exit-cue',{stateId:'explore',segmentId:'segment-0-explore',cueId:'exit-0-explore',expectedTick:3840,tick:3001},name+'-cue');
  const edited=content(s.draft);s=await command(c,s,'set-layer-gain',{stateId:'explore',segmentId:'segment-0-explore',layerId:'layer-1-bass',expectedGainDb:-12,gainDb:-6},name+'-tail');s=await command(c,s,'undo',{},name+'-undo');assert.deepEqual(content(s.draft),edited);assert.equal(s.draft.can_redo,true);
  const prior=s,old=c;await c.stop();c=await launch(name+'-continue',{recoverFrom:old.config.workRoot});assert.notEqual(c.instanceId,old.instanceId);assert.notEqual(c.token,old.token);assert.equal(c.nativeSpawns.length,0);const recovery=await api(c,'/api/recovery');assert.equal(recovery.diskRecovery.status,'available');assert.deepEqual(await readdir(path.join(c.config.workRoot,'operations')),[]);const restoreBody={candidateId:prior.id,requestId:name+'-restore'};const restored=await op(c,'/api/recovery/restore',restoreBody);s=restored.session;assert.equal((await api(c,'/api/recovery/restore',restoreBody)).operationId,restored.id);assert.deepEqual(s.draft,prior.draft);assert.equal(s.artifact,null);assert.equal(s.validation.status,'not_run');assert.equal(s.draft.can_redo,true);assert.ok(!c.nativeSpawns.some(n=>n.command===pins.runtimeV3.path||n.args.includes('build')||n.args.includes('inspect')));
  s=await command(c,s,'redo',{},name+'-restored-redo');assert.equal(s.draft.states[0].layers[0].gain_db,-6);s=await command(c,s,'undo',{},name+'-restored-undo');assert.deepEqual(content(s.draft),edited);
  await rejectInspect(c,s,name+'-no-recovered-quality');await rejectExport(c,s,name+'-no-recovered-export');
  s=await checkpoint(c,s,name+'-continue-editing-copy');assert.equal(s.draft.generation,0);assert.equal(s.draft.can_redo,false);
  const boundary=s;s=await command(c,s,'set-node-position',intentions.layoutAfter,name+'-further-edit');s=await command(c,s,'undo',{},name+'-new-history-undo');assert.deepEqual(content(s.draft),content(boundary.draft));assert.equal(s.draft.can_undo,false);assert.equal(s.draft.can_redo,true);s=await command(c,s,'redo',{},name+'-new-history-redo');s=await save(c,s,name+' final saved');await freeze(c,s);assert.equal(s.draft.generation,1);assert.deepEqual(s.draft.route.state_ids,STATES);
  const built=await build(c,s,name+'-custom',ROUTE,{expectedLayers:PORTABLE,expectedCounts:intentions.counts,expectedTicks:name==='cue'?intentions.cueTicks:undefined});s=built.s;await sources(c,s,name);
  await rejectInspect(c,s,name+'-old-revision',{...inspectBody(s,name+'-old-quality'),expectedRevision:s.revision-1});await rejectExport(c,s,name+'-old-revision-export',{...exportBody(s,name+'-old-export'),expectedRevision:s.revision-1});
  const review=await inspect(c,s,built.evidence);assert.deepEqual((await api(c,`/api/operations/${review.id}`)).buildQuality,review.buildQuality);await persist(name+'-explicit-quality-get.json',await api(c,`/api/operations/${review.id}`));
  const exported=await performExport(c,s,built.evidence);const last=s,lastOwner=c;await c.stop();c=await launch(name+'-verify-old-owner',{recoverFrom:lastOwner.config.workRoot});assert.equal(c.nativeSpawns.length,0);assert.equal((await fetch(c.origin+last.artifact.url,{headers:{'X-Bugu-Token':c.token}})).status,404);assert.equal((await fetch(c.origin+exported.url,{headers:{'X-Bugu-Token':c.token}})).status,404);await api(c,`/api/operations/${review.id}`,undefined,404);s=(await op(c,'/api/recovery/restore',{candidateId:last.id,requestId:name+'-final-restore'})).session;assert.equal(s.artifact,null);await rejectInspect(c,s,name+'-old-owner-quality',inspectBody(last,name+'-old-owner-quality'));await rejectExport(c,s,name+'-old-owner-export',exportBody(last,name+'-old-owner-export'));await c.stop();
  await persist(name+'-profile-completed.json',{status:'passed',builds:1,freshConsumers:1,recovery:true,checkpoint:true,oldOwnerBlocked:true});console.log('PROFILE COMPLETE '+name);
 }
 for(const f of frozenSources)assert.deepEqual(await tree(f.path),f.tree);for(const checkpoint of checkpoints)assert.deepEqual(await tree(checkpoint.originalProject),checkpoint.originalTree);assert.deepEqual(await tree(recipeRoot),originals.ordinary);assert.deepEqual(await backendIdentity(),backendBefore);for(const [n,h] of Object.entries(harnessBefore))assert.equal(hash(await readFile(path.join(here,n))),h);for(const pin of Object.values(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256);
 const auditFiles=(await tree(root)).files;for(const [relative] of auditFiles){const bytes=await readFile(path.join(root,relative));for(const c of contexts)assert.equal(bytes.includes(Buffer.from(c.token)),false,`Launch token leaked into ${relative}`);}await persist('token-audit.json',{status:'passed',filesChecked:auditFiles.length,launchTokensChecked:contexts.length,secretMaterialStored:false});
 await persist('report.json',{status:'passed',reviews,builds,exports:exportsEvidence,guards,events,checkpoints,directProcesses,sourcePreservation:true,allOwnersClosed:true,limitations:['HTTP/native only; browser blocked before product action.','No device listening, performance or Live claim.']});console.log('PASS continuation handoff; independent PCM pending');
}catch(error){await persist('failure.json',{error:String(error),stack:error.stack,builds,reviews,guards,events});throw error;}finally{const cleanup=[];for(const c of contexts){try{await c.stop();cleanup.push({name:c.name,pid:c.pid,status:'stopped'});}catch(error){cleanupFailed=true;cleanup.push({name:c.name,pid:c.pid,status:'unconfirmed',error:String(error)});}}await persist('cleanup.json',cleanup);if(cleanupFailed)throw Error('Unconfirmed cleanup; preserve evidence.');}
