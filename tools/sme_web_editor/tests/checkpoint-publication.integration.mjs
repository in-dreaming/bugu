// Actual post-native-publication process crashes, separate from intent-marker tests.
import assert from 'node:assert/strict';
import {fork,execFileSync} from 'node:child_process';
import {once} from 'node:events';
import {readFile,writeFile,mkdir,cp,readdir,stat} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {retarget} from './v3-fixture.mjs';
import {initialV3Plan,validateV3Draft} from '../graph_v3.ts';
import {createHash} from 'node:crypto';
const here=path.dirname(fileURLToPath(import.meta.url));
assert.equal(process.argv.length,5,'Usage: node checkpoint-publication.integration.mjs FRESH_EVIDENCE_ROOT FINAL_PINS_JSON NATIVE_CREATED_V3_PROJECT');
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const executables=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
assert.ok(executables.projectV3&&executables.runtimeV3,'Final V3 executable pins required.');
const original=path.join(root,'original');await cp(path.resolve(process.argv[4]),original,{recursive:true,errorOnExist:true});
const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
assert.equal(hash(await readFile(executables.projectV3.path)),executables.projectV3.sha256);
async function tree(dir){const rows=[];async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const file=path.join(d,e.name);if(e.isDirectory())await walk(file);else{assert.ok(e.isFile());rows.push([path.relative(dir,file),hash(await readFile(file))]);}}}await walk(dir);return hash(JSON.stringify(rows.sort()));}
const originalHash=await tree(original),children=[],results=[];
async function launch(name,recoverFrom,window='normal'){
 const config={workRoot:path.join(root,name),executables,projects:[{id:'original',name:'Published crash fixture',path:original}],...(recoverFrom?{recoverFrom}:{})};
 const filename=path.join(root,`${name}-config.json`);await writeFile(filename,JSON.stringify(config));
 const child=fork(path.join(here,'checkpoint-publication-child.mjs'),[filename,window],{stdio:['ignore','ignore','pipe','ipc']});children.push(child);let stderr='';child.stderr.on('data',bytes=>stderr+=bytes);
 const ready=await Promise.race([once(child,'message').then(([m])=>m),once(child,'exit').then(([code,signal])=>{throw Error(`server ${name} exited ${code}/${signal}: ${stderr}`);})]);
 return {...ready,child,config,name,async stop(){const done=once(child,'exit');child.send('stop');await done;await writeFile(path.join(root,`${name}-stderr.log`),stderr);},async saveStderr(){await writeFile(path.join(root,`${name}-stderr.log`),stderr);}};
}
async function api(c,url,body,status=body?202:200){const r=await fetch(c.origin+url,{method:body?'POST':'GET',headers:{'X-Bugu-Token':c.token,...(body?{Origin:c.origin,'Content-Type':'application/json'}:{})},...(body?{body:JSON.stringify(body)}:{})});const v=await r.json();assert.equal(r.status,status,JSON.stringify(v));return v;}
async function operation(c,url,body){const {operationId}=await api(c,url,body);const deadline=Date.now()+620000;while(Date.now()<deadline){const op=await api(c,`/api/operations/${operationId}`);if(op.status!=='running'){assert.equal(op.status,'succeeded',JSON.stringify(op));return op;}await new Promise(r=>setTimeout(r,100));}throw Error('Native operation execution deadline.');}
function message(c,predicate){return new Promise((resolve,reject)=>{const timer=setTimeout(()=>{c.child.off('message',listen);reject(Error('Post-publication barrier deadline.'));},620000);function listen(m){if(predicate(m)){clearTimeout(timer);c.child.off('message',listen);resolve(m);}}c.child.on('message',listen);});}
async function strictRead(project,label){
 assert.equal(hash(await readFile(executables.projectV3.path)),executables.projectV3.sha256);
 let bytes;try{bytes=execFileSync(executables.projectV3.path,['--operation','read','--project',project],{timeout:300000,maxBuffer:1024*1024,encoding:'utf8'});}catch(error){await writeFile(path.join(root,`${label}-native-read.stderr.log`),String(error.stderr||error));throw error;}
 await writeFile(path.join(root,`${label}-native-read.json`),bytes);
 const draft=JSON.parse(bytes),plan=initialV3Plan(hash(await readFile(path.join(project,'project.toml'))),hash(await readFile(path.join(project,'author-spec.json'))),hash(await readFile(path.join(project,'source-provenance-v3.json'))),draft.saved_revision);
 validateV3Draft(draft,plan,draft.plan_sha256);assert.equal(draft.dirty,false);return draft;
}
try{
 for(const window of ['observed-before','observed-after']){
  const a=await launch(window,undefined,window);let op=await operation(a,'/api/sessions',{projectId:'original',requestId:'open'});let session=op.session;
  op=await operation(a,`/api/sessions/${session.id}/commands`,{requestId:'retarget',expectedRevision:session.revision,action:retarget(session)});session=op.session;assert.equal(session.draft.dirty,true);
  const armed=message(a,m=>m.armed);a.child.send('arm');await armed;const paused=message(a,m=>m.barrier);
  const submitted=await api(a,`/api/sessions/${session.id}/checkpoint`,{requestId:'publish-before-kill',expectedRevision:session.revision,name:'Published preserved',acknowledged:true,expectedDraftSha256:session.draft.draft_sha256,expectedPlanSha256:session.draft.plan_sha256});
  const hit=await paused;await writeFile(path.join(root,`${window}-barrier.json`),JSON.stringify(hit,null,2)+'\n');
  assert.equal(hit.publication.status,'observed');assert.equal(hit.publication.receipt.after_project_sha256,session.draft.draft_sha256);assert.ok((await stat(hit.publishedProject)).isDirectory());
  const publishedHash=await tree(hit.publishedProject);const killed=once(a.child,'exit');a.child.kill('SIGKILL');const [,signal]=await killed;assert.equal(signal,'SIGKILL');await a.saveStderr();
  const priorHash=await tree(a.config.workRoot),opDir=path.join(a.config.workRoot,'operations',submitted.operationId);
  const operationReceipt=JSON.parse(await readFile(path.join(opDir,'operation.json'),'utf8')),publicationReceipt=JSON.parse(await readFile(path.join(opDir,'publication.json'),'utf8'));
  const native=await strictRead(hit.publishedProject,window);assert.equal(native.draft_sha256,session.draft.draft_sha256);assert.equal(native.policy_sha256,session.draft.policy_sha256);assert.equal(native.can_undo,false);assert.equal(native.can_redo,false);assert.equal(native.generation,0);assert.equal(native.document_revision,1);assert.equal(await tree(hit.publishedProject),publishedHash);
  const b=await launch(`${window}-recovered`,a.config.workRoot);assert.notEqual(b.pid,a.pid);assert.notEqual(b.token,a.token);const discovery=await api(b,'/api/recovery');assert.equal((await readdir(path.join(b.config.workRoot,'operations'))).length,0);assert.equal(discovery.diskRecovery.status,'blocked');assert.ok(discovery.diskRecovery.issues.some(i=>i.code==='prior_operation_unresolved'));
  const denied=await api(b,'/api/recovery/restore',{candidateId:session.id,requestId:'must-not-republish'},409);assert.equal(denied.error.code,'recovery_unresolved');assert.equal((await readdir(path.join(b.config.workRoot,'operations'))).length,0);await b.stop();
  const c=await launch(`${window}-next-generation`,b.config.workRoot);const next=await api(c,'/api/recovery');assert.equal(next.diskRecovery.status,'blocked');assert.ok(next.diskRecovery.issues.some(i=>i.code==='prior_operation_unresolved'));assert.equal((await readdir(path.join(c.config.workRoot,'operations'))).length,0);await c.stop();
  assert.equal(await tree(a.config.workRoot),priorHash);assert.equal(await tree(hit.publishedProject),publishedHash);assert.equal(await tree(original),originalHash);
  results.push({window,status:'passed',signal,pid:a.pid,recoveryPid:b.pid,nextPid:c.pid,operationId:submitted.operationId,publishedProject:hit.publishedProject,publishedTreeHash:publishedHash,publishedSourceHash:native.draft_sha256,publishedNativeRead:'passed',observedDiskOperation:{status:operationReceipt.status,phase:operationReceipt.phase,receiptStatus:operationReceipt.receiptStatus,publication:operationReceipt.publication},observedDiskPublication:publicationReceipt,recovery:discovery.diskRecovery,nextRecovery:next.diskRecovery,automaticJobs:0,republishedProjects:0,priorMetadataUnchanged:true,publishedDirectoryPreserved:true});
  await writeFile(path.join(root,'progress.json'),JSON.stringify(results,null,2)+'\n');
 }
 const failed=await launch('terminal-rename-failure',undefined,'terminal-rename-failure');let before=(await operation(failed,'/api/sessions',{projectId:'original',requestId:'open'})).session;
 before=(await operation(failed,`/api/sessions/${before.id}/commands`,{requestId:'edit',expectedRevision:before.revision,action:retarget(before)})).session;
 const armed=message(failed,m=>m.armed);failed.child.send('arm');await armed;
 const body={requestId:'terminal-failure',expectedRevision:before.revision,name:'Unregistered copy',acknowledged:true,expectedDraftSha256:before.draft.draft_sha256,expectedPlanSha256:before.draft.plan_sha256},url=`/api/sessions/${before.id}/checkpoint`;
 const admitted=await api(failed,url,body);let terminal;for(let i=0;i<6200;i++){terminal=await api(failed,`/api/operations/${admitted.operationId}`);if(terminal.status!=='running')break;await new Promise(r=>setTimeout(r,100));}
 assert.equal(terminal.status,'failed');assert.equal(terminal.receiptStatus,'failed');assert.equal(terminal.publication.registered,false);assert.equal(terminal.project,undefined);assert.equal(terminal.session.projectId,before.projectId);assert.equal(terminal.session.revision,before.revision);assert.equal(terminal.session.draft.plan_sha256,before.draft.plan_sha256);assert.equal(terminal.session.actionCount,before.actionCount);assert.equal((await api(failed,url,body)).operationId,terminal.id);
 assert.equal((await api(failed,'/api/bootstrap')).projects.length,1);assert.equal((await api(failed,url,{...body,requestId:'cannot-republish'},503)).error.code,'custody_unknown');
 await failed.stop();const blocked=await launch('terminal-failure-recovery',failed.config.workRoot);assert.equal((await api(blocked,'/api/recovery')).diskRecovery.status,'blocked');await blocked.stop();results.push({window:'terminal-rename-failure',status:'passed',operationId:terminal.id,originalDraftRestored:true,copyUnregistered:true,admissionPoisoned:true});
 await writeFile(path.join(root,'report.json'),JSON.stringify({status:'passed',scope:'two SIGKILL windows after native source publication plus injected terminal receipt rename failure; not OS power loss',originalUnchanged:true,finalProjectToolSha256:executables.projectV3.sha256,results},null,2)+'\n');console.log('PASS: two actual post-native-publication SIGKILL windows; published projects retained and native-readable; recovery remains blocked without new jobs.');
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),stack:error.stack,results},null,2)+'\n');throw error;}finally{for(const child of children)if(child.exitCode===null&&child.signalCode===null)child.kill('SIGTERM');}
