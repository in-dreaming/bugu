/** Genuine ordinary/Cue current-draft HTTP, native and lifecycle qualification.
 * Usage: node draft-audition-workflow.integration.mjs FRESH_ROOT PINS_JSON V1_RECIPE_JSON
 * Retained original WAVs only. No compilation, fake native tools, source edits,
 * browser or device-audio claim. Current-source oracle witnesses are separate,
 * explicitly test-only native saves outside every production server work root.
 * Follow with draft-audition-workflow.oracles.py for independent PCM proof.
 */
import assert from 'node:assert/strict';
import {fork,spawn} from 'node:child_process';
import {readFile,writeFile,mkdir,cp,readdir} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';

assert.equal(process.argv.length,5,'Usage: draft-audition-workflow.integration.mjs FRESH_ROOT PINS_JSON V1_RECIPE_JSON');
const here=path.dirname(fileURLToPath(import.meta.url));
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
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
async function tree(dir){const files=[];let bytes=0;async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const file=path.join(d,e.name);if(e.isDirectory())await walk(file);else{assert.ok(e.isFile(),'Evidence inputs must not contain symlinks.');const data=await readFile(file);bytes+=data.length;files.push([path.relative(dir,file),hash(data)]);}}}await walk(dir);files.sort((a,b)=>a[0].localeCompare(b[0]));return {sha256:hash(JSON.stringify(files)),bytes,files};}
const original=await tree(recipeRoot),recipeText=await readFile(recipeV1,'utf8'),recipeObject=JSON.parse(recipeText);
assert.equal(recipeObject.schema,'bugu.sme.scene-recipe/v1');assert.equal(recipeObject.scenes.flatMap(s=>s.stems).length,16);
for(const [role,pin] of Object.entries(pins)){const bytes=await readFile(pin.path);assert.equal(hash(bytes),pin.sha256,role);assert.equal(bytes.subarray(0,4).toString('hex'),'7f454c46',`${role} must be pinned ELF`);}
assert.ok(pins.projectV3&&pins.runtimeV3);
const v2Root=path.join(root,'owned-v2-recipe');await cp(recipeRoot,v2Root,{recursive:true,errorOnExist:true});
const recipeV2=path.join(v2Root,path.basename(recipeV1)),v2Text=recipeText.replace('"bugu.sme.scene-recipe/v1"','"bugu.sme.scene-recipe/v2"');
await writeFile(recipeV2,v2Text);assert.deepEqual({...JSON.parse(v2Text),schema:recipeObject.schema},recipeObject);
const v2Before=await tree(v2Root);
assert.deepEqual(v2Before.files.filter(([f])=>f!==path.basename(recipeV2)),original.files.filter(([f])=>f!==path.basename(recipeV1)));
async function backendIdentity(){const backendNames=(await readdir(path.join(here,'..'))).filter(f=>f.endsWith('.ts')).sort();return Object.fromEntries(await Promise.all(backendNames.map(async f=>[f,hash(await readFile(path.join(here,'..',f)))])));}
const backendBefore=await backendIdentity();
const harnessNames=['draft-audition-workflow.integration.mjs','draft-audition-workflow.oracles.py','portable-export-v3.oracles.py'];
const harnessBefore=Object.fromEntries(await Promise.all(harnessNames.map(async n=>[n,hash(await readFile(path.join(here,n)))])));await mkdir(path.join(root,'frozen-harnesses'));for(const n of harnessNames)await writeFile(path.join(root,'frozen-harnesses',n),await readFile(path.join(here,n)));await persist('harness-identities.json',harnessBefore);
await persist('input-identities.json',{recipeV1,original,recipeV2,v2Before,executables:pins,backendBefore});

const contexts=[],events=[],builds=[],rejections=[],checkpoints=[];let cleanupFailed=false;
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
async function launch(name,{recoverFrom,executables=pins,recipe=recipeV1}={}){
 const config={workRoot:path.join(root,name),executables,projects:[],recipes:[{id:'recipe',name:'Retained original recipe',path:recipe}],...(recoverFrom?{recoverFrom}:{})};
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
 const receipt={argv:args,pid:child.pid,timedOut,...outcome,pidAbsent:gone(child.pid),groupAbsent:gone(-child.pid)};await persist(label+'-process.json',receipt);assert.equal(timedOut,false,label+' timed out');assert.equal(outcome.code,0,label+': '+stderr);assert.ok(receipt.pidAbsent&&receipt.groupAbsent);return {stdout,receipt};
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
 const zip=path.join(root,'saved-build.zip');await writeFile(zip,bytes);const input={name:'saved-build',zip,extract:path.join(root,'saved-build-extracted'),sourceProject:(await durable(c,s)).project.path,wav:path.join(b.render,'output.wav'),session:s,export:e,pins,forbidden:[root,recipeRoot,pins.projectV3.path]};const inspection=path.join(root,'saved-build-inspection-input.json');await writeFile(inspection,JSON.stringify(input,null,2)+'\n');await direct(['python3',path.join(here,'portable-export-v3.oracles.py'),'inspect',inspection],'independent-saved-zip-inspection');exportsEvidence.push(input);await persist('exports.json',exportsEvidence);
}
async function restore(c,prior,old){assert.ok(prior.artifact?.draftAudition,'Restart must begin from a current audition artifact');await audioStatus(c,prior.artifact,404);assert.notEqual(c.pid,old.pid);assert.notEqual(c.token,old.token);assert.notEqual(c.instanceId,old.instanceId);assert.equal(c.nativeSpawns.length,0);const view=await api(c,'/api/recovery');assert.equal(view.diskRecovery.status,'available');assert.deepEqual(await readdir(path.join(c.config.workRoot,'operations')),[]);const candidate=view.diskRecovery.candidates.find(x=>x.id===prior.id);assert.ok(candidate);const result=await op(c,'/api/recovery/restore',{requestId:'explicit-restore',candidateId:candidate.id});assert.deepEqual(result.session.draft,prior.draft);assert.equal(result.session.actionCount,prior.actionCount);assert.equal(result.session.artifact,null);assert.equal(result.session.validation.status,'not_run');assert.equal((await durable(c,result.session)).plan.route,undefined);assert.ok(!c.nativeSpawns.some(x=>x.command===pins.runtimeV3.path||x.args.includes('build')));checkpoints.push({label:'explicit-restart-restores-draft-no-audio',nativeFreeDiscovery:true,noBuildOrRuntime:true,actionCount:prior.actionCount});return result.session;}
async function cancelNative(c,s){
 const before=facts(s),priorArtifact=s.artifact,body=buildBody(s,'cancel-real-native',CYCLE);const spawned=new Promise(resolve=>{function listener(m){if(m?.nativeSpawn&&m.nativeSpawn.command===pins.projectV3.path&&m.nativeSpawn.args.includes('build')){c.child.off('message',listener);resolve(m.nativeSpawn);}}c.child.on('message',listener);});const accepted=await api(c,`/api/sessions/${s.id}/draft-audition`,body);const observed=await deadline(spawned,60000,'No genuine native build spawn');await api(c,`/api/operations/${accepted.operationId}/cancel`,{},200);const result=await terminal(c,accepted.operationId,false);assert.equal(result.status,'cancelled');assert.equal(result.artifact,undefined);assert.deepEqual(result.session.artifact,priorArtifact,'Cancelled audition must not install a new artifact');assert.deepEqual(facts(result.session),before);assert.equal(result.session.locked,false);const closed=c.nativeCloses.find(x=>x.pid===observed.pid);assert.ok(closed);if(priorArtifact)await audioStatus(c,priorArtifact,200);checkpoints.push({label:'genuine-native-build-cancellation',observed,closed,noNewArtifact:true,priorArtifactPreserved:priorArtifact?.id});await persist('checkpoints.json',checkpoints);return result.session;
}
async function negatives(c,s){const body=buildBody(s,'guards',BRANCH_A);for(const field of ['expectedRevision','expectedDraftSha256','expectedPlanSha256'])await reject(c,s,'stale-'+field,{...body,requestId:'stale-'+field,[field]:field==='expectedRevision'?s.revision-1:'0'.repeat(64)},409);await reject(c,s,'unknown-request-field',{...body,requestId:'unknown-request-field',source:'untrusted'});await reject(c,s,'missing-plan-hash',Object.fromEntries(Object.entries({...body,requestId:'missing-plan-hash'}).filter(([k])=>k!=='expectedPlanSha256')));await reject(c,s,'unsaved-normal-build',buildBody(s,'unsaved-normal-build',BRANCH_A,true),409,'build');}
try{
 const a=await launch('ordinary-original');assert.equal((await api(a,'/api/bootstrap')).capabilities.draftAuditionV3,true);assert.equal((await api(a,'/api/bootstrap')).capabilities.buildSavedOnly,true);let s=(await create(a,'graph-v3','ordinary-original')).session;await freeze(a,s);
 const clean=await build(a,s,'ordinary-clean-zero',ZERO,{expectedLayers:BASE,expectedCounts:[4,4,4,4]});s=clean.s;await rejectExport(a,s,'clean-draft-audition-export-refused');
 s=await edits(a,s);await audioStatus(a,clean.artifact,409);await negatives(a,s);
 const defaultDraft=await build(a,s,'ordinary-dirty-default',RING,{custom:false});s=defaultDraft.s;
 const branch=await build(a,s,'ordinary-dirty-custom',BRANCH_A,{negativeRoute:BRANCH_B,conflictingRoute:BRANCH_B});s=branch.s;await rejectExport(a,s,'dirty-draft-audition-export-refused');await audioStatus(a,defaultDraft.artifact,409);
 s=await command(a,s,'set-layer-gain',{stateId:'explore',segmentId:'segment-0-explore',layerId:'layer-1-bass',expectedGainDb:-12,gainDb:-6},'adjust-gain');const adjustedHash=s.draft.draft_sha256;await audioStatus(a,branch.artifact,409);
 // Exact retry is resolved before stale current-state checks, but cannot restore audio.
 const staleRetrySpawns=a.nativeSpawns.length,staleRetryDirs=await readdir(path.join(a.config.workRoot,'operations'));assert.equal((await api(a,`/api/sessions/${s.id}/draft-audition`,branch.body)).operationId,branch.evidence.operationId);assert.equal(a.nativeSpawns.length,staleRetrySpawns);assert.deepEqual(await readdir(path.join(a.config.workRoot,'operations')),staleRetryDirs);assert.equal((await api(a,`/api/sessions/${s.id}`)).artifact,null);
 s=await command(a,s,'undo',{},'undo-gain-adjustment');assert.equal(s.draft.draft_sha256,branch.evidence.sourceSha256);s=await command(a,s,'redo',{},'redo-gain-adjustment');assert.equal(s.draft.draft_sha256,adjustedHash);s=await command(a,s,'undo',{},'undo-for-restart');const repeated=await build(a,s,'ordinary-undo-custom',BRANCH_A);s=repeated.s;assert.equal(repeated.evidence.wavSha256,branch.evidence.wavSha256);const prior=s;assert.ok(prior.artifact?.draftAudition);await a.stop();
 const b=await launch('ordinary-restored',{recoverFrom:a.config.workRoot});s=await restore(b,prior,a);s=await save(b,s,'Explicit saved branch');await freeze(b,s);assert.equal(s.actionCount,0);
 s=await command(b,s,'set-node-position',{stateId:'explore',x:123,y:456},'move-history-only');s=await command(b,s,'undo',{},'undo-history-only');assert.equal(s.draft.source_dirty,false);assert.equal(s.draft.history_dirty,true);assert.equal(s.draft.can_redo,true);
 s=(await build(b,s,'ordinary-history-only-zero',ZERO)).s;await rejectExport(b,s,'history-only-audition-export-refused');s=await save(b,s,'Explicit saved history branch');await freeze(b,s);const normal=await build(b,s,'ordinary-saved-build',BRANCH_A,{saved:true});s=normal.s;await savedExport(b,s,normal.evidence);await b.stop();
 const c=await launch('cue-original',{recipe:recipeV2});s=(await create(c,'graph-cue-v3','cue-original')).session;await freeze(c,s);s=await edits(c,s,true);const cue=await build(c,s,'cue-dirty-custom-75025',BRANCH_A,{expectedTicks:TICK_VALUES,negativeRoute:BRANCH_B});s=cue.s;
 const q=s.draft.cue_timing.states.find(x=>x.state==='explore');s=await command(c,s,'set-exit-cue',{stateId:'explore',segmentId:q.segment,cueId:q.cue,expectedTick:3001,tick:3200},'adjust-cue');await audioStatus(c,cue.artifact,409);s=await command(c,s,'undo',{},'undo-cue');assert.equal(s.draft.draft_sha256,cue.evidence.sourceSha256);
 s=(await build(c,s,'cue-undo-default-75025',RING,{custom:false,expectedTicks:TICK_VALUES})).s;s=(await build(c,s,'cue-repeated-route-75025',CYCLE,{expectedTicks:TICK_VALUES})).s;s=await cancelNative(c,s);await c.stop();
 for(const f of frozenSources)assert.deepEqual(await tree(f.path),f.tree,'Registered editable tree changed');assert.deepEqual(await tree(recipeRoot),original);assert.deepEqual(await tree(v2Root),v2Before);assert.deepEqual(await backendIdentity(),backendBefore,'Backend changed during qualification; rerun fresh');
 for(const [n,h] of Object.entries(harnessBefore))assert.equal(hash(await readFile(path.join(here,n))),h,'Harness changed during qualification');for(const [role,pin] of Object.entries(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256,'Changed native pin '+role);
 const nativeBreakdown={};for(const c of contexts)for(const n of c.nativeSpawns){const role=Object.entries(pins).find(([,p])=>p.path===n.command)?.[0]??n.command;const key=role==='projectV3'?role+':'+n.args[n.args.indexOf('--operation')+1]:role;nativeBreakdown[key]=(nativeBreakdown[key]??0)+1;}
 const report={status:'passed',nativeBreakdown,recordedIndependentRouteIntentions:true,intentions,witnesses,exports:exportsEvidence,builds,rejections,checkpoints,events,actualRuntimeBuilds:builds.length,productionNativeInvocations:contexts.reduce((n,c)=>n+c.nativeSpawns.length,0),testOnlyNativeWitnessInvocations:witnesses.length,independentPcmOracleRun:false,originalRecipeAnd16SourcesUnchanged:true,registeredEditableTreesUnchanged:true,noHiddenProductionSave:true,allOwnersAndNativeClosedAndAbsent:true,browserExecuted:false,deviceAudioOrListeningClaimed:false};await persist('report.json',report);console.log(JSON.stringify({status:'passed',builds:builds.length,native:report.productionNativeInvocations,witnesses:witnesses.length,independentOraclePending:true}));
}catch(error){await persist('failure.json',{error:String(error),stack:error.stack,builds,rejections,checkpoints,events});throw error;}finally{const cleanup=[];for(const c of contexts){try{await c.stop();cleanup.push({name:c.name,pid:c.pid,status:'stopped',allNativeClosedAndAbsent:true});}catch(error){cleanupFailed=true;cleanup.push({name:c.name,pid:c.pid,status:'unconfirmed',error:String(error),workRoot:c.config.workRoot});}}await persist('cleanup.json',cleanup);if(cleanupFailed)throw Error('Unconfirmed process ownership; preserve all roots.');}
