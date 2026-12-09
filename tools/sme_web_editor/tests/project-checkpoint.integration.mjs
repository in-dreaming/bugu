import assert from 'node:assert/strict';
import {readFile,writeFile,mkdir} from 'node:fs/promises';
import path from 'node:path';
import {startServer} from '../server.ts';
import {loadCatalog} from '../restart.ts';
import {retarget} from './v3-fixture.mjs';
const [root,pins,project]=process.argv.slice(2);assert.ok(root&&pins&&project);await mkdir(root,{mode:0o700});
const executables=JSON.parse(await readFile(pins,'utf8')).executables;
const workRoot=path.join(root,'work');const server=await startServer({workRoot,executables,projects:[{id:'original',name:'Original',path:project}]});
async function api(url,body,status=body?202:200){const r=await fetch(server.origin+url,{method:body?'POST':'GET',headers:{'X-Bugu-Token':server.token,...(body?{Origin:server.origin,'Content-Type':'application/json'}:{})},...(body?{body:JSON.stringify(body)}:{})});const v=await r.json();assert.equal(r.status,status,JSON.stringify(v));return v;}
async function operation(url,body){const {operationId}=await api(url,body);for(let i=0;i<6200;i++){const op=await api(`/api/operations/${operationId}`);if(op.status!=='running'){assert.equal(op.status,'succeeded',JSON.stringify(op));return op;}await new Promise(r=>setTimeout(r,100));}throw Error('Operation deadline');}
const results=[];let closed=false;
try{
 let s=(await operation('/api/sessions',{requestId:'open',projectId:'original'})).session;
 assert.equal((await api('/api/bootstrap')).capabilities.graphCheckpointV3,true);
 for(const mode of ['clean','dirty','redo-tail','history-only']){
  if(mode!=='clean')s=(await operation(`/api/sessions/${s.id}/commands`,{requestId:`${mode}-edit`,expectedRevision:s.revision,action:retarget(s)})).session;
  if(mode==='redo-tail'||mode==='history-only')s=(await operation(`/api/sessions/${s.id}/commands`,{requestId:`${mode}-undo`,expectedRevision:s.revision,action:{type:'undo'}})).session;
  if(mode==='redo-tail')s=(await operation(`/api/sessions/${s.id}/save-as`,{requestId:`${mode}-save`,expectedRevision:s.revision,name:'Saved redo tail'})).session;
  const prior=s,url=`/api/sessions/${s.id}/checkpoint`,body={requestId:`${mode}-checkpoint`,name:mode,expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true};
  assert.equal((await api(url,{...body,requestId:`${mode}-no-ack`,acknowledged:false},409)).error.code,'checkpoint_acknowledgement');
  const op=await operation(url,body);s=op.session;
  assert.equal((await api(url,body)).operationId,op.id);assert.equal((await api(url,Object.fromEntries(Object.entries(body).reverse()))).operationId,op.id);
  assert.equal((await api(url,{...body,name:'changed'},409)).error.code,'request_id_conflict');
  assert.equal((await api(url,{...body,requestId:`${mode}-late`},409)).error.code,'stale_revision');
  assert.equal((await api(`/api/operations/${op.id}/cancel`,{},409)).error.code,'not_cancellable');
  assert.equal(s.id,prior.id);assert.notEqual(s.projectId,prior.projectId);assert.equal(s.draft.draft_sha256,prior.draft.draft_sha256);assert.equal(s.draft.generation,0);assert.equal(s.draft.document_revision,1);assert.equal(s.actionCount,0);assert.equal(s.draft.can_undo,false);assert.equal(s.draft.can_redo,false);assert.equal(s.artifact,null);
  assert.ok((await api('/api/bootstrap')).projects.some(p=>p.id===prior.projectId));
  results.push({mode,operationId:op.id,projectId:s.projectId});
 }
 await server.close();closed=true;const catalog=await loadCatalog(workRoot);assert.equal(catalog.view.status,'available');assert.equal(catalog.candidates.get(s.id).project.id,s.projectId);
 await writeFile(path.join(root,'report.json'),JSON.stringify({status:'passed',results,recovery:catalog.view},null,2)+'\n');
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),stack:error.stack,results},null,2)+'\n');throw error;}finally{if(!closed)await server.close();}
