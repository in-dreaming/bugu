/** Genuine ordinary/Cue checkpoint HTTP, native and lifecycle qualification.
 * Usage: node project-checkpoint-workflow.integration.mjs FRESH_ROOT PINS_JSON V1_RECIPE_JSON OLD_ZIP BOUNDARY_FIXTURE_DIRECTORY
 * Retained original WAVs only. No compilation, fake native tools, source edits,
 * browser or device-audio claim. Current-source oracle witnesses are separate,
 * explicitly test-only native saves outside every production server work root.
 * Follow with project-checkpoint-workflow.oracles.py for independent PCM proof.
 */
import assert from 'node:assert/strict';
import {fork,spawn} from 'node:child_process';
import {readFile,writeFile,mkdir,cp,readdir,lstat} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';

assert.equal(process.argv.length,7,'Usage: project-checkpoint-workflow.integration.mjs FRESH_ROOT PINS_JSON V1_RECIPE_JSON OLD_ZIP BOUNDARY_FIXTURE_DIRECTORY');
const here=path.dirname(fileURLToPath(import.meta.url));
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
const boundaryRoot=path.resolve(process.argv[6]);
const oldZip=path.resolve(process.argv[5]);
const recipeV1=path.resolve(process.argv[4]),recipeRoot=path.dirname(recipeV1);
const hash=b=>createHash('sha256').update(b).digest('hex');
const delay=ms=>new Promise(r=>setTimeout(r,ms));
const readJson=async p=>JSON.parse(await readFile(p,'utf8'));
const persist=async(name,value)=>writeFile(path.join(root,name),JSON.stringify(value,null,2)+'\n');
const STATES=['explore','tension','combat','dialogue'];
const RING=[...STATES,...STATES,'explore'];
const BRANCH_A=['explore','tension','dialogue'];
const BRANCH_B=['explore','combat','dialogue'];
const ZERO=['explore'];
const CYCLE=['explore','combat','dialogue','explore','tension','dialogue','explore','combat','dialogue'];
// FNV-1a is independently used ONLY to compare author identities to receipts.
function stable(id){let n=14695981039346656037n;for(const b of Buffer.from(id))n=BigInt.asUintN(64,(n^BigInt(b))*1099511628211n);return n.toString(16).padStart(16,'0');}
async function tree(dir){const files=[];let bytes=0;async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const file=path.join(d,e.name);if(e.isDirectory())await walk(file);else{assert.ok(e.isFile(),'Evidence inputs must not contain symlinks.');assert.equal((await lstat(file)).nlink,1,'Input/evidence files must be independently owned');const data=await readFile(file);bytes+=data.length;files.push([path.relative(dir,file),hash(data)]);}}}await walk(dir);files.sort((a,b)=>a[0].localeCompare(b[0]));return {sha256:hash(JSON.stringify(files)),bytes,files};}
const boundaryBefore=await tree(boundaryRoot);
const oldZipHash=hash(await readFile(oldZip));
const original=await tree(recipeRoot),recipeText=await readFile(recipeV1,'utf8'),recipeObject=JSON.parse(recipeText);
assert.equal(recipeObject.schema,'bugu.sme.scene-recipe/v1');assert.equal(recipeObject.scenes.flatMap(s=>s.stems).length,16);
for(const [role,pin] of Object.entries(pins)){const bytes=await readFile(pin.path);assert.equal(hash(bytes),pin.sha256,role);assert.equal(bytes.subarray(0,4).toString('hex'),'7f454c46',`${role} must be pinned ELF`);}
assert.ok(pins.projectV3&&pins.runtimeV3&&pins.checkpointV3);assert.equal(Object.keys(pins).length,9);
const v2Root=path.join(root,'owned-v2-recipe');await cp(recipeRoot,v2Root,{recursive:true,errorOnExist:true});
const recipeV2=path.join(v2Root,path.basename(recipeV1)),v2Text=recipeText.replace('"bugu.sme.scene-recipe/v1"','"bugu.sme.scene-recipe/v2"');
await writeFile(recipeV2,v2Text);assert.deepEqual({...JSON.parse(v2Text),schema:recipeObject.schema},recipeObject);
const v2Before=await tree(v2Root);
assert.deepEqual(v2Before.files.filter(([f])=>f!==path.basename(recipeV2)),original.files.filter(([f])=>f!==path.basename(recipeV1)));
async function backendIdentity(){const backendNames=[...(await readdir(path.join(here,'..'))).filter(f=>f.endsWith('.ts')),'web/app.ts','web/index.html','web/style.css'].sort();return Object.fromEntries(await Promise.all(backendNames.map(async f=>[f,hash(await readFile(path.join(here,'..',f)))])));}
async function nativeSourceIdentity(){const files={};for(const dir of ['src','tools/sme_authoring','tools/sme_debug']){async function walk(rel){for(const e of await readdir(path.join(here,'../../..',rel),{withFileTypes:true})){const f=path.join(rel,e.name);if(e.isDirectory())await walk(f);else if(e.isFile()&&f.endsWith('.zig'))files[f]=hash(await readFile(path.join(here,'../../..',f)));}}await walk(dir);}return files;}
const nativeSourcesBefore=await nativeSourceIdentity();
const backendBefore=await backendIdentity();
const harnessNames=['project-checkpoint-workflow.integration.mjs','project-checkpoint-workflow.oracles.py','portable-export-v3.oracles.py','draft-audition-workflow.oracles.py'];
const harnessBefore=Object.fromEntries(await Promise.all(harnessNames.map(async n=>[n,hash(await readFile(path.join(here,n)))])));await mkdir(path.join(root,'frozen-harnesses'));for(const n of harnessNames)await writeFile(path.join(root,'frozen-harnesses',n),await readFile(path.join(here,n)));await persist('harness-identities.json',harnessBefore);
await persist('input-identities.json',{recipeV1,original,oldZip,oldZipHash,boundaryRoot,boundaryBefore,recipeV2,v2Before,executables:pins,backendBefore,nativeSourcesBefore});

const contexts=[],events=[],builds=[],rejections=[],checkpoints=[],directProcesses=[];let cleanupFailed=false;
// Observe genuine native spawn/close events in the test owner. This changes no
// native argv, executable, output, timing or production code. Polling /proc is
// unreliable when the execution service presents separate PID namespaces.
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
async function launch(name,{recoverFrom,executables=pins,recipe=recipeV1,projects=[]}={}){
 const config={workRoot:path.join(root,name),executables,projects,recipes:[{id:'recipe',name:'Retained original recipe',path:recipe}],...(recoverFrom?{recoverFrom}:{})};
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
function facts(s){return {projectId:s.projectId,revision:s.revision,actionCount:s.actionCount,generation:s.generation,saved:s.saved,draft:s.draft,validation:s.validation};}
const durable=async(c,s)=>readJson(path.join(c.config.workRoot,'sessions',`${s.id}.restart.json`));
function durableFacts(d){return {project:d.project,revision:d.revision,draftHash:d.draftHash,dirty:d.dirty,generation:d.generation,plan:d.plan,v3:d.v3};}
function routeRequest(s,states){return {stateIds:states,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};}
function buildBody(s,name,states,saved=false){return {requestId:`build-${name}`,expectedRevision:s.revision,...(!saved?{expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256}:{}),...(states?{route:routeRequest(s,states)}:{})};}
async function reject(c,s,label,body,status=400,endpoint='draft-audition'){const count=c.nativeSpawns.length,before=await readdir(path.join(c.config.workRoot,'operations')),beforeSession=await api(c,`/api/sessions/${s.id}`);const result=await api(c,`/api/sessions/${s.id}/${endpoint}`,body,status);assert.ok(result.error?.code);assert.deepEqual(await readdir(path.join(c.config.workRoot,'operations')),before,`${label} allocated an operation`);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),beforeSession,`${label} changed session`);assert.equal(c.nativeSpawns.length,count);rejections.push({label,status,code:result.error.code,beforeOperation:true,noNative:true});await persist('rejections.json',rejections);return result;}
async function command(c,s,type,fields,label){return (await op(c,`/api/sessions/${s.id}/commands`,{requestId:label,expectedRevision:s.revision,action:{type,...fields,...(['undo','redo'].includes(type)?{}:{expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256})}})).session;}
async function save(c,s,name){const result=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:`save-${name.replaceAll(" ","-")}`,expectedRevision:s.revision,name});assert.equal(result.publication.status,'observed');assert.equal(result.publication.registered,true);assert.equal(result.session.draft.dirty,false);return result.session;}
async function create(c,profile,name){const result=await op(c,'/api/projects/create',{recipeId:'recipe',requestId:`create-${name}`,name,profile});assert.equal(result.publication.registered,true);return result;}

// Intentionally authored before any invocation. Never infer gain, route or track
// expectations from runtime PCM, bank output or the current native draft.
const STEMS=['harmony','bass','motif','percussion'];
const BASE=STATES.flatMap((state,i)=>STEMS.map((stem,j)=>({id:`layer-${i*4+j}-${stem}`,sound:`sound-${i*4+j}-${stem}`,gainDb:0,segment:`segment-${i}-${state}`})));
const EDITED=BASE.slice(1).map(l=>l.id==='layer-1-bass'?{...l,gainDb:-12}:l);
const TICK_VALUES=[3001,3840,3840,3840];
const intentions={states:STATES,baseLayers:BASE,editedLayers:EDITED,baseCounts:[4,4,4,4],editedCounts:[3,4,4,4],ring:RING,branchA:BRANCH_A,branchB:BRANCH_B,zero:ZERO,repeated:CYCLE,cueTicks:TICK_VALUES,cueExitFrames:[75025,96000,96000,96000],cueQuantum:256,wrongGainDb:0};
await persist('test-intentions.json',intentions);
const witnesses=[],exportsEvidence=[],frozenSources=[];
const gone=id=>{try{process.kill(id,0);return false;}catch(e){return e.code==='ESRCH';}};
async function direct(args,label){
 const child=spawn(args[0],args.slice(1),{stdio:['ignore','pipe','pipe'],detached:true});let stdout='',stderr='';child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);
 const closed=new Promise((resolve,reject)=>{child.once('error',reject);child.once('close',(code,signal)=>resolve({code,signal}));});let timedOut=false,outcome;try{outcome=await deadline(closed,300000,label+' timeout; preserve evidence');}catch(error){timedOut=true;try{process.kill(-child.pid,'SIGTERM');}catch(e){if(e.code!=='ESRCH')throw e;}try{outcome=await deadline(closed,5000,label+' TERM close timeout');}catch{try{process.kill(-child.pid,'SIGKILL');}catch(e){if(e.code!=='ESRCH')throw e;}outcome=await deadline(closed,5000,label+' KILL close timeout');}}
 await writeFile(path.join(root,label+'.stdout.log'),stdout);await writeFile(path.join(root,label+'.stderr.log'),stderr);
 const receipt={argv:args,pid:child.pid,timedOut,...outcome,pidAbsent:gone(child.pid),groupAbsent:gone(-child.pid)};directProcesses.push({label,...receipt});await persist('direct-processes.json',directProcesses);await persist(label+'-process.json',receipt);assert.equal(timedOut,false,label+' timed out');assert.equal(outcome.code,0,label+': '+stderr);assert.ok(receipt.pidAbsent&&receipt.groupAbsent);return {stdout,receipt};
}
async function witness(c,s,dir,name,nonRoutePlan){
 const captured=path.join(dir,'input-project'),before=await tree(captured),text=JSON.stringify(nonRoutePlan)+'\n';assert.equal(hash(text),s.draft.plan_sha256);
 if(!s.draft.source_dirty){assert.equal(hash(await readFile(path.join(captured,'project.toml'))),s.draft.draft_sha256);return {project:captured,kind:'unchanged-captured-current-source',sourceHash:s.draft.draft_sha256};}
 const testRoot=path.join(root,`${name}-test-only-source-witness`);await mkdir(testRoot);
 const planFile=path.join(testRoot,'non-route-plan.json');await writeFile(planFile,text);const project=path.join(testRoot,'project');
 const run=await direct([pins.projectV3.path,'--operation','save','--project',captured,'--plan',planFile,'--output-dir',project],name+'-test-only-witness');
 const saved=JSON.parse(run.stdout);assert.equal(saved.after_project_sha256,s.draft.draft_sha256);assert.equal(hash(await readFile(path.join(project,'project.toml'))),s.draft.draft_sha256);assert.deepEqual(await tree(captured),before,'Test witness mutated audition capture');
 const result={project,kind:'test-only-native-save-source-witness',notProductionSave:true,notRegistered:true,generationAndHistoryNotAuditionAuthority:true,sourceHash:s.draft.draft_sha256,capturedSourceHash:hash(await readFile(path.join(captured,'project.toml'))),planSha256:hash(text),process:run.receipt};witnesses.push(result);await persist('test-only-witnesses.json',witnesses);return result;
}
async function freeze(c,s){const p=(await durable(c,s)).project.path;frozenSources.push({path:p,tree:await tree(p)});}
async function audioStatus(c,a,status){const r=await fetch(c.origin+a.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(r.status,status);await r.arrayBuffer();}
async function build(c,s,name,intended,{custom=true,saved=false,expectedLayers=EDITED,expectedCounts=[3,4,4,4],expectedTicks,negativeRoute,conflictingRoute}={}){
 const selected=[expectedLayers[0],expectedLayers.find(l=>l.segment==='segment-1-tension')].filter((l,i,a)=>l&&a.indexOf(l)===i);
 const expectedRoute=path.join(root,`${name}-expected-route.json`);await writeFile(expectedRoute,JSON.stringify(intended)+'\n');
 let negativeExpectedRoute;if(negativeRoute){negativeExpectedRoute=path.join(root,`${name}-wrong-valid-route.json`);await writeFile(negativeExpectedRoute,JSON.stringify(negativeRoute)+'\n');}
 assert.deepEqual(s.draft.states.map(st=>st.layers.length),expectedCounts);assert.deepEqual(s.draft.states.flatMap(st=>st.layers.map(l=>({id:l.id,sound:l.sound_id,gainDb:l.gain_db,segment:st.segment_id}))),expectedLayers);
 const baseline=facts(s),disk=await durable(c,s),priorDurable=durableFacts(disk),catalog=(await api(c,'/api/bootstrap')).projects,sourceBefore=await tree(disk.project.path),spawns=c.nativeSpawns.length;
 await persist(`${name}-frozen-expectations.json`,{intended,expectedLayers,expectedCounts,expectedTicks,sessionFacts:baseline,nonRoutePlan:disk.plan});
 const endpoint=saved?'build':'draft-audition',body=buildBody(s,name,custom?intended:undefined,saved),url=`/api/sessions/${s.id}/${endpoint}`;
 const accepted=await api(c,url,body);assert.equal((await api(c,url,body)).operationId,accepted.operationId);
 if(conflictingRoute)await reject(c,s,name+'-inflight-id-conflict',{...body,route:routeRequest(s,conflictingRoute)},409,endpoint);
 const result=await terminal(c,accepted.operationId,false),dir=path.join(c.config.workRoot,'operations',result.id);
 assert.equal(result.status,'succeeded',JSON.stringify(result));assert.equal(result.kind,endpoint);assert.equal(result.publication,undefined,'Audition/build cannot publish an editable project');
 assert.deepEqual(facts(result.session),baseline);assert.deepEqual(durableFacts(await durable(c,s)),priorDurable);assert.deepEqual((await api(c,'/api/bootstrap')).projects,catalog);assert.deepEqual(await tree(disk.project.path),sourceBefore);
 const capture=await tree(path.join(dir,'input-project'));assert.deepEqual(capture,sourceBefore,'Build must capture exact immutable registered tree');
 const observed=c.nativeSpawns.slice(spawns);if(!saved)assert.deepEqual(observed.map(x=>x.command===pins.runtimeV3.path?'runtime':x.args[x.args.indexOf('--operation')+1]),['preview','build','runtime'],'Production audition must have no native save/publication');
 assert.equal((await api(c,url,body)).operationId,result.id);assert.equal(c.nativeSpawns.length,spawns+observed.length,'Idempotent retry spawned native work');
 if(conflictingRoute)await reject(c,result.session,name+'-completed-id-conflict',{...body,route:routeRequest(s,conflictingRoute)},409,endpoint);
 const artifact=result.artifact;assert.ok(artifact);assert.deepEqual(artifact,result.session.artifact);const a=artifact.routeAudition;
 const expectedEdges=intended.slice(1).map((to,i)=>s.draft.edges.find(e=>e.from===intended[i]&&e.to===to).id),expectedStop=Math.floor(intended.slice(0,-1).reduce((n,id)=>n+(expectedTicks?expectedTicks[STATES.indexOf(id)]*25:96000),0)/256)*256+51200;
 assert.equal(a.schema,'bugu.sme.route-audition/v1');assert.equal(a.mode,custom?'custom':'default');assert.deepEqual(a.stateIds,intended);assert.deepEqual(a.edgeIds,expectedEdges);assert.equal(a.sourceSha256,s.draft.draft_sha256);assert.equal(a.policySha256,s.draft.policy_sha256);assert.equal(a.stopAtFrame,expectedStop);
 const planBytes=await readFile(path.join(dir,'build-plan.json')),plan=JSON.parse(planBytes);assert.equal(hash(planBytes),a.planSha256);assert.deepEqual(plan.route,custom?intended:undefined);assert.deepEqual(plan.actions,disk.plan.actions,'Complete cumulative action history must be used');
 if(!saved){const d=artifact.draftAudition;assert.ok(d);assert.equal(d.schema,'bugu.sme.draft-audition/v1');for(const [k,v] of Object.entries({baseProjectSha256:s.draft.base_project_sha256,authoritySha256:s.draft.authority_sha256,savedRevision:s.draft.saved_revision,documentRevision:s.draft.document_revision,generation:s.draft.generation,draftPlanSha256:s.draft.plan_sha256,actionCount:s.actionCount,dirty:s.draft.dirty,sourceDirty:s.draft.source_dirty,historyDirty:s.draft.history_dirty}))assert.equal(d[k],v,'draftAudition.'+k);}
 else assert.equal(artifact.draftAudition,undefined);
 const runtime=await readJson(path.join(dir,'render/report.json'));assert.equal(runtime.result,'passed');assert.equal(runtime.route_state_count,intended.length);assert.equal(runtime.route_edge_count,intended.length-1);assert.deepEqual(runtime.route_state_ids,intended.map(stable));assert.equal(runtime.script_actions_completed,intended.length+1);
 for(const key of ['worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','host_completion_observation_complete'])assert.equal(runtime[key],true,key);
 for(const key of ['shutdown_sample_leases','shutdown_live_instances','provider_live','host_completion_dropped'])assert.equal(runtime[key],0,key);
 assert.equal(runtime.provider_opened,16);assert.equal(runtime.provider_closed,16);assert.equal(runtime.host_completion_count,intended.reduce((n,id)=>n+expectedCounts[STATES.indexOf(id)],0));
 const stop=runtime.requests.at(-1);assert.equal(stop.operation,'stop');assert.equal(stop.terminal,'executed');assert.ok(stop.submitted_frame>=expectedStop&&stop.settled_frame<=expectedStop+50944);
 const response=await fetch(c.origin+artifact.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(response.status,200);const wav=Buffer.from(await response.arrayBuffer());assert.equal(hash(wav),artifact.sha256);assert.equal(hash(wav),runtime.output_sha256);
 const sourceWitness=await witness(c,s,dir,name,disk.plan);assert.deepEqual((await api(c,'/api/bootstrap')).projects,catalog);assert.deepEqual(facts(await api(c,`/api/sessions/${s.id}`)),baseline);
 const evidence={name,status:result.status,kind:endpoint,operationId:result.id,revision:s.revision,mode:a.mode,project:sourceWitness.project,sourceWitness,bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,intendedStateIds:intended,intendedEdgeIds:expectedEdges,negativeExpectedRoute,expectedExitTicks:expectedTicks,expectedStateTrackCounts:expectedCounts,expectedLayers:selected,allExpectedLayers:expectedLayers,expectedStopAtFrame:expectedStop,sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,wavSha256:hash(wav),routeAudition:a,draftAudition:artifact.draftAudition,allSixteenSourcesResolved:runtime.resolved_sources.length===16,stopAndDrainageVerified:true,nativeInvocations:observed,unchangedCatalogSourceHistoryRevisionValidation:true,independentPcmOracleRun:false};
 builds.push(evidence);await persist('builds-progress.json',builds);return {s:result.session,evidence,artifact,body};
}
function removeFields(s,id){const st=s.draft.states.find(st=>st.layers.some(l=>l.id===id)),l=st.layers.find(l=>l.id===id);return {stateId:st.id,segmentId:st.segment_id,layerId:id,expectedSoundId:l.sound_id,expectedGainDb:l.gain_db,expectedLayerCount:st.layers.length};}
async function edits(c,s,cue=false){
 if(cue){const q=s.draft.cue_timing.states.find(x=>x.state==='explore');s=await command(c,s,'set-exit-cue',{stateId:'explore',segmentId:q.segment,cueId:q.cue,expectedTick:q.tick,tick:3001},c.name+'-cue75025');}
 s=await command(c,s,'remove-layer',removeFields(s,'layer-0-harmony'),c.name+'-remove');
 s=await command(c,s,'set-layer-gain',{stateId:'explore',segmentId:'segment-0-explore',layerId:'layer-1-bass',expectedGainDb:0,gainDb:-12},c.name+'-gain');
 for(const [edgeId,fromId,toId] of [['audition-explore-combat','explore','combat'],['audition-tension-dialogue','tension','dialogue']])s=await command(c,s,'add-edge',{edgeId,fromId,toId},c.name+'-'+edgeId);
 assert.equal(s.draft.source_dirty,true);return s;
}
function exportBody(s,id){return {requestId:id,expectedRevision:s.revision,artifactId:s.artifact?.id??'no-current-artifact',expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};}
async function rejectExport(c,s,label){const before=await api(c,`/api/sessions/${s.id}`),spawns=c.nativeSpawns.length;const r=await fetch(c.origin+`/api/sessions/${s.id}/export`,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/json'},body:JSON.stringify(exportBody(s,label))}),v=await r.json();assert.ok([400,409,422].includes(r.status),JSON.stringify(v));assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.equal(c.nativeSpawns.length,spawns);rejections.push({label,httpStatus:r.status,code:v.error.code,noNative:true,draftDirty:s.draft.dirty});await persist('rejections.json',rejections);}
async function savedExport(c,s,b){
 const before=await api(c,`/api/sessions/${s.id}`),spawns=c.nativeSpawns.length,body=exportBody(s,'saved-build-export'),accepted=await api(c,`/api/sessions/${s.id}/export`,body),result=await terminal(c,accepted.operationId),e=result.portableExport;assert.ok(e);assert.equal(c.nativeSpawns.length,spawns);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);
 const r=await fetch(c.origin+e.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(r.status,200);const bytes=Buffer.from(await r.arrayBuffer());assert.equal(hash(bytes),e.sha256);assert.equal(bytes.length,e.bytes);
 assert.equal(bytes.includes(Buffer.from(c.token)),false,'ZIP must not contain runtime credentials');const zip=path.join(root,c.name+'-saved-build.zip');await writeFile(zip,bytes);const input={name:'saved-build',zip,extract:path.join(root,c.name+'-saved-build-extracted'),sourceProject:(await durable(c,s)).project.path,wav:path.join(b.render,'output.wav'),session:s,export:e,pins,forbidden:[root,recipeRoot,pins.projectV3.path]};const inspection=path.join(root,c.name+'-saved-build-inspection-input.json');await writeFile(inspection,JSON.stringify(input,null,2)+'\n');await direct(['python3',path.join(here,'portable-export-v3.oracles.py'),'inspect',inspection],c.name+'-independent-saved-zip-inspection');exportsEvidence.push(input);await persist('exports.json',exportsEvidence);return {zip,bytes};
}
async function restore(c,prior,old){assert.ok(prior.artifact?.draftAudition,'Restart must begin from a current audition artifact');await audioStatus(c,prior.artifact,404);assert.notEqual(c.pid,old.pid);assert.notEqual(c.token,old.token);assert.notEqual(c.instanceId,old.instanceId);assert.equal(c.nativeSpawns.length,0);const view=await api(c,'/api/recovery');assert.equal(view.diskRecovery.status,'available');assert.deepEqual(await readdir(path.join(c.config.workRoot,'operations')),[]);const candidate=view.diskRecovery.candidates.find(x=>x.id===prior.id);assert.ok(candidate);const result=await op(c,'/api/recovery/restore',{requestId:'explicit-restore',candidateId:candidate.id});assert.deepEqual(result.session.draft,prior.draft);assert.equal(result.session.actionCount,prior.actionCount);assert.equal(result.session.artifact,null);assert.equal(result.session.validation.status,'not_run');assert.equal((await durable(c,result.session)).plan.route,undefined);assert.ok(!c.nativeSpawns.some(x=>x.command===pins.runtimeV3.path||x.args.includes('build')));checkpoints.push({label:'explicit-restart-restores-draft-no-audio',nativeFreeDiscovery:true,noBuildOrRuntime:true,actionCount:prior.actionCount});return result.session;}
async function cancelNative(c,s){
 const before=facts(s),priorArtifact=s.artifact,body=buildBody(s,'cancel-real-native',CYCLE);const spawned=new Promise(resolve=>{function listener(m){if(m?.nativeSpawn&&m.nativeSpawn.command===pins.projectV3.path&&m.nativeSpawn.args.includes('build')){c.child.off('message',listener);resolve(m.nativeSpawn);}}c.child.on('message',listener);});const accepted=await api(c,`/api/sessions/${s.id}/draft-audition`,body);const observed=await deadline(spawned,60000,'No genuine native build spawn');await api(c,`/api/operations/${accepted.operationId}/cancel`,{},200);const result=await terminal(c,accepted.operationId,false);assert.equal(result.status,'cancelled');assert.equal(result.artifact,undefined);assert.deepEqual(result.session.artifact,priorArtifact,'Cancelled audition must not install a new artifact');assert.deepEqual(facts(result.session),before);assert.equal(result.session.locked,false);const closed=c.nativeCloses.find(x=>x.pid===observed.pid);assert.ok(closed);if(priorArtifact)await audioStatus(c,priorArtifact,200);checkpoints.push({label:'genuine-native-build-cancellation',observed,closed,noNewArtifact:true,priorArtifactPreserved:priorArtifact?.id});await persist('checkpoints.json',checkpoints);return result.session;
}
async function negatives(c,s){const body=buildBody(s,'guards',BRANCH_A);for(const field of ['expectedRevision','expectedDraftSha256','expectedPlanSha256'])await reject(c,s,'stale-'+field,{...body,requestId:'stale-'+field,[field]:field==='expectedRevision'?s.revision-1:'0'.repeat(64)},409);await reject(c,s,'unknown-request-field',{...body,requestId:'unknown-request-field',source:'untrusted'});await reject(c,s,'missing-plan-hash',Object.fromEntries(Object.entries({...body,requestId:'missing-plan-hash'}).filter(([k])=>k!=='expectedPlanSha256')));await reject(c,s,'unsaved-normal-build',buildBody(s,'unsaved-normal-build',BRANCH_A,true),409,'build');}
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
async function upload(c,zip,name){const r=await fetch(c.origin+'/api/projects/import',{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/zip','X-Bugu-Request-Id':'import-'+name.toLowerCase().replaceAll(' ','-'),'X-Bugu-Import-Name':encodeURIComponent(name),'X-Bugu-Archive-Sha256':hash(zip),'X-Bugu-Archive-Bytes':String(zip.length),'X-Bugu-Instance-Id':c.instanceId},body:zip,signal:AbortSignal.timeout(30000)});const v=await r.json();assert.equal(r.status,202,JSON.stringify(v));return terminal(c,v.operationId);}
const pcmEqualities=[];
try{
 for(const profile of ['ordinary','cue']){
  const cue=profile==='cue';let c=await launch(profile+'-author',{recipe:cue?recipeV2:recipeV1});assert.equal((await api(c,'/api/bootstrap')).capabilities.graphCheckpointV3,true);
  let s=(await create(c,cue?'graph-cue-v3':'graph-v3',profile)).session;await freeze(c,s);
  s=await checkpoint(c,s,profile+'-clean');
  s=await edits(c,s,cue);s=await command(c,s,'set-node-position',{stateId:'explore',x:123,y:456},profile+'-layout');
  s=await command(c,s,'set-layer-gain',{stateId:'explore',segmentId:'segment-0-explore',layerId:'layer-1-bass',expectedGainDb:-12,gainDb:-6},profile+'-redo-tail-gain');s=await command(c,s,'undo',{},profile+'-redo-tail-undo');assert.equal(s.draft.source_dirty,true);assert.equal(s.draft.can_redo,true);
  const options={expectedTicks:cue?TICK_VALUES:undefined};
  const before=await build(c,s,profile+'-before',BRANCH_A,options);s=before.s;
  s=await checkpoint(c,s,profile+'-dirty');await audioStatus(c,before.artifact,409);
  const after=await build(c,s,profile+'-after',BRANCH_A,options);s=after.s;assert.equal(after.evidence.wavSha256,before.evidence.wavSha256);pcmEqualities.push({profile,before:before.evidence.name,after:after.evidence.name,sha256:after.evidence.wavSha256});
  const first=checkpoints.at(-1).outputTree;const priorOwner=c,priorSession=s;await c.stop();c=await launch(profile+'-continue',{recoverFrom:priorOwner.config.workRoot});const checkpointRecovery=await api(c,'/api/recovery');assert.equal(checkpointRecovery.diskRecovery.status,'available');const checkpointCandidate=checkpointRecovery.diskRecovery.candidates.find(x=>x.id===priorSession.id);assert.ok(checkpointCandidate&&!checkpointCandidate.blocked);assert.equal(c.nativeSpawns.length,0);s=(await op(c,'/api/recovery/restore',{candidateId:checkpointCandidate.id,requestId:'restore-checkpoint'})).session;assert.deepEqual(content(s.draft),content(priorSession.draft));assert.equal(s.artifact,null);
  s=await checkpoint(c,s,profile+'-repeated');assert.deepEqual(checkpoints.at(-1).outputTree,first,'Repeated checkpoint must have identical bytes and no ancestry growth');
  s=await command(c,s,'set-node-position',{stateId:'explore',x:321,y:654},profile+'-new-history');s=await command(c,s,'undo',{},profile+'-history-undo');assert.equal(s.draft.source_dirty,false);assert.equal(s.draft.history_dirty,true);assert.equal(s.draft.can_redo,true);
  s=await checkpoint(c,s,profile+'-history-only-redo-tail');
  s=await command(c,s,'set-node-position',{stateId:'explore',x:222,y:333},profile+'-continued-edit');s=(await build(c,s,profile+'-continued-draft',BRANCH_A,options)).s;
  s=await save(c,s,profile+' continued saved');await freeze(c,s);assert.equal(s.draft.generation,1);
  const normal=await build(c,s,profile+'-saved',BRANCH_A,{...options,saved:true});s=normal.s;const exported=await savedExport(c,s,normal.evidence);const expected=content(s.draft);await c.stop();
  const i=await launch(profile+'-import');const imported=await upload(i,exported.bytes,profile+' new history');s=imported.session;assert.deepEqual(content(s.draft),expected);assert.equal(s.draft.generation,1);assert.equal(s.artifact,null);const importedDisk=await durable(i,s);const journal=await readJson(path.join(importedDisk.project.path,'.sme-v3-history/journal.json'));assert.equal(journal.generations.length,1);assert.equal(JSON.parse(journal.generations[0].plan).actions.length,1);await persist(profile+'-imported-new-history.json',{journal,draft:s.draft});await i.stop();
  const r=await launch(profile+'-restart',{recoverFrom:i.config.workRoot});const recovery=await api(r,'/api/recovery');assert.equal(recovery.diskRecovery.status,'available');const candidate=recovery.diskRecovery.candidates.find(x=>x.id===s.id);assert.ok(candidate&&!candidate.blocked);assert.equal(r.nativeSpawns.length,0);s=(await op(r,'/api/recovery/restore',{candidateId:candidate.id,requestId:'restore-new-history'})).session;assert.deepEqual(content(s.draft),expected);assert.equal(s.artifact,null);
  const rebuilt=await build(r,s,profile+'-imported',BRANCH_A,{...options,saved:true});assert.equal(rebuilt.evidence.wavSha256,normal.evidence.wavSha256);pcmEqualities.push({profile,before:normal.evidence.name,after:rebuilt.evidence.name,sha256:normal.evidence.wavSha256});await r.stop();
 }
 const boundaryResults=[];
 for(const mode of ['generation8-actions64','generation7-actions63']){
  const fixture=path.join(boundaryRoot,mode),fixtureBefore=await tree(fixture),owned=path.join(root,mode+'-owned');await cp(fixture,owned,{recursive:true,errorOnExist:true});assert.deepEqual(await tree(owned),fixtureBefore);
  const read=JSON.parse((await direct([pins.projectV3.path,'--operation','read','--project',owned],mode+'-fixture-old-read')).stdout);const journal=await readJson(path.join(owned,'.sme-v3-history/journal.json'));const savedActions=journal.generations.reduce((n,g)=>n+JSON.parse(g.plan).actions.length,0);assert.equal(savedActions,mode==='generation8-actions64'?64:63);assert.equal(read.generation,mode==='generation8-actions64'?8:7);
  const c=await launch(mode,{projects:[{id:'boundary',name:mode,path:owned}]});let s=(await op(c,'/api/sessions',{projectId:'boundary',requestId:'open-boundary'})).session;
  const fields={stateId:'explore',x:987,y:654};
  if(savedActions===64){const nativeBefore=c.nativeSpawns.length;const rejected=await op(c,`/api/sessions/${s.id}/commands`,{requestId:'over-generation-limit',expectedRevision:s.revision,action:{type:'set-node-position',...fields,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}},false);assert.equal(rejected.status,'failed');assert.ok(rejected.diagnostics.some(d=>d.code==='generation_limit'));assert.equal(rejected.receiptStatus,'persisted');assert.equal(rejected.publication,undefined);assert.equal(c.nativeSpawns.length,nativeBefore);assert.deepEqual(content(rejected.session.draft),content(s.draft));assert.deepEqual(content((await api(c,`/api/sessions/${s.id}`)).draft),content(s.draft));assert.deepEqual(await tree(owned),fixtureBefore);}
  else{s=await command(c,s,'set-node-position',fields,'pending-action64');assert.equal(s.actionCount,1);const before=s;const rejected=await op(c,`/api/sessions/${s.id}/commands`,{requestId:'over-history-limit',expectedRevision:s.revision,action:{type:'set-node-position',stateId:'explore',x:988,y:654,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}},false);assert.equal(rejected.status,'failed');assert.equal(rejected.receiptStatus,'persisted');assert.equal(rejected.publication,undefined);assert.deepEqual(content(rejected.session.draft),content(before.draft));assert.deepEqual(content((await api(c,`/api/sessions/${s.id}`)).draft),content(before.draft));assert.deepEqual(await tree(owned),fixtureBefore);s=await api(c,`/api/sessions/${s.id}`);assert.equal(s.actionCount,1);}
  const before=s;s=await checkpoint(c,s,mode+'-checkpoint');assert.equal(checkpoints.at(-1).receipt.source_history_actions,savedActions);assert.equal(checkpoints.at(-1).receipt.plan_actions,savedActions===64?0:1);s=await command(c,s,'set-node-position',{stateId:'explore',x:999,y:555},mode+'-continued-edit');assert.equal(s.actionCount,1);assert.equal(s.draft.generation,0);assert.deepEqual(await tree(fixture),fixtureBefore);assert.deepEqual(await tree(owned),fixtureBefore);boundaryResults.push({mode,savedActions,before:before.draft,after:s.draft,checkpoint:checkpoints.at(-1).receipt,oldReaderVerified:true,freshNlink1Copy:true});await persist('http-boundaries.json',boundaryResults);await c.stop();
 }
 const old=await launch('old-zip-compatibility');const oldImported=await upload(old,await readFile(oldZip),'prior actual ZIP');assert.equal(oldImported.publication.registered,true);assert.equal(oldImported.session.artifact,null);assert.ok(oldImported.session.draft.generation>0);await persist('old-zip-compatibility.json',{oldZip,sha256:oldZipHash,operation:oldImported});await old.stop();
 for(const f of frozenSources)assert.deepEqual(await tree(f.path),f.tree,'Registered editable tree changed');for(const p of checkpoints)assert.deepEqual(await tree(p.originalProject),p.originalTree,'Original saved project/history changed');assert.deepEqual(await tree(boundaryRoot),boundaryBefore);assert.equal(hash(await readFile(oldZip)),oldZipHash);assert.deepEqual(await tree(recipeRoot),original);assert.deepEqual(await tree(v2Root),v2Before);assert.deepEqual(await backendIdentity(),backendBefore,'Backend changed during qualification');
 assert.deepEqual(await nativeSourceIdentity(),nativeSourcesBefore,'Native source changed during qualification');
 for(const [n,h] of Object.entries(harnessBefore))assert.equal(hash(await readFile(path.join(here,n))),h,'Harness changed during qualification');for(const [role,pin] of Object.entries(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256,'Changed native pin '+role);
 let scannedTextFiles=0;const forbiddenHosts=['blob.core.windows.net','amazonaws.com','oaiusercontent.com'];async function auditText(dir){for(const e of await readdir(dir,{withFileTypes:true})){const file=path.join(dir,e.name);if(e.isDirectory())await auditText(file);else if(/\.(?:json|log|txt|mjs|py|md|toml|stdout|stderr)$/.test(file)){const bytes=await readFile(file);for(const c of contexts)assert.equal(bytes.includes(Buffer.from(c.token)),false,'Runtime credential leaked in '+path.relative(root,file));const text=bytes.toString('utf8');for(const match of text.matchAll(/https?:\/\/[^\s"'<>]+/g)){let u;try{u=new URL(match[0]);}catch{continue;}assert.ok(!forbiddenHosts.some(h=>u.hostname.endsWith(h)),'Private transfer URL in '+path.relative(root,file));}scannedTextFiles++;}}}await auditText(root);await persist('credential-audit.json',{status:'passed',scannedTextFiles,actualRuntimeTokensChecked:contexts.length,actualRuntimeTokenValuesPersisted:false,privateTransferUrlsFound:false});
 const nativeBreakdown={};for(const c of contexts)for(const n of c.nativeSpawns){const role=Object.entries(pins).find(([,p])=>p.path===n.command)?.[0]??n.command;const key=role==='projectV3'?role+':'+n.args[n.args.indexOf('--operation')+1]:role;nativeBreakdown[key]=(nativeBreakdown[key]??0)+1;}
 await persist('report.json',{status:'passed',ownerCount:contexts.length,productionNativeInvocations:contexts.reduce((n,c)=>n+c.nativeSpawns.length,0),nativeBreakdown,directProcesses,builds,checkpoints,boundaryResults,events,pcmEqualities,exports:exportsEvidence,recordedIndependentRouteIntentions:true,allOwnersAndNativeClosedAndAbsent:true,independentPcmOracleRun:false,originalRecipeAnd16SourcesUnchanged:true,registeredEditableTreesUnchanged:true,oldZipUnchangedAndImported:true,limitations:['No browser, device or V3 Live qualification','Failure injection qualification is separate','Complete prior pending plan is operation evidence only, not archived old draft']});console.log(JSON.stringify({status:'passed',builds:builds.length,checkpoints:checkpoints.length,independentOraclePending:true}));
}catch(error){await persist('failure.json',{error:String(error),stack:error.stack,builds,checkpoints,events});throw error;}finally{const cleanup=[];for(const c of contexts){try{await c.stop();cleanup.push({name:c.name,pid:c.pid,status:'stopped',allNativeClosedAndAbsent:true});}catch(error){cleanupFailed=true;cleanup.push({name:c.name,pid:c.pid,status:'unconfirmed',error:String(error),workRoot:c.config.workRoot});}}await persist('cleanup.json',cleanup);if(cleanupFailed)throw Error('Unconfirmed process ownership; preserve all roots.');}
