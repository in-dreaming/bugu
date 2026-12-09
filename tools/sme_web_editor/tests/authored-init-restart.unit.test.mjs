/** Synthetic crash-evidence checks; no native author or runtime execution. */
import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import {mkdir,writeFile} from 'node:fs/promises';
import {fixtureDirectory} from './test-helpers.mjs';
import {loadCatalog,RESTART_SCHEMA} from '../restart.ts';
const iid='11111111-1111-1111-1111-111111111111',oid='33333333-3333-3333-3333-333333333333';
const save=(p,v)=>writeFile(p,JSON.stringify(v));
async function base(){const root=await fixtureDirectory('authored-init-restart');await mkdir(path.join(root,'sessions'));await mkdir(path.join(root,'operations'));await save(path.join(root,'owner.json'),{recoverySchema:RESTART_SCHEMA,instanceId:iid,pid:process.pid});await save(path.join(root,'shutdown.json'),{schema:RESTART_SCHEMA,instanceId:iid,clean:true});await mkdir(path.join(root,'operations',oid));return root;}
test('unfinished authored init retains and blocks rather than resuming publication',async()=>{
 const root=await base();await save(path.join(root,'operations',oid,'operation.json'),{id:oid,kind:'authored-init',status:'failed',receiptStatus:'persisted',sessionId:null,publication:{purpose:'authored-init',status:'unknown',receiptId:oid}});
 const c=await loadCatalog(root);assert.equal(c.view.status,'blocked');assert.ok(c.view.issues.some(x=>x.code==='prior_authored_init_unregistered'));assert.equal(c.candidates.size,0);
});
test('published authored output cannot hide by changing operation kind or losing its registration',async()=>{
 for(const kind of ['open','authored-init']){const root=await base();await mkdir(path.join(root,'operations',oid,'authored-project'));await save(path.join(root,'operations',oid,'operation.json'),{id:oid,kind,status:'succeeded',receiptStatus:'persisted',sessionId:null});await assert.rejects(loadCatalog(root),e=>e.code==='invalid_authored_init_publication');}
});
test('imported unresolved authored init stays blocked after another restart',async()=>{
 const root=await base();await save(path.join(root,'operations',oid,'operation.json'),{id:oid,kind:'open',status:'failed',receiptStatus:'persisted',sessionId:null});await save(path.join(root,'imported-recovery.json'),{schema:RESTART_SCHEMA,issues:[{code:'prior_authored_init_unregistered',operationId:oid}]});assert.equal((await loadCatalog(root)).view.status,'blocked');
});

async function registered(){
 const {sha256,scanTree}=await import('../safety.ts'),{initialV3Plan}=await import('../graph_v3.ts');
 const root=await base(),dir=path.join(root,'operations',oid),input=path.join(dir,'input-project'),output=path.join(dir,'authored-project');await mkdir(input);await mkdir(output);
 const source='synthetic source',policy=JSON.stringify({schema:'bugu.sme.authored-scene-policy/v1',max_regions:8,max_source_frames:384000}),authority='synthetic authority';
 for(const folder of [input,output]){await writeFile(path.join(folder,'project.toml'),source);await writeFile(path.join(folder,'policy.json'),policy);await writeFile(path.join(folder,'media.wav'),'synthetic retained bytes');}
 await writeFile(path.join(output,'author-spec.json'),policy);await writeFile(path.join(output,'source-provenance-v3.json'),authority);
 const sourceHash=sha256(source),policyHash=sha256(policy),planHash=sha256(JSON.stringify(initialV3Plan(sourceHash,policyHash,sha256(authority),1))),seal=(await scanTree(input,32*1024*1024)).hash,prefix=`operations/${oid}/`,sid='22222222-2222-2222-2222-222222222222';
 const receipt={schema:'bugu.sme.authored-scene-edit-project-result/v1',original_modified:false,draft_saved:true,compile_validation:'authored_scene_inner',runtime_qualified:false,project_published:true,before_project_sha256:sourceHash,after_project_sha256:sourceHash,policy_sha256:policyHash,plan_sha256:planHash,final_revision:1,generation:0};
 const request={requestId:'44444444-4444-4444-4444-444444444444',instanceId:iid,expectedProjectSha256:sourceHash,expectedPolicySha256:policyHash,policyPath:'policy.json',name:'Synthetic registered copy',acknowledgeNewHistory:true};
 await save(path.join(dir,'authored-init-intent.json'),{schema:'bugu.sme.web-authored-init-intent/v1',operationId:oid,instanceId:iid,request,source:{id:'raw',path:input,seal},capturedSeal:seal,toolSha256:'a'.repeat(64)});await save(path.join(dir,'authored-init-receipt.json'),receipt);await save(path.join(dir,'authored-init.stdout.log'),receipt);
 const publication={purpose:'authored-init',status:'observed',registered:true,outputId:'55555555-5555-5555-5555-555555555555',receiptId:oid,outputRelativePath:prefix+'authored-project',receiptRelativePath:prefix+'publication.json',beforeSha256:sourceHash,afterSha256:sourceHash,planSha256:planHash};
 const draft={schema:'bugu.sme.web-draft/v3',authored_timing_edit:{schema:'bugu.sme.authored-timing-edit/v1'},authored_timing:{synthetic:true},document_revision:1,generation:0,dirty:false,can_undo:false,can_redo:false,base_project_sha256:sourceHash,draft_sha256:sourceHash,policy_sha256:policyHash};
 const op={id:oid,kind:'authored-init',status:'succeeded',receiptStatus:'persisted',sessionId:sid,publication,project:{id:'copy',location:prefix+'authored-project',derived:true},session:{id:sid,revision:1,actionCount:0,artifact:null,projectId:'copy',projectLocation:prefix+'authored-project',draft}};
 await save(path.join(dir,'publication.json'),{...publication,registered:false,receipt});await save(path.join(dir,'operation.json'),op);await save(path.join(dir,'authored-init-registration.json'),{schema:'bugu.sme.web-authored-init-registration/v1',operationId:oid,instanceId:iid,terminalReceiptSha256:sha256(JSON.stringify(op))});return {root,dir,output};
}
test('authored terminal metadata seal accepts real registered ordering; missing seal or changed retained bytes reject',async()=>{
 const x=await registered();const c=await loadCatalog(x.root);assert.equal(c.view.status,'available');assert.equal(c.candidates.size,0,'No synthetic native session is installed by this metadata test');
 await writeFile(path.join(x.output,'media.wav'),'changed');await assert.rejects(loadCatalog(x.root),e=>e.code==='invalid_authored_init_publication');
 const y=await registered();await writeFile(path.join(y.dir,'authored-init-registration.json'),'{}');await assert.rejects(loadCatalog(y.root),e=>e.code==='invalid_authored_init_publication');
});
