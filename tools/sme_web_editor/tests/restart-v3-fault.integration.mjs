// Real V3 native replay + eight process-kill persistence windows. No runtime render.
// Publishing is killed at its intent marker before invoking the V3 native publisher.
import assert from 'node:assert/strict';
import {fork} from 'node:child_process';
import {once} from 'node:events';
import {readFile,writeFile,mkdir,cp,readdir} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';
import {retarget} from './v3-fixture.mjs';
const here=path.dirname(fileURLToPath(import.meta.url));
assert.equal(process.argv.length,5,'Usage: node restart-v3-fault.integration.mjs FRESH_EVIDENCE_ROOT TOOL_PINS_JSON NATIVE_CREATED_V3_PROJECT');
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const executables=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
assert.ok(executables.projectV3&&executables.runtimeV3,'V3 pins required.');
const original=path.join(root,'original');await cp(path.resolve(process.argv[4]),original,{recursive:true,errorOnExist:true});
const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
async function tree(dir){const rows=[];async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const p=path.join(d,e.name);if(e.isDirectory())await walk(p);else rows.push([path.relative(dir,p),hash(await readFile(p))]);}}await walk(dir);return hash(JSON.stringify(rows.sort()));}
const originalHash=await tree(original);const children=[];const results=[];
async function launch(name,recoverFrom,window){
 const config={workRoot:path.join(root,name),executables,projects:[{id:'original',name:'Fault Test',path:original}],...(recoverFrom?{recoverFrom}:{})};
 const configFile=path.join(root,`${name}-config.json`);await writeFile(configFile,JSON.stringify(config));
 const child=fork(path.join(here,window?'restart-fault-child.mjs':'restart-child.mjs'),[configFile,...(window?[window]:[])],{stdio:['ignore','ignore','pipe','ipc']});children.push(child);let stderr='';child.stderr.on('data',c=>stderr+=c);child.on('exit',()=>writeFile(path.join(root,`${name}-stderr.log`),stderr));
 const msg=await Promise.race([once(child,'message').then(([m])=>m),once(child,'exit').then(([code,signal])=>{throw Error(`server exited before ready: ${code}/${signal}: ${stderr}`);})]);return {...msg,child,config,async stop(){const done=once(child,'exit');child.send('stop');await done;}};
}
async function api(c,url,body,status=body?202:200){const r=await fetch(c.origin+url,{method:body?'POST':'GET',headers:{'X-Bugu-Token':c.token,...(body?{Origin:c.origin,'Content-Type':'application/json'}:{})},...(body?{body:JSON.stringify(body)}:{})});const v=await r.json();assert.equal(r.status,status,JSON.stringify(v));return v;}
async function op(c,url,body){const {operationId}=await api(c,url,body);for(let n=0;n<3100;n++){const v=await api(c,`/api/operations/${operationId}`);if(v.status!=='running'){assert.equal(v.status,'succeeded',JSON.stringify(v));return v;}await new Promise(r=>setTimeout(r,100));}throw Error('operation timeout');}
async function message(c,predicate){return new Promise((resolve,reject)=>{const timer=setTimeout(()=>{c.child.off('message',listen);reject(Error('barrier timeout'));},30000);function listen(m){if(predicate(m)){clearTimeout(timer);c.child.off('message',listen);resolve(m);}}c.child.on('message',listen);});}
try{
 for(const window of ['snapshot-before','snapshot-after','restart-before','restart-after','terminal-before','terminal-after','publication-before','publication-after']){
  const c=await launch(window,undefined,window);let done=await op(c,'/api/sessions',{requestId:'open',projectId:'original'});let s=done.session;
  done=await op(c,`/api/sessions/${s.id}/commands`,{requestId:'gain12',expectedRevision:s.revision,action:retarget(s)});s=done.session;const oldHash=s.draft.draft_sha256;
  const armed=message(c,m=>m.armed);c.child.send('arm');await armed;const paused=message(c,m=>m.barrier);
  const publication=window.startsWith('publication');const submitted=await api(c,`/api/sessions/${s.id}/${publication?'save-as':'commands'}`,{requestId:'interrupted-request',expectedRevision:s.revision,...(publication?{name:'never-published'}:{action:retarget(s)})});
  const hit=await paused;await writeFile(path.join(root,`${window}-barrier.json`),JSON.stringify(hit,null,2)+'\n');
  const exited=once(c.child,'exit');c.child.kill('SIGKILL');const [code,signal]=await exited;assert.equal(signal,'SIGKILL');
  const priorTree=await tree(c.config.workRoot);const restored=await launch(`${window}-recovered`,c.config.workRoot);const view=await api(restored,'/api/recovery');
  assert.equal((await readdir(path.join(restored.config.workRoot,'operations'))).length,0);
  const expectedAvailable=window==='terminal-after';
  if(expectedAvailable){assert.equal(view.diskRecovery.status,'available');assert.equal(view.diskRecovery.candidates.length,1);done=await op(restored,'/api/recovery/restore',{requestId:'explicit-only',candidateId:view.diskRecovery.candidates[0].id});assert.notEqual(done.session.draft.draft_sha256,oldHash);assert.equal(done.session.draft.schema,'bugu.sme.web-draft/v3');assert.equal(done.session.draft.document_revision,s.draft.document_revision+1);assert.equal(done.session.draft.policy_sha256,s.draft.policy_sha256);assert.equal(done.session.artifact,null);assert.equal(done.session.validation.status,'not_run');assert.equal(done.publication,undefined);}
  else {assert.equal(view.diskRecovery.status,'blocked');assert.ok(view.diskRecovery.issues.some(i=>i.code==='prior_operation_unresolved'));await api(restored,'/api/recovery/restore',{requestId:'must-not-replay',candidateId:s.id},409);assert.equal((await readdir(path.join(restored.config.workRoot,'operations'))).length,0);}
  if(window==='publication-after')assert.ok(view.diskRecovery.issues.some(i=>i.code==='prior_publication_unknown'&&i.operationId===submitted.operationId));
  const opDir=path.join(c.config.workRoot,'operations',submitted.operationId);const names=await readdir(opDir);if(publication){assert.ok(!names.includes('saved-project'));assert.ok(!names.includes('save.stdout.log'));}
  await restored.stop();assert.equal(await tree(c.config.workRoot),priorTree);
  if(!expectedAvailable){const next=await launch(`${window}-again`,restored.config.workRoot);const nextView=await api(next,'/api/recovery');assert.equal(nextView.diskRecovery.status,'blocked');if(window==='publication-after')assert.ok(nextView.diskRecovery.issues.some(i=>i.code==='prior_publication_unknown'));assert.equal((await readdir(path.join(next.config.workRoot,'operations'))).length,0);await next.stop();}
  results.push({window,pid:c.pid,signal,status:'passed',recovery:view.diskRecovery,automatic_jobs:0,publication_attempts:0,prior_metadata_unchanged:true});await writeFile(path.join(root,'progress.json'),JSON.stringify(results,null,2));
 }
 assert.equal(await tree(original),originalHash);await writeFile(path.join(root,'report.json'),JSON.stringify({status:'passed',original_unchanged:true,real_sigkill_windows:results.length,power_loss_tested:false,results},null,2)+'\n');console.log(`PASS: ${results.length} real process kill windows; no automatic jobs, publication, or stale draft import.`);
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),results},null,2));throw error;}finally{for(const child of children)if(child.exitCode===null&&child.signalCode===null)child.kill('SIGTERM');}
