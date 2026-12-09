/** Real pinned HTTP operation. Raw native logs remain in each owned operation. */
import assert from 'node:assert/strict';
import {readFile,writeFile,mkdir} from 'node:fs/promises';
import path from 'node:path';
import {startServer} from '../server.ts';
import {loadCatalog} from '../restart.ts';
import {sha256,scanTree} from '../safety.ts';
const [root,pins,project,input,oldZip]=process.argv.slice(2);assert.ok(root&&pins&&project&&input);await mkdir(root,{mode:0o700});
const executables=JSON.parse(await readFile(pins,'utf8')).executables,workRoot=path.join(root,'work');
let server=await startServer({workRoot,executables,projects:[{id:'original',name:'Original',path:project}]});let closed=false;const results=[];
async function api(url,body,status=body?202:200){const r=await fetch(server.origin+url,{method:body?'POST':'GET',headers:{'X-Bugu-Token':server.token,...(body?{Origin:server.origin,'Content-Type':'application/json'}:{})},...(body?{body:JSON.stringify(body)}:{})});const v=await r.json();assert.equal(r.status,status,JSON.stringify(v));return v;}
async function poll(id,success=true){const deadline=Date.now()+620000;while(Date.now()<deadline){const op=await api(`/api/operations/${id}`);if(op.status!=='running'){if(success)assert.equal(op.status,'succeeded',JSON.stringify(op));return op;}await new Promise(r=>setTimeout(r,50));}throw Error('Operation deadline');}
async function operation(url,body){return poll((await api(url,body)).operationId);}
let wav=await readFile(input);const originalSeal=(await scanTree(project,20*1024*1024)).hash;
function frame(m){const json=Buffer.from(JSON.stringify(m)),head=Buffer.alloc(12);head.write('BUGUMED1');head.writeUInt32LE(json.length,8);return Buffer.concat([head,json,wav]);}
try{
 assert.equal((await api('/api/bootstrap')).capabilities.mediaUpdateV3,true);
 let s=(await operation('/api/sessions',{requestId:'open',projectId:'original'})).session;
 const layer=s.draft.states[0].layers[0],before=structuredClone(s),instanceId=(await api('/api/recovery')).instanceId;
 const m={schema:'bugu.sme.media-update-upload/v1',requestId:'media',name:'Updated copy',expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true,soundId:layer.sound_id,filename:'replacement.wav',bytes:wav.length,sha256:sha256(wav),license:'User owns this replacement recording'};
 async function upload(manifest,status=202,url=`/api/sessions/${s.id}/update-media`,headers={}){const bytes=frame(manifest);const r=await fetch(server.origin+url,{method:'POST',headers:{Origin:server.origin,'Content-Type':'application/octet-stream','X-Bugu-Token':server.token,'X-Bugu-Request-Id':manifest.requestId,'X-Bugu-Import-Name':encodeURIComponent(manifest.name),'X-Bugu-Instance-Id':instanceId,'X-Bugu-Archive-Bytes':String(bytes.length),'X-Bugu-Archive-Sha256':sha256(bytes),'X-Bugu-Media-Manifest':encodeURIComponent(JSON.stringify(manifest)),...headers},body:bytes});const value=await r.json();assert.equal(r.status,status,JSON.stringify(value));return value;}
 assert.equal((await upload({...m,requestId:'no-ack',acknowledged:false},409)).error.code,'media_update_acknowledgement');
 assert.equal((await upload({...m,requestId:'wrong-owner'},409,undefined,{'X-Bugu-Instance-Id':'other'})).error.code,'import_instance_mismatch');
 assert.equal((await upload({...m,requestId:'wrong-target',soundId:'missing'},409)).error.code,'invalid_media_target');
 const canonical=wav;wav=Buffer.from(canonical);wav.writeUInt32LE(44100,24);const bad={...m,requestId:'native-rejected',sha256:sha256(wav)};
 const rejected=await poll((await upload(bad)).operationId,false);assert.equal(rejected.status,'failed');assert.equal(rejected.publication,undefined);assert.equal(rejected.diagnostics.some(d=>d.code==='media_update_precheck_rejected'),true);assert.equal(rejected.session.projectId,s.projectId);assert.equal(rejected.session.revision,s.revision);assert.equal((await api('/api/recovery')).active,null);
 results.push({phase:'nonpublishing-precheck-rejection',operationId:rejected.id});wav=canonical;
 const id=(await upload(m)).operationId;assert.equal((await upload(m)).operationId,id);const op=await poll(id);s=op.session;results.push({phase:'update',operationId:id,session:s});
 assert.equal((await upload(m)).operationId,id);assert.equal((await upload(Object.fromEntries(Object.entries(m).reverse()))).operationId,id);
 assert.equal((await upload({...m,license:'changed'},409)).error.code,'request_id_conflict');
 assert.equal((await upload({...m,requestId:'stale'},409)).error.code,'stale_revision');
 assert.equal((await api(`/api/operations/${id}/cancel`,{},409)).error.code,'not_cancellable');
 const other=(await operation('/api/sessions',{requestId:'open-other',projectId:'original'})).session;assert.equal((await upload(m,409,`/api/sessions/${other.id}/update-media`)).error.code,'request_id_conflict');
 assert.equal(s.id,before.id);assert.equal(s.revision,before.revision+1);assert.notEqual(s.projectId,before.projectId);assert.equal(s.draft.generation,0);assert.equal(s.draft.can_undo,false);assert.equal(s.actionCount,0);assert.equal(s.artifact,null);assert.deepEqual(s.draft.states,before.draft.states);assert.equal((await scanTree(project,20*1024*1024)).hash,originalSeal);
 const output=path.join(workRoot,op.project.location);assert.equal(sha256(await readFile(path.join(output,layer.path))),sha256(wav));
 const ledger=JSON.parse(await readFile(path.join(output,'media-source-ledger.json'),'utf8'));assert.equal(ledger.sources.find(e=>e.sound===layer.sound_id).license,m.license);
 await server.close();closed=true;const catalog=await loadCatalog(workRoot);assert.equal(catalog.view.status,'available');assert.equal(catalog.candidates.get(s.id).project.id,s.projectId);
 const recoveredWork=path.join(root,'recovered-work');server=await startServer({workRoot:recoveredWork,executables,projects:[{id:'original',name:'Original',path:project}],recoverFrom:workRoot});closed=false;
 const restored=await operation('/api/recovery/restore',{candidateId:s.id,requestId:'restore-media'});assert.equal(restored.session.draft.draft_sha256,s.draft.draft_sha256);assert.equal(restored.session.actionCount,0);results.push({phase:'explicit-recovery',operationId:restored.id,session:restored.session});
 const restoredOriginal=await operation('/api/recovery/restore',{candidateId:other.id,requestId:'restore-original-after-rejection'});assert.equal(restoredOriginal.session.draft.draft_sha256,before.draft.draft_sha256);results.push({phase:'original-recovery-after-rejection',operationId:restoredOriginal.id});
 if(oldZip){
  const bytes=await readFile(oldZip),archiveSha256=sha256(bytes),freshInstance=(await api('/api/recovery')).instanceId;
  const response=await fetch(server.origin+'/api/projects/import',{method:'POST',headers:{Origin:server.origin,'Content-Type':'application/zip','X-Bugu-Token':server.token,'X-Bugu-Request-Id':'old-zip','X-Bugu-Import-Name':encodeURIComponent('Old ZIP compatibility'),'X-Bugu-Instance-Id':freshInstance,'X-Bugu-Archive-Bytes':String(bytes.length),'X-Bugu-Archive-Sha256':archiveSha256},body:bytes});const admitted=await response.json();assert.equal(response.status,202,JSON.stringify(admitted));const imported=await poll(admitted.operationId);assert.equal(imported.session.draft.schema,'bugu.sme.web-draft/v3');assert.equal(sha256(await readFile(oldZip)),archiveSha256);results.push({phase:'old-zip-import',operationId:imported.id,archiveSha256,archiveBytes:bytes.length,session:imported.session});
 }
 await server.close();closed=true;const recoveredCatalog=await loadCatalog(recoveredWork);assert.equal(recoveredCatalog.view.status,'available');
 await writeFile(path.join(root,'report.json'),JSON.stringify({status:'passed',mediaToolSha256:executables.mediaUpdateV3.sha256,projectToolSha256:executables.projectV3.sha256,results,recovery:catalog.view,recoveredRecovery:recoveredCatalog.view,originalSeal,output},null,2)+'\n');
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),stack:error.stack,results},null,2)+'\n');throw error;}finally{if(!closed)await server.close();}
