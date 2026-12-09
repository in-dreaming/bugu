/** Real HTTP + independently pinned native V3 tools + fresh Node processes.
 * Run only after the native tools have been built/frozen. No mock executables.
 * This validates the bridge and playback receipts, not the independent PCM oracle.
 */
import assert from 'node:assert/strict';
import {fork} from 'node:child_process';
import {once} from 'node:events';
import {readFile,writeFile,mkdir,cp,readdir} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';
import {retarget} from './v3-fixture.mjs';
const here=path.dirname(fileURLToPath(import.meta.url));
assert.equal(process.argv.length,5,'Usage: node restart-v3.integration.mjs FRESH_EVIDENCE_ROOT TOOL_PINS_JSON NATIVE_CREATED_V3_PROJECT');
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
assert.ok(pins.projectV3&&pins.runtimeV3,'Separate pinned V3 project/runtime roles required.');
const original=path.join(root,'original');await cp(path.resolve(process.argv[4]),original,{recursive:true,errorOnExist:true});
const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
async function tree(dir){const rows=[];async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const file=path.join(d,e.name);if(e.isDirectory())await walk(file);else {assert.ok(e.isFile(),'No symlinks in fixtures.');rows.push([path.relative(dir,file),hash(await readFile(file))]);}}}await walk(dir);return hash(JSON.stringify(rows.sort()));}
const originalHash=await tree(original),children=[],events=[],builds=[],checkpoints=[];
const delay=ms=>new Promise(resolve=>setTimeout(resolve,ms));
async function launch(name,recoverFrom){
 const config={workRoot:path.join(root,name),executables:pins,projects:[{id:'original',name:'V3 original',path:original}],...(recoverFrom?{recoverFrom}:{})};
 const filename=path.join(root,`${name}-config.json`);await writeFile(filename,JSON.stringify(config));
 const child=fork(path.join(here,'restart-child.mjs'),[filename],{stdio:['ignore','ignore','pipe','ipc']});children.push(child);let stderr='';child.stderr.on('data',bytes=>stderr+=bytes);
 const msg=await Promise.race([once(child,'message').then(([m])=>m),once(child,'exit').then(([code,signal])=>{throw Error(`server ${name} exited ${code}/${signal}: ${stderr}`);})]);
 const context={...msg,child,config,name,async stop(){const exited=once(child,'exit');child.send('stop');await exited;await writeFile(path.join(root,`${name}-stderr.log`),stderr);}};
 events.push({event:'launch',name,pid:msg.pid,tokenSha256:hash(msg.token)});return context;
}
async function api(c,url,body,status=body?202:200){const r=await fetch(c.origin+url,{method:body?'POST':'GET',headers:{'X-Bugu-Token':c.token,...(body?{Origin:c.origin,'Content-Type':'application/json'}:{})},...(body?{body:JSON.stringify(body)}:{})});const v=await r.json();assert.equal(r.status,status,JSON.stringify(v));return v;}
async function op(c,url,body,succeeds=true){const {operationId}=await api(c,url,body);const deadline=Date.now()+620000;while(Date.now()<deadline){const v=await api(c,`/api/operations/${operationId}`);if(v.status!=='running'){events.push({event:'operation',process:c.name,id:operationId,kind:v.kind,status:v.status,diagnostics:v.diagnostics});if(succeeds)assert.equal(v.status,'succeeded',JSON.stringify(v));return v;}await delay(100);}throw Error('Native bridge operation exceeded its execution deadline.');}
async function command(c,s,action,name){return (await op(c,`/api/sessions/${s.id}/commands`,{requestId:name,expectedRevision:s.revision,action})).session;}
function facts(s){const d=s.draft;return {source:d.draft_sha256,policy:d.policy_sha256,authority:d.authority_sha256,saved_revision:d.saved_revision,revision:d.document_revision,generation:d.generation,dirty:d.dirty,source_dirty:d.source_dirty,history_dirty:d.history_dirty,can_undo:d.can_undo,can_redo:d.can_redo,states:d.states,edges:d.edges,initial:d.initial_state,route:d.route,script:d.script_sha256,provenance:d.provenance_sha256,route_binding:d.route_binding_sha256};}
async function save(c,s,name){const result=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:`save-${name.replaceAll(' ','-')}`,expectedRevision:s.revision,name});assert.equal(result.publication.status,'observed');assert.equal(result.publication.registered,true);assert.equal(result.session.draft.dirty,false);assert.equal(result.session.draft.saved_revision,s.draft.document_revision);return result.session;}
async function build(c,s,name){
 const expectedRoute=path.join(root,`${name}-expected-route.json`);await writeFile(expectedRoute,JSON.stringify(s.draft.route.state_ids)+'\n');
 const result=await op(c,`/api/sessions/${s.id}/build`,{requestId:`build-${name}`,expectedRevision:s.revision},false);
 const dir=path.join(c.config.workRoot,'operations',result.id),evidence={name,status:result.status,operationId:result.id,project:path.join(dir,'input-project'),bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,wavSha256:null,sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,routeBindingSha256:s.draft.route_binding_sha256,independentPcmOracleRun:false};
 builds.push(evidence);await writeFile(path.join(root,'builds-progress.json'),JSON.stringify(builds,null,2)+'\n');
 assert.equal(result.status,'succeeded',JSON.stringify(result));assert.ok(result.artifact);
 const audio=await fetch(c.origin+result.artifact.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(audio.status,200);const bytes=Buffer.from(await audio.arrayBuffer());assert.equal(hash(bytes),result.artifact.sha256);assert.equal(bytes.subarray(8,12).toString(),'WAVE');evidence.wavSha256=hash(bytes);
 await writeFile(path.join(root,'builds-progress.json'),JSON.stringify(builds,null,2)+'\n');return result.session;
}
async function discovery(c,prior){const view=await api(c,'/api/recovery');assert.equal(view.diskRecovery.status,'available');assert.equal((await readdir(path.join(c.config.workRoot,'operations'))).length,0);assert.notEqual(view.instanceId,prior.instanceId);events.push({event:'recovery-discovery',process:c.name,instanceId:view.instanceId,priorInstanceId:prior.instanceId,candidates:view.diskRecovery.candidates,operationDirectories:0});return view;}
async function restore(c,candidate,expected,label){const request={candidateId:candidate.id,requestId:`restore-${label}`};const result=await op(c,'/api/recovery/restore',request);assert.deepEqual(facts(result.session),facts(expected));checkpoints.push({label,process:c.name,pid:c.pid,priorSessionId:expected.id,sessionId:result.session.id,projectLocation:result.session.projectLocation,facts:facts(result.session)});await writeFile(path.join(root,'checkpoints.json'),JSON.stringify(checkpoints,null,2)+'\n');assert.equal(result.session.validation.status,'not_run');assert.equal(result.session.artifact,null);assert.equal(result.publication,undefined);const same=await api(c,'/api/recovery/restore',request);assert.equal(same.operationId,result.id);const dir=path.join(c.config.workRoot,'operations',result.id);assert.ok(!(await readdir(dir)).some(name=>name==='publication.json'||name==='render'||name==='bundle'));return result.session;}
try{
 const a=await launch('process-a');const boot=await api(a,'/api/bootstrap');assert.equal(boot.capabilities.explicitGraphV3,true);assert.equal(boot.capabilities.graphBuildV3,true);
 const aView=await api(a,'/api/recovery');a.instanceId=aView.instanceId;events.push({event:'initial-instance',process:a.name,instanceId:a.instanceId});
 let originalDirty=(await op(a,'/api/sessions',{projectId:'original',requestId:'open-original-dirty'})).session;assert.equal(originalDirty.draft.schema,'bugu.sme.web-draft/v3');const baseFacts=facts(originalDirty);
 originalDirty=await command(a,originalDirty,retarget(originalDirty),'edit-original');assert.equal(originalDirty.draft.source_dirty,true);
 let branch=(await op(a,'/api/sessions',{projectId:'original',requestId:'open-saved-branch'})).session;
 branch=await command(a,branch,retarget(branch),'edit-branch');const editedSource=branch.draft.draft_sha256;
 branch=await command(a,branch,{type:'undo'},'undo-before-save');assert.equal(branch.draft.draft_sha256,baseFacts.source);assert.equal(branch.draft.dirty,true);assert.equal(branch.draft.source_dirty,false);assert.equal(branch.draft.history_dirty,true);assert.equal(branch.draft.can_redo,true);
 branch=await save(a,branch,'Saved redo history');assert.equal(branch.draft.can_redo,true);
 branch=await command(a,branch,{type:'redo'},'redo-across-save');assert.equal(branch.draft.draft_sha256,editedSource);branch=await save(a,branch,'Retargeted branch');branch=await build(a,branch,'before-restart');const staleArtifact=branch.artifact;
 branch=await command(a,branch,retarget(branch),'edit-saved-successor');assert.equal(branch.artifact,null);const stale=await fetch(a.origin+staleArtifact.url,{headers:{'X-Bugu-Token':a.token}});assert.equal(stale.status,409);
 // Unsupported legacy operation must not change V3 session authority.
 const beforeRejected=facts(branch);const rejected=await op(a,`/api/sessions/${branch.id}/commands`,{requestId:'reject-v3-gain',expectedRevision:branch.revision,action:{type:'gain',layerId:branch.draft.states[0].layers[0].id,expectedGainDb:branch.draft.states[0].layers[0].gain_db,gainDb:branch.draft.states[0].layers[0].gain_db===-39?-38:-39}},false);assert.equal(rejected.status,'failed');assert.deepEqual(facts(rejected.session),beforeRejected);
 const aRoot=a.config.workRoot;await a.stop();
 const b=await launch('process-b',aRoot);assert.notEqual(a.pid,b.pid);assert.notEqual(a.token,b.token);const bView=await discovery(b,a);b.instanceId=bView.instanceId;assert.equal(bView.diskRecovery.candidates.length,2);
 const bOriginal=await restore(b,bView.diskRecovery.candidates.find(c=>c.id===originalDirty.id),originalDirty,'b-original');const bBranch=await restore(b,bView.diskRecovery.candidates.find(c=>c.id===branch.id),branch,'b-branch');assert.ok(bBranch.projectLocation.endsWith('/recovered-project'));await b.stop();
 const c=await launch('process-c',b.config.workRoot);assert.notEqual(c.pid,b.pid);assert.notEqual(c.token,b.token);const cView=await discovery(c,b);assert.equal(cView.diskRecovery.candidates.length,2);
 await restore(c,cView.diskRecovery.candidates.find(v=>v.id===bOriginal.id),bOriginal,'c-original');let cBranch=await restore(c,cView.diskRecovery.candidates.find(v=>v.id===bBranch.id),bBranch,'c-branch');cBranch=await save(c,cBranch,'After restart');cBranch=await build(c,cBranch,'after-restart');await c.stop();
 assert.equal(await tree(original),originalHash);
 // Exact policy bytes matter even when semantic policy still parses.
 const policyPath=path.join(original,'author-spec.json'),policyBefore=await readFile(policyPath);await writeFile(policyPath,Buffer.concat([policyBefore,Buffer.from('\n')]));
 const conflict=await launch('policy-conflict',aRoot);const conflictView=await api(conflict,'/api/recovery');const conflictOp=await op(conflict,'/api/recovery/restore',{candidateId:conflictView.diskRecovery.candidates.find(v=>v.id===originalDirty.id).id,requestId:'reject-changed-policy'},false);assert.equal(conflictOp.status,'failed');assert.equal(conflictOp.diagnostics[0].code,'recovery_source_conflict');assert.equal(conflictOp.publication,undefined);await conflict.stop();await writeFile(policyPath,policyBefore);
 // Genuine idle SIGKILL after the V3 dirty snapshot and terminal receipt persisted.
 const crashed=await launch('idle-crash');crashed.instanceId=(await api(crashed,'/api/recovery')).instanceId;
 let crashDraft=(await op(crashed,'/api/sessions',{projectId:'original',requestId:'open-idle-crash'})).session;crashDraft=await command(crashed,crashDraft,retarget(crashDraft),'edit-before-idle-crash');
 const killed=once(crashed.child,'exit');crashed.child.kill('SIGKILL');assert.equal((await killed)[1],'SIGKILL');
 const afterCrash=await launch('after-idle-crash',crashed.config.workRoot);const crashView=await discovery(afterCrash,crashed);assert.equal(crashView.diskRecovery.candidates.length,1);await restore(afterCrash,crashView.diskRecovery.candidates[0],crashDraft,'after-idle-crash');await afterCrash.stop();
 // Preserve unknown prior publication; no automatic reissue or jobs on discovery.
 const synthetic=path.join(root,'synthetic-uncertainty');await cp(aRoot,synthetic,{recursive:true,errorOnExist:true});const names=await readdir(path.join(synthetic,'operations')),receiptPath=path.join(synthetic,'operations',names[0],'operation.json');const receipt=JSON.parse(await readFile(receiptPath,'utf8'));Object.assign(receipt,{status:'failed',phase:'custody-unknown',publication:{status:'unknown'}});await writeFile(receiptPath,JSON.stringify(receipt));const priorHash=await tree(synthetic);
 const blocked=await launch('blocked',synthetic);const blockedView=await api(blocked,'/api/recovery');assert.equal(blockedView.diskRecovery.status,'blocked');assert.ok(blockedView.diskRecovery.issues.some(i=>i.code==='prior_publication_unknown'));await api(blocked,'/api/recovery/restore',{candidateId:blockedView.diskRecovery.candidates[0].id,requestId:'must-not-replay'},409);assert.equal((await readdir(path.join(blocked.config.workRoot,'operations'))).length,0);await blocked.stop();assert.equal(await tree(synthetic),priorHash);assert.equal(await tree(original),originalHash);
 const report={status:'passed',different_processes:true,new_tokens_and_instances:true,original_unchanged:true,native_retarget_undo_redo:true,redo_across_save:true,source_history_policy_roundtrip:true,original_and_saved_successor_twice_restored:true,automatic_recovery_jobs:0,recovery_publications:0,recovery_runtime_invocations:0,stale_artifact_rejected:true,policy_byte_tamper_rejected:true,unknown_custody_blocks:true,idle_sigkill_dirty_recovery:true,independentPcmOracleRun:false,builds,checkpoints,events};await writeFile(path.join(root,'report.json'),JSON.stringify(report,null,2)+'\n');console.log('PASS: V3 real retarget/save/history/reopen/two restarts/build/audio. Independent PCM oracle remains separate.');
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),stack:error.stack,events,builds,checkpoints},null,2)+'\n');throw error;}finally{for(const child of children)if(child.exitCode===null&&child.signalCode===null)child.kill('SIGTERM');}
