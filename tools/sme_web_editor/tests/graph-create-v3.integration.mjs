/** Real HTTP, pinned native V3 creation, history/restart, and offline PCM inputs.
 * No mock executables. Run only after the production bridge is frozen.
 * Usage: node graph-create-v3.integration.mjs FRESH_ROOT PINS_JSON V1_RECIPE_JSON
 * Final build paths are exported for independent native PCM oracle checks.
 */
import assert from 'node:assert/strict';
import {fork} from 'node:child_process';
import {readFile,writeFile,mkdir,cp,readdir,stat} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';

assert.equal(process.argv.length,5,'Usage: node graph-create-v3.integration.mjs FRESH_ROOT PINS_JSON V1_RECIPE_JSON');
const here=path.dirname(fileURLToPath(import.meta.url));
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
const recipeV1=path.resolve(process.argv[4]),recipeV1Root=path.dirname(recipeV1);
const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
const delay=ms=>new Promise(resolve=>setTimeout(resolve,ms));
async function persist(name,value){await writeFile(path.join(root,name),JSON.stringify(value,null,2)+'\n');}
async function tree(dir){const rows=[];let bytes=0;async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const file=path.join(d,e.name);if(e.isDirectory())await walk(file);else{assert.ok(e.isFile(),'No symlinks or special files in evidence inputs.');const data=await readFile(file);bytes+=data.length;rows.push([path.relative(dir,file),hash(data)]);}}}await walk(dir);return {sha256:hash(JSON.stringify(rows.sort((a,b)=>a[0].localeCompare(b[0])))),bytes,files:rows};}
const original=await tree(recipeV1Root);
const originalRecipe=await readFile(recipeV1,'utf8'),parsedRecipe=JSON.parse(originalRecipe);
assert.equal(parsedRecipe.schema,'bugu.sme.scene-recipe/v1');
assert.equal(parsedRecipe.scenes.flatMap(s=>s.stems).length,16);
for(const [role,pin] of Object.entries(pins)){const bytes=await readFile(pin.path);assert.equal(hash(bytes),pin.sha256,role);assert.equal(bytes.subarray(0,4).toString('hex'),'7f454c46',`${role} must be a real pinned ELF`);}
assert.ok(pins.projectV3&&pins.runtimeV3);
const recipeV2Root=path.join(root,'owned-v2-recipe');await cp(recipeV1Root,recipeV2Root,{recursive:true,errorOnExist:true});
const recipeV2=path.join(recipeV2Root,path.basename(recipeV1));
const v2Text=originalRecipe.replace('"bugu.sme.scene-recipe/v1"','"bugu.sme.scene-recipe/v2"');
assert.notEqual(v2Text,originalRecipe);await writeFile(recipeV2,v2Text);
assert.deepEqual({...JSON.parse(v2Text),schema:parsedRecipe.schema},parsedRecipe);
const v2Before=await tree(recipeV2Root);
assert.deepEqual(v2Before.files.filter(([f])=>f!==path.basename(recipeV2)),original.files.filter(([f])=>f!==path.basename(recipeV1)));
await persist('input-identities.json',{recipeV1,recipeV1Tree:original,recipeV2,recipeV2Tree:v2Before,v2Change:'schema string only',executables:pins});
const contexts=[],events=[],builds=[],checkpoints=[],profiles=[],legacy=[];
let cleanupFailed=false;
const backendFiles=['server.ts','contracts.ts','graph_creation.ts','restart.ts','recovery.ts','graph_v3.ts'];
async function backendIdentity(){return Object.fromEntries(await Promise.all(backendFiles.map(async f=>[f,hash(await readFile(path.join(here,'..',f)))])));}
const backendBefore=await backendIdentity();await persist('backend-source-identities.json',backendBefore);

function deadline(promise,ms,label){let timer;return Promise.race([promise,new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error(label)),ms);})]).finally(()=>clearTimeout(timer));}
async function launch(name,{recoverFrom,executables=pins,recipe=recipeV1}={}){
 const config={workRoot:path.join(root,name),executables,projects:[],recipes:[{id:'recipe',name:'Restored native recipe',path:recipe}],...(recoverFrom?{recoverFrom}:{})};
 const filename=path.join(root,`${name}-config.json`);await writeFile(filename,JSON.stringify(config)+'\n');
 const child=fork(path.join(here,'restart-child.mjs'),[filename],{stdio:['ignore','pipe','pipe','ipc']});
 let stdout='',stderr='';child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);
 let stopped=false,stopPromise;
 const exited=new Promise(resolve=>child.once('exit',(code,signal)=>resolve({code,signal})));
 const context={child,config,name,pid:child.pid,async stop(){
  if(stopPromise)return stopPromise;
  stopPromise=(async()=>{
   if(!stopped&&child.exitCode===null&&child.signalCode===null){
    assert.ok(child.connected,`Lost IPC ownership of ${name}; preserve PID ${child.pid}.`);
    child.send('stop');
    // Keep the owner alive while native publication/cleanup is pending. Do not
    // SIGKILL an owner which may still own a detached native process group.
    const result=await deadline(exited,960000,`Graceful stop of ${name} timed out; preserve PID ${child.pid} and work root.`);
    assert.equal(result.code,0,`${name} exited ${JSON.stringify(result)}: ${stderr}`);
   }
   stopped=true;await writeFile(path.join(root,`${name}-stdout.log`),stdout);await writeFile(path.join(root,`${name}-stderr.log`),stderr);
   const inventory=await tree(config.workRoot);assert.ok(inventory.bytes<256*1024*1024,`${name} exceeds work root budget.`);
   events.push({event:'stopped',name,pid:child.pid,workBytes:inventory.bytes});await persist('events.json',events);
  })();return stopPromise;
 }};
 contexts.push(context);await persist('owners.json',contexts.map(c=>({name:c.name,pid:c.pid,workRoot:c.config.workRoot})));
 try{
  const ready=new Promise((resolve,reject)=>{const onMessage=m=>{if(m&&typeof m.origin==='string'&&typeof m.token==='string'){child.off('message',onMessage);resolve(m);}};child.on('message',onMessage);child.once('error',reject);});
  const msg=await deadline(Promise.race([ready,exited.then(r=>{throw Error(`Server ${name} exited before startup: ${JSON.stringify(r)} ${stderr}`);})]),30000,`Server ${name} startup timed out; owner ${child.pid} retained for graceful cleanup.`);
  Object.assign(context,msg);context.instanceId=(await api(context,'/api/recovery')).instanceId;
  events.push({event:'launch',name,pid:msg.pid,instanceId:context.instanceId,tokenSha256:hash(msg.token)});await persist('events.json',events);return context;
 }catch(error){await writeFile(path.join(root,`${name}-stderr.log`),stderr);throw error;}
}
async function api(c,url,body,status=body===undefined?200:202){
 const response=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':c.token,...(body===undefined?{}:{Origin:c.origin,'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(15000)});
 const value=await response.json();assert.equal(response.status,status,`${c.name} ${url}: ${JSON.stringify(value)}`);return value;
}
async function awaitOperation(c,id,succeeds=true){
 const end=Date.now()+960000;let last;
 while(Date.now()<end){last=await api(c,`/api/operations/${id}`);if(last.status!=='running'){
  events.push({event:'operation',process:c.name,id,kind:last.kind,status:last.status,phase:last.phase,diagnostics:last.diagnostics});await persist('events.json',events);
  await persist(`${c.name}-${id}.json`,last);if(succeeds)assert.equal(last.status,'succeeded',JSON.stringify(last));return last;
 }await delay(150);}
 throw Error(`Native operation ${id} exceeded deadline: ${JSON.stringify(last)}`);
}
async function op(c,url,body,succeeds=true){return awaitOperation(c,(await api(c,url,body)).operationId,succeeds);}
async function create(c,profile,label){
 const body={recipeId:'recipe',requestId:`create-${label}`,name:label,...(profile===undefined?{}:{profile})};
 const accepted=await api(c,'/api/projects/create',body);
 assert.equal((await api(c,'/api/projects/create',body)).operationId,accepted.operationId,'An in-flight exact retry must deduplicate.');
 const result=await awaitOperation(c,accepted.operationId);
 assert.equal((await api(c,'/api/projects/create',body)).operationId,accepted.operationId,'A completed exact retry must deduplicate.');
 assert.equal(result.publication.status,'observed');assert.equal(result.publication.registered,true);
 assert.equal(result.project.location,`operations/${result.id}/created-project`);
 assert.equal(result.session.projectId,result.project.id);
 assert.equal((await api(c,'/api/bootstrap')).projects.length,1);
 return result;
}
function facts(s){const d=s.draft;return {schema:d.schema,source:d.draft_sha256,policy:d.policy_sha256,authority:d.authority_sha256,saved_revision:d.saved_revision,revision:d.document_revision,generation:d.generation,dirty:d.dirty,source_dirty:d.source_dirty,history_dirty:d.history_dirty,can_undo:d.can_undo,can_redo:d.can_redo,states:d.states,edges:d.edges,initial:d.initial_state,route:d.route,script:d.script_sha256,provenance:d.provenance_sha256,route_binding:d.route_binding_sha256,author_layout:d.author_layout,cue_timing:d.cue_timing};}
async function command(c,s,action,label){return (await op(c,`/api/sessions/${s.id}/commands`,{requestId:label,expectedRevision:s.revision,action})).session;}
function structural(s,type,fields){return {type,...fields,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};}
function layer(s,id){const state=s.draft.states.find(x=>x.layers.some(l=>l.id===id));assert.ok(state);const value=state.layers.find(l=>l.id===id);return {state:state.id,segment:state.segment_id,layer:value};}
function gain(s,id,db){const x=layer(s,id);return structural(s,'set-layer-gain',{stateId:x.state,segmentId:x.segment,layerId:id,expectedGainDb:x.layer.gain_db,gainDb:db});}
function swap(s,ids){const [a,b]=ids.map(id=>layer(s,id));return structural(s,'swap-layer-sounds',{stateAId:a.state,segmentAId:a.segment,layerAId:ids[0],expectedSoundAId:a.layer.sound_id,stateBId:b.state,segmentBId:b.segment,layerBId:ids[1],expectedSoundBId:b.layer.sound_id});}
function swapped(s,ids,sounds){assert.deepEqual(ids.map(id=>layer(s,id).layer.sound_id),[sounds[1],sounds[0]]);assert.deepEqual(ids.map(id=>layer(s,id).layer.gain_db),[-12,0]);}
async function save(c,s,name){const result=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:`save-${name}`,expectedRevision:s.revision,name});assert.equal(result.publication.status,'observed');assert.equal(result.publication.registered,true);assert.equal(result.session.draft.dirty,false);assert.equal(result.session.draft.saved_revision,s.draft.document_revision);return result.session;}
async function build(c,s,name,expectedLayers,expectedTicks){
 const expectedRoute=path.join(root,`${name}-expected-route.json`);await writeFile(expectedRoute,JSON.stringify(s.draft.route.state_ids)+'\n');
 const result=await op(c,`/api/sessions/${s.id}/build`,{requestId:`build-${name}`,expectedRevision:s.revision},false);
 const dir=path.join(c.config.workRoot,'operations',result.id);
 const evidence={name,status:result.status,operationId:result.id,project:path.join(dir,'input-project'),bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,expectedLayers,expectedExitTicks:expectedTicks,expectedStateTrackCounts:[4,4,4,4],sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,routeBindingSha256:s.draft.route_binding_sha256,wavSha256:null,independentPcmOracleRun:false};
 builds.push(evidence);await persist('builds-progress.json',builds);assert.equal(result.status,'succeeded',JSON.stringify(result));assert.ok(result.artifact);
 const response=await fetch(c.origin+result.artifact.url,{headers:{'X-Bugu-Token':c.token},signal:AbortSignal.timeout(15000)});assert.equal(response.status,200);const bytes=Buffer.from(await response.arrayBuffer());assert.equal(hash(bytes),result.artifact.sha256);assert.equal(bytes.subarray(8,12).toString(),'WAVE');evidence.wavSha256=hash(bytes);await persist('builds-progress.json',builds);return result.session;
}
async function restore(c,prior,priorContext,label){
 assert.notEqual(c.pid,priorContext.pid);assert.notEqual(c.token,priorContext.token);assert.notEqual(c.instanceId,priorContext.instanceId);
 const view=await api(c,'/api/recovery');assert.equal(view.diskRecovery.status,'available');assert.equal(view.diskRecovery.issues.length,0);
 assert.deepEqual(await readdir(path.join(c.config.workRoot,'operations')),[],'Discovery never auto-launches a job.');
 const candidate=view.diskRecovery.candidates.find(x=>x.id===prior.id);assert.ok(candidate,JSON.stringify(view));
 const body={candidateId:candidate.id,requestId:`restore-${label}`};const result=await op(c,'/api/recovery/restore',body);
 assert.deepEqual(facts(result.session),facts(prior));assert.equal(result.publication,undefined);assert.equal(result.session.artifact,null);assert.equal(result.session.validation.status,'not_run');
 assert.equal((await api(c,'/api/recovery/restore',body)).operationId,result.id);
 const inventory=await readdir(path.join(c.config.workRoot,'operations',result.id));assert.ok(!inventory.some(n=>['publication.json','render','bundle'].includes(n)));
 checkpoints.push({label,process:c.name,pid:c.pid,sessionId:result.session.id,priorSessionId:prior.id,facts:facts(result.session),automaticJobs:0});await persist('checkpoints.json',checkpoints);return result.session;
}
async function checkFresh(c,result,profile){
 const s=result.session,d=s.draft;assert.equal(d.schema,'bugu.sme.web-draft/v3');assert.equal(s.revision,1);assert.equal(s.actionCount,0);
 for(const field of ['document_revision','saved_revision'])assert.equal(d[field],1);
 assert.equal(d.generation,0);for(const field of ['dirty','source_dirty','history_dirty','can_undo','can_redo'])assert.equal(d[field],false);
 assert.equal(s.artifact,null);assert.equal(s.validation.status,'not_run');assert.equal(Boolean(d.cue_timing),profile==='graph-cue-v3');
 assert.deepEqual(d.states.map(s=>s.layers.length),[4,4,4,4]);
 assert.deepEqual(d.layer_gain_edit,{schema:'bugu.sme.layer-gain-edit/v1',min_db:-60,max_db:0,step_db:1});
 assert.deepEqual(d.layer_sound_swap,{schema:'bugu.sme.layer-sound-swap/v1',different_states:true});
 const dir=path.join(c.config.workRoot,result.project.location);const policyBytes=await readFile(path.join(dir,'author-spec.json'));
 assert.deepEqual(JSON.parse(policyBytes),{schema:'bugu.sme.scene-author/v3',profile:profile==='graph-cue-v3'?'bounded-directed-cue-exit/v1':'bounded-directed-scene/v1',generator:profile==='graph-cue-v3'?'bugu.sme.graph-cue-preview/v1':'bugu.sme.graph-preview/v1',default_route:'lowest-edge-id/v1'});
 assert.equal(hash(policyBytes),d.policy_sha256);assert.equal(hash(await readFile(path.join(dir,'project.toml'))),d.draft_sha256);
 const staged=path.join(c.config.workRoot,'operations',result.id,'recipe-stage');assert.equal(hash(await readFile(path.join(staged,'project.toml'))),d.draft_sha256);
 assert.equal(result.publication.staging.status,'observed');assert.notEqual(result.publication.outputId,result.publication.staging.outputId);
 assert.equal(result.publication.staging.outputRelativePath,`operations/${result.id}/recipe-stage`);
 return {session:s,createdProject:dir,createdTree:await tree(dir),initial:facts(s)};
}

try{
 for(const [label,recipe] of [['ordinary',recipeV1],['cue',recipeV2]]){
  const profile=label==='cue'?'graph-cue-v3':'graph-v3';const a=await launch(`${label}-create-edit`,{recipe});
  const caps=(await api(a,'/api/bootstrap')).capabilities;assert.equal(caps.graphCreateV3,true);assert.equal(caps.graphBuildV3,true);assert.equal(caps.initialLive,false);
  const result=await create(a,profile,`${label}-fresh`),fresh=await checkFresh(a,result,profile);let s=fresh.session;
  const ids=[s.draft.states[0].layers[0].id,s.draft.states[1].layers[0].id],sounds=ids.map(id=>layer(s,id).layer.sound_id);
  s=await command(a,s,gain(s,ids[0],-12),'gain-minus-twelve');const gained=s.draft.draft_sha256;
  s=await command(a,s,swap(s,ids),'swap-two-sources');const swappedSource=s.draft.draft_sha256;swapped(s,ids,sounds);
  s=await command(a,s,{type:'undo'},'undo-source-swap');assert.equal(s.draft.draft_sha256,gained);
  s=await command(a,s,{type:'redo'},'redo-source-swap');assert.equal(s.draft.draft_sha256,swappedSource);swapped(s,ids,sounds);
  let expectedTicks;
  if(label==='cue'){
   // A native graph transaction opens the ring. Expected route/ticks remain
   // explicitly supplied to the independent oracle; Web invents no script.
   const returning=s.draft.edges.find(e=>e.to===s.draft.initial_state);assert.ok(returning);
   s=await command(a,s,structural(s,'remove-edge',{edgeId:returning.id,expectedFrom:returning.from,expectedTo:returning.to}),'open-cue-ring');
   const cue=s.draft.cue_timing.states.find(c=>c.state===s.draft.initial_state),before=s.draft.draft_sha256;
   s=await command(a,s,structural(s,'set-exit-cue',{stateId:cue.state,segmentId:cue.segment,cueId:cue.cue,expectedTick:cue.tick,tick:3001}),'cue-tick-3001');
   const after=s.draft.draft_sha256;assert.notEqual(after,before);assert.equal(s.draft.cue_timing.states.find(c=>c.state===cue.state).tick,3001);
   s=await command(a,s,{type:'undo'},'undo-cue');assert.equal(s.draft.draft_sha256,before);
   s=await command(a,s,{type:'redo'},'redo-cue');assert.equal(s.draft.draft_sha256,after);
   expectedTicks=s.draft.states.map(state=>state.id===cue.state?3001:3840);
   assert.deepEqual(s.draft.cue_timing.states.map(c=>c.tick),expectedTicks);
  }
  const expectedLayers=ids.map((id,index)=>({id,sound:sounds[1-index],gainDb:index===0?-12:0,segment:layer(s,id).segment}));
  s=await save(a,s,`${label}-edited`);const edited=facts(s);s=await build(a,s,`${label}-before-restart`,expectedLayers,expectedTicks);const earlierBuild=builds.at(-1);
  const oldArtifact=s.artifact;s=await command(a,s,swap(s,ids),'reverse-before-restart');const reversed=s.draft.draft_sha256;
  s=await command(a,s,{type:'undo'},'undo-reverse-before-restart');assert.equal(s.draft.draft_sha256,edited.source);assert.equal(s.draft.source_dirty,false);assert.equal(s.draft.history_dirty,true);assert.equal(s.draft.can_redo,true);
  assert.equal((await fetch(a.origin+oldArtifact.url,{headers:{'X-Bugu-Token':a.token},signal:AbortSignal.timeout(15000)})).status,409);
  const prior=s;assert.deepEqual(await tree(fresh.createdProject),fresh.createdTree,'The fresh created project remains immutable after derived saves.');await a.stop();
  const b=await launch(`${label}-recovery-build`,{recipe,recoverFrom:a.config.workRoot});s=await restore(b,prior,a,`${label}-dirty-history`);
  s=await command(b,s,{type:'redo'},'redo-after-recovery');assert.equal(s.draft.draft_sha256,reversed);
  s=await command(b,s,{type:'undo'},'undo-reverse-after-recovery');assert.equal(s.draft.draft_sha256,edited.source);swapped(s,ids,sounds);
  s=await save(b,s,`${label}-final`);s=await build(b,s,`${label}-final`,expectedLayers,expectedTicks);
  const finalBuild=builds.at(-1);assert.equal(finalBuild.sourceSha256,earlierBuild.sourceSha256);assert.equal(finalBuild.policySha256,earlierBuild.policySha256);assert.equal(finalBuild.wavSha256,earlierBuild.wavSha256,'Save/recovery history must not change rendered PCM identity.');
  await b.stop();profiles.push({profile,recipe,initial:fresh.initial,final:facts(s),selectedLayerIds:ids,expectedLayers,createdProject:fresh.createdProject,dirtyHistoryRecovered:true,redoRestoredExactSource:true,repeatWavIdentical:true});await persist('profiles-progress.json',profiles);
 }
 // Both omission and explicit recipe preserve each native legacy recipe schema.
 // Separate processes keep each work root bounded and make retries observable.
 for(const [label,recipe,expectedSchema] of [['v1',recipeV1,'bugu.sme.web-draft/v1'],['v2',recipeV2,'bugu.sme.web-draft/v2']]){
  const snapshots=[];
  for(const [choice,profile] of [['omitted',undefined],['explicit','recipe']]){
   const c=await launch(`legacy-${label}-${choice}`,{recipe});const result=await create(c,profile,`legacy-${label}-${choice}`);
   assert.equal(result.session.draft.schema,expectedSchema);assert.equal(result.session.draft.states,undefined);assert.equal(result.session.draft.cue_timing,undefined);assert.equal(result.publication.staging,undefined);
   const dir=path.join(c.config.workRoot,result.project.location);assert.ok(!(await readdir(dir)).includes('author-spec.json'));
   snapshots.push({profile:profile??'omitted',source:result.session.draft.draft_sha256,projectTree:await tree(dir),draft:result.session.draft});await c.stop();
  }
  assert.equal(snapshots[0].source,snapshots[1].source);assert.deepEqual(snapshots[0].projectTree,snapshots[1].projectTree);assert.deepEqual(snapshots[0].draft,snapshots[1].draft);legacy.push({recipe:label,schema:expectedSchema,omittedEqualsExplicit:true,source:snapshots[0].source});
 }
 const noRuntimePins={...pins};delete noRuntimePins.runtimeV3;
 for(const profile of ['graph-v3','graph-cue-v3']){
  const authorOnly=await launch(`${profile}-without-runtime`,{executables:noRuntimePins});
  assert.equal((await api(authorOnly,'/api/bootstrap')).capabilities.graphCreateV3,true);assert.equal((await api(authorOnly,'/api/bootstrap')).capabilities.graphBuildV3,false);
  const authorOnlyCreated=await create(authorOnly,profile,`${profile}-no-runtime`);await checkFresh(authorOnly,authorOnlyCreated,profile);await authorOnly.stop();
 }
 const missingPins={...pins};delete missingPins.projectV3;
 const missing=await launch('missing-project-tool',{executables:missingPins});assert.equal((await api(missing,'/api/bootstrap')).capabilities.graphCreateV3,false);assert.equal((await api(missing,'/api/bootstrap')).capabilities.graphBuildV3,false);
 for(const profile of ['graph-v3','graph-cue-v3']){const rejected=await api(missing,'/api/projects/create',{recipeId:'recipe',requestId:`missing-${profile}`,name:'Missing project role',profile},409);assert.equal(rejected.error.code,'v3_tool_unavailable');}
 for(const [index,profile] of [null,0,'','graph',true,{},[]].entries()){const rejected=await api(missing,'/api/projects/create',{recipeId:'recipe',requestId:`malformed-${index}`,name:'Malformed profile',profile},400);assert.equal(rejected.error.code,'invalid_create_profile');}
 assert.deepEqual(await readdir(path.join(missing.config.workRoot,'operations')),[]);assert.deepEqual((await api(missing,'/api/bootstrap')).projects,[]);await missing.stop();
 assert.deepEqual(await tree(recipeV1Root),original);assert.deepEqual(await tree(recipeV2Root),v2Before);assert.deepEqual(await backendIdentity(),backendBefore,'Backend changed during frozen native execution. Rerun against a fresh frozen build.');
 const report={status:'passed',nativeExecutablesVerified:true,originalRecipeAnd16SourcesUnchanged:true,ownedV2SchemaOnlyCopyUnchanged:true,selectedNativePolicyExact:true,freshRevision1Generation0NoHistory:true,legacy,profiles,authoringWithoutRuntimeV3:true,missingProjectAndMalformedProfileBeforeJob:true,exactCreateRetryDeduplicated:true,actualRuntimeBuilds:builds.length,independentPcmOracleRun:false,independentOracleRequiredBuilds:builds.filter(b=>b.name.endsWith('-final')).map(b=>b.name),builds,checkpoints,events};
 await persist('report.json',report);console.log('PASS: real native graph creation, both profiles, exact history recovery and repeat PCM identities; independent oracle inputs exported.');
}catch(error){await persist('failure.json',{error:String(error),stack:error.stack,events,profiles,legacy,builds,checkpoints});throw error;}finally{
 const cleanup=[];for(const c of contexts){try{await c.stop();cleanup.push({name:c.name,pid:c.pid,status:'stopped'});}catch(error){cleanupFailed=true;cleanup.push({name:c.name,pid:c.pid,status:'unconfirmed',error:String(error),workRoot:c.config.workRoot});}}
 await persist('cleanup.json',cleanup);if(cleanupFailed)throw Error('Server cleanup unconfirmed; preserve ownership and inspect cleanup.json before retrying.');
}
