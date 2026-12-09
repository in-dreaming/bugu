/** Actual pinned native + HTTP constant-tempo checkpoint qualification.
 * node tempo-checkpoint-workflow.integration.mjs FRESH_ROOT PINS PROJECT128 PROJECT150 [OLD_BIN_DIRECTORY]
 * No mocks, compilation, source mutation, browser or device-audio claims.
 */
import assert from 'node:assert/strict';
import {readFile,writeFile,mkdir,readdir} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import path from 'node:path';
import {startServer} from '../server.ts';
const [root,pinsPath,project128,project150,oldBin]=process.argv.slice(2);const projects=[project128,project150];assert.ok(root&&pinsPath&&projects.every(Boolean));
await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(pinsPath,'utf8')).executables;
const hash=b=>createHash('sha256').update(b).digest('hex');
const json=async p=>JSON.parse(await readFile(p,'utf8'));
const persist=async(n,v)=>writeFile(path.join(root,n+'.json'),JSON.stringify(v,null,2)+'\n');
async function tree(dir){const files=[];async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const p=path.join(d,e.name);if(e.isDirectory())await walk(p);else{assert.ok(e.isFile());files.push([path.relative(dir,p),hash(await readFile(p))]);}}}await walk(dir);return files.sort((a,b)=>a[0].localeCompare(b[0]));}
for(const [role,pin] of Object.entries(pins)){const b=await readFile(pin.path);assert.equal(hash(b),pin.sha256,role);assert.equal(b.subarray(0,4).toString('hex'),'7f454c46',role+' must be a real native ELF');}
await persist('pins',{executables:pins});
const owners=[],results=[],frozen=[];
async function launch(name,projects=[],recoverFrom,executables=pins){const workRoot=path.join(root,name);const server=await startServer({workRoot,executables,projects,...(recoverFrom?{recoverFrom}:{})});const c={...server,workRoot,name};owners.push(c);return c;}
async function api(c,url,body,status=body===undefined?200:202){const r=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':c.token,...(body===undefined?{}:{Origin:c.origin,'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(15000)});const v=await r.json();assert.equal(r.status,status,JSON.stringify(v));return v;}
async function terminal(c,id,succeeds=true){for(let i=0;i<12000;i++){const r=await api(c,'/api/operations/'+id);if(r.status!=='running'&&r.receiptStatus!=='pending'){await persist(c.name+'-'+id,r);if(succeeds)assert.equal(r.status,'succeeded',JSON.stringify(r));return r;}await new Promise(r=>setTimeout(r,50));}throw Error('Operation timeout '+id);}
const op=async(c,u,b)=>terminal(c,(await api(c,u,b)).operationId);
const disk=(c,s)=>json(path.join(c.workRoot,'sessions',s.id+'.restart.json'));
const content=d=>Object.fromEntries(['draft_sha256','policy_sha256','states','edges','initial_state','route','author_layout','constant_tempo','constant_tempo_edit','constant_tempo_checkpoint'].map(k=>[k,d[k]]));
async function freeze(p){frozen.push({path:p,tree:await tree(p)});}
async function command(c,s,type,fields,id){return (await op(c,`/api/sessions/${s.id}/commands`,{requestId:id,expectedRevision:s.revision,action:{type,...fields,...(['undo','redo'].includes(type)?{}:{expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256})}})).session;}
async function save(c,s,id){const r=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:id,expectedRevision:s.revision,name:id});assert.equal(r.publication.registered,true);return r.session;}
async function checkpoint(c,s,label){
 const before=s,d=await disk(c,s),source=await tree(d.project.path),url=`/api/sessions/${s.id}/checkpoint`,body={requestId:label,name:label,expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true};
 const opsBefore=await readdir(path.join(c.workRoot,'operations'));assert.equal((await api(c,url,{...body,requestId:label+'-no-ack',acknowledged:false},409)).error.code,'checkpoint_acknowledgement');assert.deepEqual(await readdir(path.join(c.workRoot,'operations')),opsBefore);
 const accepted=await api(c,url,body);assert.equal((await api(c,url,body)).operationId,accepted.operationId);
 const r=await terminal(c,accepted.operationId);s=r.session;
 assert.equal(r.publication.registered,true);assert.equal(r.receiptStatus,'persisted');assert.equal(s.id,before.id);assert.notEqual(s.projectId,before.projectId);assert.deepEqual(content(s.draft),content(before.draft));
 assert.equal(s.actionCount,0);assert.equal(s.draft.generation,0);assert.equal(s.draft.document_revision,1);assert.equal(s.draft.saved_revision,1);assert.equal(s.draft.dirty,false);assert.equal(s.draft.can_undo,false);assert.equal(s.draft.can_redo,false);assert.equal(s.artifact,null);
 assert.deepEqual(await tree(d.project.path),source);const dir=path.join(c.workRoot,'operations',r.id),out=(await disk(c,s)).project.path;
 assert.deepEqual(await tree(path.join(dir,'input-project')),source);
 const retained=t=>t.filter(([f])=>!f.startsWith('.sme-v3-history/')&&!['project.toml','source-provenance-v3.json'].includes(f));assert.deepEqual(retained(await tree(out)),retained(source));
 assert.equal(hash(await readFile(path.join(out,'project.toml'))),before.draft.draft_sha256);
 const receipt=await json(path.join(dir,'checkpoint-receipt.json'));assert.equal(receipt.history_reset,true);assert.equal(receipt.original_modified,false);assert.equal(receipt.old_history_migrated,false);assert.equal(receipt.history_actions,0);assert.equal(receipt.plan_actions,d.plan.actions.length);
 const journal=await json(path.join(out,'.sme-v3-history/journal.json'));assert.deepEqual(journal.generations,[]);assert.equal(journal.origin_source_sha256,before.draft.draft_sha256);
 const count=(await readdir(path.join(c.workRoot,'operations'))).length;assert.equal((await api(c,url,body)).operationId,r.id);assert.equal((await readdir(path.join(c.workRoot,'operations'))).length,count);assert.equal((await api(c,url,{...body,name:'Conflict'},409)).error.code,'request_id_conflict');
 await freeze(d.project.path);await freeze(out);results.push({label,receipt,before:before.draft,after:s.draft,source:d.project.path,output:out,duplicateRetrySameOperation:true,retainedBytesUnchanged:true});await persist('checkpoints',results);return s;
}
try{
 for(let ix=0;ix<projects.length;ix++){
  const bpm=[128,150][ix],project=projects[ix];await freeze(project);let c=await launch('tempo-'+bpm,[{id:'original',name:'Tempo '+bpm,path:project}]);let s=(await op(c,'/api/sessions',{requestId:'open',projectId:'original'})).session;
  assert.ok(s.draft.constant_tempo);assert.deepEqual(s.draft.constant_tempo_checkpoint,{schema:'bugu.sme.constant-tempo-checkpoint/v1'});const tempo=s.draft.constant_tempo;
  s=await checkpoint(c,s,'tempo-'+bpm+'-clean');
  const state=s.draft.states[0],layer=state.layers[0];s=await command(c,s,'set-layer-gain',{stateId:state.id,segmentId:state.segment_id,layerId:layer.id,expectedGainDb:layer.gain_db,gainDb:-9},'saved-gain');s=await save(c,s,'saved-before-checkpoint');
  s=await command(c,s,'set-node-position',{stateId:state.id,x:123,y:456},'draft-layout');
  const edgeFrom=s.draft.states[0].id,edgeTo=s.draft.states[2].id;assert.ok(!s.draft.edges.some(e=>e.from===edgeFrom&&e.to===edgeTo));s=await command(c,s,'add-edge',{edgeId:'tempo-checkpoint-branch',fromId:edgeFrom,toId:edgeTo},'draft-structure');
  s=await command(c,s,'set-layer-gain',{stateId:state.id,segmentId:state.segment_id,layerId:layer.id,expectedGainDb:-9,gainDb:-12},'draft-gain');
  s=await command(c,s,'set-node-position',{stateId:state.id,x:999,y:999},'redo-tail');s=await command(c,s,'undo',{},'undo-tail');assert.equal(s.draft.can_redo,true);
  s=await checkpoint(c,s,'tempo-'+bpm+'-dirty');assert.deepEqual(s.draft.constant_tempo,tempo);
  s=await command(c,s,'set-node-position',{stateId:state.id,x:321,y:654},'continued-edit');s=await save(c,s,'continued-save');assert.equal(s.draft.generation,1);await freeze((await disk(c,s)).project.path);
  const prior=s,oldRoot=c.workRoot;await c.close();c.closed=true;c=await launch('tempo-'+bpm+'-recovered',[],oldRoot);const recovery=await api(c,'/api/recovery');assert.equal(recovery.diskRecovery.status,'available');const candidate=recovery.diskRecovery.candidates.find(x=>x.id===prior.id);assert.ok(candidate&&!candidate.blocked);s=(await op(c,'/api/recovery/restore',{requestId:'restore',candidateId:candidate.id})).session;assert.deepEqual(content(s.draft),content(prior.draft));assert.equal(s.artifact,null);
  const build=await op(c,`/api/sessions/${s.id}/build`,{requestId:'saved-build',expectedRevision:s.revision});s=build.session;assert.ok(s.artifact);
  const exported=await op(c,`/api/sessions/${s.id}/export`,{requestId:'export',expectedRevision:s.revision,artifactId:s.artifact.id,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});const e=exported.portableExport;const response=await fetch(c.origin+e.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(response.status,200);const bytes=Buffer.from(await response.arrayBuffer());assert.equal(hash(bytes),e.sha256);await writeFile(path.join(root,'tempo-'+bpm+'.zip'),bytes);
  const expected=content(s.draft);const importedOwner=await launch('tempo-'+bpm+'-import');const instanceId=(await api(importedOwner,'/api/recovery')).instanceId;
  const r=await fetch(importedOwner.origin+'/api/projects/import',{method:'POST',headers:{'X-Bugu-Token':importedOwner.token,Origin:importedOwner.origin,'Content-Type':'application/zip','X-Bugu-Request-Id':'import','X-Bugu-Import-Name':encodeURIComponent('Tempo checkpoint'),'X-Bugu-Archive-Sha256':hash(bytes),'X-Bugu-Archive-Bytes':String(bytes.length),'X-Bugu-Instance-Id':instanceId},body:bytes});const accepted=await r.json();assert.equal(r.status,202,JSON.stringify(accepted));const imported=await terminal(importedOwner,accepted.operationId);assert.deepEqual(content(imported.session.draft),expected);assert.equal(imported.session.draft.generation,1);
  await persist('tempo-'+bpm+'-lifecycle',{recovery:recovery.diskRecovery,build:build.id,export:e,import:imported.id,continuedSaveGeneration:1,timingAndCapabilitiesPreserved:true});
 }
 if(oldBin){
  const oldPins={...pins};for(const [role,file] of [['projectV3','sme-author-graph-project-v3'],['checkpointV3','sme-graph-checkpoint-v3']]){const p=path.join(oldBin,file);oldPins[role]={path:p,sha256:hash(await readFile(p))};}
  const negatives=[];
  for(const mixed of [false,true]){const executables=mixed?{...pins,checkpointV3:oldPins.checkpointV3}:oldPins;const c=await launch(mixed?'mixed-pins':'old-pins',[{id:'original',name:'Original',path:projects[0]}],undefined,executables);const s=(await op(c,'/api/sessions',{requestId:'open',projectId:'original'})).session;const catalog=(await api(c,'/api/bootstrap')).projects,before=await tree(projects[0]),ops=await readdir(path.join(c.workRoot,'operations'));const body={requestId:'reject-checkpoint',name:'Must fail',expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true};
   if(!mixed){assert.equal(s.draft.constant_tempo_checkpoint,undefined);assert.equal((await api(c,`/api/sessions/${s.id}/checkpoint`,body,409)).error.code,'checkpoint_unavailable');assert.deepEqual(await readdir(path.join(c.workRoot,'operations')),ops);}
   else{assert.ok(s.draft.constant_tempo_checkpoint);const accepted=await api(c,`/api/sessions/${s.id}/checkpoint`,body);const failed=await terminal(c,accepted.operationId,false);assert.equal(failed.status,'failed');assert.notEqual(failed.publication?.registered,true);assert.deepEqual(content(failed.session.draft),content(s.draft));}
   assert.deepEqual((await api(c,'/api/bootstrap')).projects,catalog);assert.deepEqual(await tree(projects[0]),before);negatives.push({mode:mixed?'new-reader-old-checkpoint':'old-reader-old-checkpoint',rejected:true,unchangedCatalogAndSource:true});
  }await persist('old-and-mixed-pin-rejections',negatives);
 }
 for(const f of frozen)assert.deepEqual(await tree(f.path),f.tree,'Source or retained published tree mutated: '+f.path);
 for(const [role,pin] of Object.entries(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256,role);
 await persist('report',{status:'passed',checkpoints:results.length,bpms:[128,150],savedAndCurrentDraft:true,explicitAcknowledgement:true,duplicateRetry:true,immutableSourcesAndRetainedBytes:true,cleanHistoryReset:true,continuedEditSaveRecoveryBuildExportImport:true,limitations:['No browser or device audio qualification','No independent PCM oracle in this harness']});console.log('PASS: constant-tempo checkpoint HTTP/native, continuation, recovery, export/import (128/150 BPM).');
}catch(e){await persist('failure',{error:String(e),stack:e.stack,completedCheckpoints:results.length});throw e;}finally{for(const c of owners)if(!c.closed){await c.close();c.closed=true;}await persist('cleanup',{allServersClosed:true,count:owners.length});}
