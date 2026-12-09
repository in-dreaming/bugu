// Real two-stage creation failures and SIGKILL windows using pinned native tools.
import assert from 'node:assert/strict';
import {fork,execFileSync} from 'node:child_process';
import {once} from 'node:events';
import {readFile,writeFile,mkdir,cp,readdir,stat} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';
const here=path.dirname(fileURLToPath(import.meta.url));
assert.equal(process.argv.length,5,'Usage: graph-create-v3-fault.integration.mjs FRESH_ROOT PINS_JSON COMPLETE_RECIPE_DIRECTORY');
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const executables=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
const recipe=path.join(root,'recipe');await cp(path.resolve(process.argv[4]),recipe,{recursive:true,errorOnExist:true});
const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
const contexts=[],results=[];
async function tree(dir){const rows=[];async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const f=path.join(d,e.name);if(e.isDirectory())await walk(f);else{assert.ok(e.isFile());rows.push([path.relative(dir,f),hash(await readFile(f))]);}}}await walk(dir);return hash(JSON.stringify(rows.sort()));}
const originalHash=await tree(recipe);
for(const pin of Object.values(executables))assert.equal(hash(await readFile(pin.path)),pin.sha256);
async function bounded(promise,label,ms=620000){let timer;try{return await Promise.race([promise,new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error(`${label} exceeded deadline; owner preserved.`)),ms);})]);}finally{clearTimeout(timer);}}
function message(c,predicate,label){return bounded(new Promise((resolve,reject)=>{function received(m){if(predicate(m)){cleanup();resolve(m);}}function exited(code,signal){cleanup();reject(Error(`${label} exited ${code}/${signal}`));}function cleanup(){c.child.off('message',received);c.child.off('exit',exited);}c.child.on('message',received);c.child.once('exit',exited);}),label);}
async function launch(name,recoverFrom,window='normal'){
 const config={workRoot:path.join(root,name),executables,projects:[],recipes:[{id:'recipe',name:'Creation fixture',path:path.join(recipe,'recipe.json')}],...(recoverFrom?{recoverFrom}:{})};
 const filename=path.join(root,`${name}-config.json`);await writeFile(filename,JSON.stringify(config));
 const child=fork(path.join(here,'graph-create-v3-fault-child.mjs'),[filename,window],{stdio:['ignore','ignore','pipe','ipc']});
 const c={name,child,config,stderr:'',async logs(){await writeFile(path.join(root,`${name}-stderr.log`),c.stderr);},async stop(){if(child.exitCode!==null||child.signalCode!==null){await c.logs();return;}const ended=once(child,'exit');child.send('stop');const [code,signal]=await bounded(ended,`${name} graceful stop`);assert.equal(code,0);assert.equal(signal,null);await c.logs();}};
 contexts.push(c);child.stderr.on('data',bytes=>c.stderr+=bytes);
 Object.assign(c,await message(c,m=>m.origin,`${name} startup`));return c;
}
async function api(c,url,body,status=body?202:200){const r=await fetch(c.origin+url,{method:body?'POST':'GET',signal:AbortSignal.timeout(30000),headers:{'X-Bugu-Token':c.token,...(body?{Origin:c.origin,'Content-Type':'application/json'}:{})},...(body?{body:JSON.stringify(body)}:{})});const v=await r.json();assert.equal(r.status,status,JSON.stringify(v));return v;}
async function terminal(c,id){const deadline=Date.now()+620000;while(Date.now()<deadline){const op=await api(c,`/api/operations/${id}`);if(op.status!=='running')return op;await new Promise(r=>setTimeout(r,100));}throw Error('Creation operation deadline.');}
async function arm(c){const armed=message(c,m=>m.armed,'Arm barrier');c.child.send('arm');await armed;}
async function exists(p){try{return (await stat(p)).isDirectory();}catch(e){if(e.code==='ENOENT')return false;throw e;}}
try{
 for(const window of ['stage-before','stage-after','final-before','final-after']){
  const a=await launch(window,undefined,window);await arm(a);const paused=message(a,m=>m.barrier,`${window} publication barrier`);
  const {operationId}=await api(a,'/api/projects/create',{recipeId:'recipe',name:`Crash ${window}`,profile:'graph-v3',requestId:`create-${window}`});
  const hit=await paused;assert.equal(hit.barrier,window);const publishedHash=await tree(hit.output);
  const killed=once(a.child,'exit');a.child.kill('SIGKILL');const [,signal]=await bounded(killed,`${window} kill`);assert.equal(signal,'SIGKILL');await a.logs();
  const priorHash=await tree(a.config.workRoot),dir=path.join(a.config.workRoot,'operations',operationId);
  const op=JSON.parse(await readFile(path.join(dir,'operation.json'),'utf8')),publication=JSON.parse(await readFile(path.join(dir,'publication.json'),'utf8'));
  assert.ok(publication.outputRelativePath.endsWith('/created-project'));assert.ok(publication.staging.outputRelativePath.endsWith('/recipe-stage'));assert.notEqual(publication.outputId,publication.staging.outputId);
  const stageIntent=JSON.parse(await readFile(path.join(dir,'recipe-stage-intent.json'),'utf8'));assert.equal(stageIntent.status,'unknown');
  let stageReceipt=null;try{stageReceipt=JSON.parse(await readFile(path.join(dir,'recipe-stage-receipt.json'),'utf8'));}catch(e){if(e.code!=='ENOENT')throw e;}
  assert.equal(stageReceipt!==null,window!=='stage-before');if(stageReceipt)assert.equal(stageReceipt.status,'observed');
  if(window.startsWith('final')){
   const native=execFileSync(executables.projectV3.path,['--operation','read','--project',hit.output],{timeout:300000,maxBuffer:1024*1024,encoding:'utf8'});
   await writeFile(path.join(root,`${window}-native-read.json`),native);const d=JSON.parse(native);assert.equal(d.schema,'bugu.sme.web-draft/v3');assert.equal(d.generation,0);assert.equal(d.document_revision,1);assert.equal(d.dirty,false);
  }
  const b=await launch(`${window}-recovery`,a.config.workRoot);const discovery=await api(b,'/api/recovery');assert.equal(discovery.diskRecovery.status,'blocked');assert.ok(discovery.diskRecovery.issues.some(i=>i.code==='prior_operation_unresolved'));
  assert.equal((await readdir(path.join(b.config.workRoot,'operations'))).length,0);assert.equal((await api(b,'/api/bootstrap')).projects.length,0);
  const denied=await api(b,'/api/recovery/restore',{candidateId:'00000000-0000-4000-8000-000000000000',requestId:'do-not-republish'},409);assert.equal(denied.error.code,'recovery_unavailable');assert.equal((await readdir(path.join(b.config.workRoot,'operations'))).length,0);await b.stop();
  const c=await launch(`${window}-next`,b.config.workRoot);const next=await api(c,'/api/recovery');assert.equal(next.diskRecovery.status,'blocked');assert.ok(next.diskRecovery.issues.some(i=>i.code==='prior_operation_unresolved'));assert.equal((await readdir(path.join(c.config.workRoot,'operations'))).length,0);await c.stop();
  assert.equal(await tree(a.config.workRoot),priorHash);assert.equal(await tree(hit.output),publishedHash);assert.equal(await tree(recipe),originalHash);
  results.push({window,status:'passed',signal,operationId,publishedOutput:hit.output,publishedTreeSha256:publishedHash,stageIntent,stageReceipt,operationStatus:op.status,publication,recovery:discovery.diskRecovery,nextRecovery:next.diskRecovery,originalRecipeUnchanged:true,publishedDirectoryUnchanged:true,automaticJobs:0,automaticRegistration:0});
  await writeFile(path.join(root,'progress.json'),JSON.stringify(results,null,2)+'\n');
 }
 const a=await launch('native-init-rejection',undefined,'invalid-policy');await arm(a);const injected=message(a,m=>m.injected,'Inject invalid private policy');
 const submitted=await api(a,'/api/projects/create',{recipeId:'recipe',name:'Rejected native init',profile:'graph-v3',requestId:'reject-policy'});await injected;const op=await terminal(a,submitted.operationId);assert.equal(op.status,'failed');
 const dir=path.join(a.config.workRoot,'operations',op.id);assert.equal(await exists(path.join(dir,'recipe-stage')),true);assert.equal(await exists(path.join(dir,'created-project')),false);
 assert.equal((await api(a,'/api/bootstrap')).projects.length,0);const recovery=await api(a,'/api/recovery');assert.equal(recovery.sessions.length,0);assert.ok(recovery.warnings.length>0);assert.match(JSON.stringify(recovery),/recipe-stage/);
 const stageReceipt=JSON.parse(await readFile(path.join(dir,'recipe-stage-receipt.json'),'utf8'));assert.equal(stageReceipt.status,'observed');
 const same=await api(a,'/api/projects/create',{recipeId:'recipe',name:'Rejected native init',profile:'graph-v3',requestId:'reject-policy'});assert.equal(same.operationId,op.id);assert.equal((await readdir(path.join(a.config.workRoot,'operations'))).length,1);
 await a.stop();const priorHash=await tree(a.config.workRoot);const b=await launch('native-init-rejection-recovery',a.config.workRoot);const discovery=await api(b,'/api/recovery');assert.equal((await readdir(path.join(b.config.workRoot,'operations'))).length,0);assert.equal((await api(b,'/api/bootstrap')).projects.length,0);await b.stop();assert.equal(await tree(a.config.workRoot),priorHash);assert.equal(await tree(recipe),originalHash);
 results.push({window:'real-native-init-rejection-after-recipe-publication',status:'passed',operation:op,stageReceipt,recovery,nextRecovery:discovery.diskRecovery,automaticJobs:0,registeredProjects:0,duplicateRequestReexecuted:false,originalRecipeUnchanged:true});
 await writeFile(path.join(root,'report.json'),JSON.stringify({status:'passed',scope:'four actual SIGKILL publication windows and one native init rejection after real recipe publication; not OS power loss',results},null,2)+'\n');
 console.log('PASS: four genuine creation publication SIGKILL windows, retained stages, no automatic retry/registration, and native init failure.');
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),stack:error.stack,results},null,2)+'\n');throw error;}finally{
 const cleanup=[];for(const c of contexts){try{await c.stop();cleanup.push({name:c.name,stopped:true});}catch(error){cleanup.push({name:c.name,stopped:false,error:String(error)});}}
 await writeFile(path.join(root,'cleanup.json'),JSON.stringify(cleanup,null,2)+'\n');if(cleanup.some(c=>!c.stopped))throw Error('Unconfirmed cleanup; preserve owner and inspect cleanup.json.');
}
