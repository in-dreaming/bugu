/** Real HTTP and pinned native offline route audition qualification.
 * Usage: node route-audition-v3.integration.mjs FRESH_ROOT PINS_JSON V1_RECIPE_JSON
 * No native compilation, fake executables, source mutation, or device audio.
 * Route intentions are constants recorded BEFORE invocation, never copied from
 * bundle/runtime output. Run oracles.py separately to qualify decoded PCM.
 */
import assert from 'node:assert/strict';
import {fork} from 'node:child_process';
import {readFile,writeFile,mkdir,cp,readdir} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';

assert.equal(process.argv.length,5,'Usage: route-audition-v3.integration.mjs FRESH_ROOT PINS_JSON V1_RECIPE_JSON');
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
const PREFIX=['explore','tension'];
const ZERO=['explore'];
const CYCLE=['explore','combat','dialogue','explore','tension','dialogue','explore','combat','dialogue'];
const TICKS={explore:3001,tension:3607,combat:4093,dialogue:3840};
// FNV-1a is independently used ONLY to compare author identities to receipts.
function stable(id){let n=14695981039346656037n;for(const b of Buffer.from(id))n=BigInt.asUintN(64,(n^BigInt(b))*1099511628211n);return n.toString(16).padStart(16,'0');}
assert.ok(stable('audition-explore-combat')>stable('edge-0-explore'));
assert.ok(stable('audition-tension-dialogue')>stable('edge-1-tension'));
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
const backendNames=(await readdir(path.join(here,'..'))).filter(f=>f.endsWith('.ts')).sort();
async function backendIdentity(){return Object.fromEntries(await Promise.all(backendNames.map(async f=>[f,hash(await readFile(path.join(here,'..',f)))])));}
const backendBefore=await backendIdentity();
await persist('input-identities.json',{recipeV1,original,recipeV2,v2Before,executables:pins,backendBefore});
await persist('test-intentions.json',{statesInBankOrder:STATES,ringDefault:RING,branchA:BRANCH_A,branchB:BRANCH_B,zero:ZERO,prefix:PREFIX,maxCycle:CYCLE,cueTicksByState:TICKS,finalStateCueExcludedFromStop:true});
const contexts=[],events=[],builds=[],rejections=[],checkpoints=[];let cleanupFailed=false;
// Observe genuine native spawn/close events in the test owner. This changes no
// native argv, executable, output, timing or production code. Polling /proc is
// unreliable when the execution service presents separate PID namespaces.
const childEntry=path.join(root,'observed-native-owner.mjs');
await writeFile(childEntry,`import cp from 'node:child_process';
import {syncBuiltinESMExports} from 'node:module';
import {readFile} from 'node:fs/promises';
const original=cp.spawn;
cp.spawn=function(command,args,options){const child=original.call(this,command,args,options);child.once('spawn',()=>process.send({nativeSpawn:{pid:child.pid,command,args}}));child.once('close',(code,signal)=>process.send({nativeClose:{pid:child.pid,code,signal}}));return child;};
syncBuiltinESMExports();
const {startServer}=await import(${JSON.stringify(new URL('../server.ts',import.meta.url).href)});
const server=await startServer(JSON.parse(await readFile(process.argv[2],'utf8')));
process.send({origin:server.origin,token:server.token,pid:process.pid});
process.on('message',async msg=>{if(msg==='stop'){await server.close();process.send({stopped:true});process.disconnect();}});
`);

function deadline(promise,ms,label){let timer;return Promise.race([promise,new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error(label)),ms);})]).finally(()=>clearTimeout(timer));}
async function api(c,url,body,status=body===undefined?200:202){const response=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':c.token,...(body===undefined?{}:{Origin:c.origin,'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(15000)});const value=await response.json();assert.equal(response.status,status,`${c.name} ${url}: ${JSON.stringify(value)}`);return value;}
async function launch(name,{recoverFrom,executables=pins,recipe=recipeV1}={}){
 const config={workRoot:path.join(root,name),executables,projects:[],recipes:[{id:'recipe',name:'Pinned route recipe',path:recipe}],...(recoverFrom?{recoverFrom}:{})};
 const configPath=path.join(root,`${name}-config.json`);await writeFile(configPath,JSON.stringify(config)+'\n');
 const child=fork(childEntry,[configPath],{stdio:['ignore','pipe','pipe','ipc']});let stdout='',stderr='',stopPromise;
 child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);
 const exited=new Promise(resolve=>child.once('exit',(code,signal)=>resolve({code,signal})));
 const c={name,config,child,pid:child.pid,nativeSpawns:[],nativeCloses:[],async stop(){if(stopPromise)return stopPromise;stopPromise=(async()=>{
  if(child.exitCode===null&&child.signalCode===null){assert.ok(child.connected,`Lost IPC owner ${child.pid}; preserve root.`);child.send('stop');const result=await deadline(exited,960000,`Owner ${child.pid} graceful cleanup timed out.`);assert.equal(result.code,0,`${name}: ${JSON.stringify(result)} ${stderr}`);}
  await writeFile(path.join(root,`${name}-stdout.log`),stdout);await writeFile(path.join(root,`${name}-stderr.log`),stderr);
  assert.deepEqual(c.nativeSpawns.map(v=>v.pid).sort((a,b)=>a-b),c.nativeCloses.map(v=>v.pid).sort((a,b)=>a-b),'Every real native process must close before its owner stops');await persist(`${name}-native-processes.json`,{spawned:c.nativeSpawns,closed:c.nativeCloses});
  const inventory=await tree(config.workRoot);assert.ok(inventory.bytes<256*1024*1024,`${name} exceeded bounded root`);
  events.push({event:'stopped',name,pid:child.pid,workBytes:inventory.bytes});await persist('events.json',events);
 })();return stopPromise;}};
 child.on('message',m=>{if(m?.nativeSpawn)c.nativeSpawns.push(m.nativeSpawn);if(m?.nativeClose)c.nativeCloses.push(m.nativeClose);});
 contexts.push(c);await persist('owners.json',contexts.map(c=>({name:c.name,pid:c.pid,workRoot:c.config.workRoot})));
 const ready=new Promise((resolve,reject)=>{child.on('message',m=>{if(m?.origin&&m?.token)resolve(m);});child.once('error',reject);});
 Object.assign(c,await deadline(Promise.race([ready,exited.then(r=>{throw Error(`Startup ${name}: ${JSON.stringify(r)} ${stderr}`);})]),30000,`Startup ${name} timed out`));
 c.instanceId=(await api(c,'/api/recovery')).instanceId;events.push({event:'launch',name,pid:c.pid,instanceId:c.instanceId,tokenSha256:hash(c.token)});await persist('events.json',events);return c;
}
async function terminal(c,id,succeeds=true){const until=Date.now()+960000;while(Date.now()<until){const result=await api(c,`/api/operations/${id}`);if(result.status!=='running'){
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
async function save(c,s,name){const result=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:`save-${name}`,expectedRevision:s.revision,name});assert.equal(result.publication.status,'observed');assert.equal(result.publication.registered,true);assert.equal(result.session.draft.dirty,false);return result.session;}
async function create(c,profile,name){const result=await op(c,'/api/projects/create',{recipeId:'recipe',requestId:`create-${name}`,name,profile});assert.equal(result.publication.registered,true);return result;}
async function fixture(c,cue=false,sink=false){
 const created=await create(c,cue?'graph-cue-v3':'graph-v3',c.name),createdProject=path.join(c.config.workRoot,created.project.location),createdTree=await tree(createdProject);let s=created.session;
 assert.deepEqual(s.draft.states.map(s=>s.id),STATES);assert.deepEqual(s.draft.route.state_ids,RING);
 for(const [edgeId,fromId,toId] of [['audition-explore-combat','explore','combat'],['audition-tension-dialogue','tension','dialogue']])s=await command(c,s,'add-edge',{edgeId,fromId,toId},`add-${edgeId}`);
 if(cue)for(const stateId of STATES){const cue=s.draft.cue_timing.states.find(c=>c.state===stateId),tick=TICKS[stateId];if(cue.tick!==tick)s=await command(c,s,'set-exit-cue',{stateId,segmentId:cue.segment,cueId:cue.cue,expectedTick:cue.tick,tick},`cue-${stateId}-${tick}`);}
 if(sink){const edge=s.draft.edges.find(e=>e.from==='dialogue'&&e.to==='explore');assert.ok(edge);s=await command(c,s,'remove-edge',{edgeId:edge.id,expectedFrom:edge.from,expectedTo:edge.to},'open-sink');}
 await reject(c,s,`${c.name}-unsaved-source`,buildBody(s,`${c.name}-unsaved-source`,BRANCH_A),409);
 s=await save(c,s,`${c.name}-branched`);assert.deepEqual(s.draft.route.state_ids,sink?STATES:RING);
 const current=(await durable(c,s)).project.path;return {s,createdProject,createdTree,current,currentTree:await tree(current)};
}
async function assertFixture(f){assert.deepEqual(await tree(f.createdProject),f.createdTree,'Original created tree changed');assert.deepEqual(await tree(f.current),f.currentTree,'Saved current source/history tree changed');}
async function negatives(c,s){const base=buildBody(s,'invalid',BRANCH_A),r=base.route;
 const cases=[['empty',{...r,stateIds:[]}],['null-route',null],['array-route',[]],['nonarray-states',{...r,stateIds:'explore'}],['null-state',{...r,stateIds:['explore',null]}],['unknown',{...r,stateIds:['explore','missing']}],['wrong-initial',{...r,stateIds:['tension','dialogue']}],['missing-hop',{...r,stateIds:['explore','dialogue']}],['reversed-hop',{...r,stateIds:['explore','tension','explore']}],['ten-states',{...r,stateIds:[...RING,'tension']}],['route-extra',{...r,edgeIds:[]}],['route-missing-source',{stateIds:BRANCH_A,expectedPolicySha256:r.expectedPolicySha256}],['route-missing-policy',{stateIds:BRANCH_A,expectedSourceSha256:r.expectedSourceSha256}],['route-missing-states',{expectedSourceSha256:r.expectedSourceSha256,expectedPolicySha256:r.expectedPolicySha256}],['bad-hash',{...r,expectedSourceSha256:'bad'}]];
 for(const [label,route] of cases)await reject(c,s,label,{...base,requestId:`invalid-${label}`,route});
 for(const field of ['expectedSourceSha256','expectedPolicySha256'])await reject(c,s,`stale-${field}`,{...base,requestId:`stale-${field}`,route:{...r,[field]:'0'.repeat(64)}},409);
 await reject(c,s,'stale-revision',{...base,requestId:'stale-revision',expectedRevision:s.revision-1},409);
 await reject(c,s,'top-level-extra',{...base,requestId:'top-level-extra',stateIds:BRANCH_A});
 await reject(c,s,'trigger-extra',{...base,requestId:'trigger-extra',triggerAtFrame:51200},409);
}
async function build(c,s,name,intended,{custom=true,conflictingRoute,negativeRoute}={}){
 assert.ok(intended.length>=1&&intended.length<=9);const expectedRoute=path.join(root,`${name}-expected-route.json`);await writeFile(expectedRoute,JSON.stringify(intended)+'\n');
 let negativeExpectedRoute;if(negativeRoute){assert.equal(negativeRoute.length,intended.length);negativeExpectedRoute=path.join(root,`${name}-wrong-valid-route.json`);await writeFile(negativeExpectedRoute,JSON.stringify(negativeRoute)+'\n');}
 const baseline=facts(s),priorDurable=durableFacts(await durable(c,s)),body=buildBody(s,name,custom?intended:undefined);
 const accepted=await api(c,`/api/sessions/${s.id}/build`,body);assert.equal((await api(c,`/api/sessions/${s.id}/build`,body)).operationId,accepted.operationId);
 if(conflictingRoute)await reject(c,s,`${name}-inflight-changed-route`,{...body,route:routeRequest(s,conflictingRoute)},409);
 const result=await terminal(c,accepted.operationId,false),dir=path.join(c.config.workRoot,'operations',result.id);
 const expectedEdges=intended.slice(1).map((to,i)=>{const edge=s.draft.edges.find(e=>e.from===intended[i]&&e.to===to);assert.ok(edge);return edge.id;});
 const expectedExitTicks=s.draft.cue_timing?STATES.map(id=>TICKS[id]):undefined;
 const expectedStop=Math.floor(intended.slice(0,-1).reduce((sum,id)=>sum+(expectedExitTicks?TICKS[id]*25:96000),0)/256)*256+51200;
 const selected=s.draft.states.filter(st=>intended.includes(st.id)).slice(0,2).map(st=>({id:st.layers[0].id,sound:st.layers[0].sound_id,gainDb:st.layers[0].gain_db,segment:st.segment_id}));
 const evidence={name,status:result.status,operationId:result.id,revision:s.revision,mode:custom?'custom':'default',project:path.join(dir,'input-project'),bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,intendedStateIds:intended,intendedEdgeIds:expectedEdges,negativeExpectedRoute,expectedExitTicks,expectedStateTrackCounts:[4,4,4,4],expectedLayers:selected,expectedStopAtFrame:expectedStop,sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,wavSha256:null,independentPcmOracleRun:false};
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
 assert.equal(runtime.provider_opened,16);assert.equal(runtime.provider_closed,16);assert.equal(runtime.host_completion_count,intended.length*4);
 const response=await fetch(c.origin+artifact.url,{headers:{'X-Bugu-Token':c.token},signal:AbortSignal.timeout(15000)});assert.equal(response.status,200);const wav=Buffer.from(await response.arrayBuffer());assert.equal(hash(wav),artifact.sha256);assert.equal(hash(wav),runtime.output_sha256);assert.equal(wav.subarray(8,12).toString(),'WAVE');
 Object.assign(evidence,{wavSha256:hash(wav),routeAudition:a,stopReceipt:stop,renderedFrames:runtime.rendered_frames,allSixteenSourcesResolved:runtime.resolved_sources.length===16,stopAndDrainageVerified:true});await persist('builds-progress.json',builds);return {s:result.session,evidence,artifact};
}
async function restore(c,prior,old,label){assert.notEqual(c.pid,old.pid);assert.notEqual(c.token,old.token);assert.notEqual(c.instanceId,old.instanceId);const view=await api(c,'/api/recovery');assert.equal(view.diskRecovery.status,'available');assert.deepEqual(view.diskRecovery.issues,[]);assert.deepEqual(await readdir(path.join(c.config.workRoot,'operations')),[]);const candidate=view.diskRecovery.candidates.find(x=>x.id===prior.id);assert.ok(candidate);const result=await op(c,'/api/recovery/restore',{requestId:`restore-${label}`,candidateId:candidate.id});assert.deepEqual(result.session.draft,prior.draft);assert.equal(result.session.actionCount,prior.actionCount);assert.equal(result.session.artifact,null);assert.ok(prior.artifact?.routeAudition?.mode==='custom','Recovery must start from an actual current custom artifact');assert.equal(result.session.validation.status,'not_run');assert.equal((await durable(c,result.session)).plan.route,undefined);assert.ok(!(await readdir(path.join(c.config.workRoot,'operations',result.id))).some(n=>['bundle','render'].includes(n)));checkpoints.push({label,owner:c.name,priorOwner:old.name,defaultDraftPreserved:true,artifactReset:true,automaticJobs:0});await persist('checkpoints.json',checkpoints);return result.session;}
async function cancelNative(c,s){
 const body=buildBody(s,'cancel-real-native',CYCLE),before=facts(s);
 const spawned=new Promise(resolve=>{function onMessage(m){if(m?.nativeSpawn&&m.nativeSpawn.command===pins.projectV3.path&&m.nativeSpawn.args.includes('build')){c.child.off('message',onMessage);resolve(m.nativeSpawn);}}c.child.on('message',onMessage);});
 const accepted=await api(c,`/api/sessions/${s.id}/build`,body);
 const observed=await deadline(spawned,60000,'No genuine native build spawn observed');
 await persist('cancel-native-child.json',{...observed,operationId:accepted.operationId});await api(c,`/api/operations/${accepted.operationId}/cancel`,{},200);
 const result=await terminal(c,accepted.operationId,false);assert.equal(result.status,'cancelled');assert.equal(result.artifact,undefined);assert.deepEqual(facts(result.session),before);assert.equal(result.session.artifact,null);assert.equal(result.session.locked,false);
 const closed=c.nativeCloses.find(x=>x.pid===observed.pid);assert.ok(closed,'Native child close must precede terminal cancellation');assert.ok(closed.signal==='SIGTERM'||closed.signal==='SIGKILL'||closed.code!==0);
 checkpoints.push({label:'real-native-cancellation',observedNativePid:observed.pid,reaped:true,close:closed,artifactPublished:false,sourceAndHistoryUnchanged:true});await persist('checkpoints.json',checkpoints);return result.session;
}

try{
 const a=await launch('ordinary-branches');assert.equal((await api(a,'/api/bootstrap')).capabilities.graphRouteBuildV3,true);const f=await fixture(a);let s=f.s;await negatives(a,s);
 const defaultBefore=await build(a,s,'ordinary-default-before',RING,{custom:false});s=defaultBefore.s;
 const first=await build(a,s,'ordinary-branch-a',BRANCH_A,{conflictingRoute:BRANCH_B,negativeRoute:BRANCH_B});s=first.s;
 const second=await build(a,s,'ordinary-branch-b',BRANCH_B);s=second.s;
 assert.equal(first.evidence.revision,second.evidence.revision);assert.equal(first.evidence.sourceSha256,second.evidence.sourceSha256);assert.notEqual(first.evidence.wavSha256,second.evidence.wavSha256);assert.notEqual(first.evidence.routeAudition.routeBindingSha256,second.evidence.routeAudition.routeBindingSha256);
 assert.equal((await fetch(a.origin+first.artifact.url,{headers:{'X-Bugu-Token':a.token}})).status,409);await assertFixture(f);
 s=await command(a,s,'set-node-position',{stateId:'explore',x:123,y:456},'move-for-history-only');s=await command(a,s,'undo',{},'undo-for-history-only');assert.equal(s.draft.source_dirty,false);assert.equal(s.draft.history_dirty,true);await reject(a,s,'unsaved-history-only',buildBody(s,'unsaved-history-only',BRANCH_A),409);
 s=await save(a,s,'ordinary-after-custom');assert.deepEqual(s.draft.route.state_ids,RING);assert.equal(s.artifact,null);const saved=(await durable(a,s)).project.path,savedTree=await tree(saved);s=(await build(a,s,'ordinary-zero-hop',ZERO)).s;const prior=s;await a.stop();
 const b=await launch('ordinary-recovery',{recoverFrom:a.config.workRoot});s=await restore(b,prior,a,'custom-save-restart');s=await cancelNative(b,s);
 const repeated=await build(b,s,'ordinary-default-after',RING,{custom:false});s=repeated.s;assert.equal(repeated.evidence.wavSha256,defaultBefore.evidence.wavSha256);assert.equal(repeated.evidence.routeAudition.routeBindingSha256,defaultBefore.evidence.routeAudition.routeBindingSha256);
 s=(await build(b,s,'ordinary-prefix',PREFIX)).s;s=(await build(b,s,'ordinary-max-cycle',CYCLE)).s;assert.deepEqual(await tree(saved),savedTree);await assertFixture(f);await b.stop();
 const c=await launch('cue-sink',{recipe:recipeV2});const cue=await fixture(c,true,true);s=cue.s;assert.deepEqual(s.draft.cue_timing.states.map(v=>[v.state,v.tick]),STATES.map(id=>[id,TICKS[id]]));s=(await build(c,s,'cue-nondefault-sink',BRANCH_B,{negativeRoute:BRANCH_A})).s;await assertFixture(cue);await c.stop();
 for(const [label,recipe] of [['v1',recipeV1],['v2',recipeV2]]){const legacy=await launch(`legacy-${label}`,{recipe});const created=await create(legacy,'recipe',`legacy-${label}`);await reject(legacy,created.session,`legacy-${label}-unsupported`,buildBody(created.session,`legacy-${label}`,BRANCH_A),409);await legacy.stop();}
 const noRuntime={...pins};delete noRuntime.runtimeV3;const missing=await launch('missing-runtime',{executables:noRuntime});assert.equal((await api(missing,'/api/bootstrap')).capabilities.graphRouteBuildV3,false);const created=await create(missing,'graph-v3','missing-runtime');await reject(missing,created.session,'missing-runtime-before-operation',buildBody(created.session,'missing-runtime',ZERO),409);await missing.stop();
 assert.deepEqual(await tree(recipeRoot),original);assert.deepEqual(await tree(v2Root),v2Before);assert.deepEqual(await backendIdentity(),backendBefore,'Production backend changed during qualification; retain this evidence and rerun in fresh root.');
 const report={status:'passed',backendBefore,nativeExecutablesVerified:true,originalRecipeAnd16SourcesUnchanged:true,ownedV2SchemaOnlyCopyUnchanged:true,recordedIndependentRouteIntentions:true,branchesSameRevisionDifferentWavAndRouteBinding:true,customRouteNeverPersisted:true,oldArtifactRejectedAfterNewBuild:true,saveAndExplicitRecoveryDefaultPreserved:true,defaultRebuildWavIdentical:true,finalStateCueExcludedFromStop:true,actualRuntimeBuilds:builds.length,independentPcmOracleRun:false,builds,rejections,checkpoints,events};await persist('report.json',report);console.log('PASS: real HTTP/native route branches, Cue sink, zero/prefix/max cycle, cancellation, restart/default identity; independent PCM qualification still required.');
}catch(error){await persist('failure.json',{error:String(error),stack:error.stack,builds,rejections,checkpoints,events});throw error;}finally{const cleanup=[];for(const c of contexts){try{await c.stop();cleanup.push({name:c.name,pid:c.pid,status:'stopped'});}catch(error){cleanupFailed=true;cleanup.push({name:c.name,pid:c.pid,status:'unconfirmed',error:String(error),workRoot:c.config.workRoot});}}await persist('cleanup.json',cleanup);if(cleanupFailed)throw Error('Unconfirmed ownership cleanup; preserve roots and inspect cleanup.json.');}
