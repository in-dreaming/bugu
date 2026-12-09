/** Protocol/receipt/restart simulations only. No native execution or audio evidence. */
import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import {mkdir,writeFile,readFile,realpath,readdir,rename,symlink} from 'node:fs/promises';
import {parseCreateRequest,graphCreatePolicy,nativeInitPlanHash,validateRecipeStageReceipt,validateGraphInitReceipt,validateFreshGraphDraft,createStagePublication,createStageRecord,parseCreateStagePublication,parseCreateStageRecord,CREATE_STAGE_INTENT,CREATE_STAGE_RECEIPT,GRAPH_CREATE_RESERVATION} from '../graph_creation.ts';
import {parseSupportedV3Policy,initialV3Plan} from '../graph_v3.ts';
import {LIMITS} from '../contracts.ts';
import {startServer} from '../server.ts';
import {loadCatalog,verifyCatalog,RESTART_SCHEMA} from '../restart.ts';
import {recoverySnapshot} from '../recovery.ts';
import {sha256} from '../safety.ts';
import {fixtureDirectory,apiError} from './test-helpers.mjs';
const h=x=>x.repeat(64),source=h('1'),policy=h('2'),authority=h('3');
const opId='11111111-1111-4111-8111-111111111111',stageId='22222222-2222-4222-8222-222222222222',finalId='33333333-3333-4333-8333-333333333333',instanceId='44444444-4444-4444-8444-444444444444';
const body={requestId:'request-one',recipeId:'registered-recipe',name:'Created project'};
function initReceipt(){return {schema:'bugu.sme.edit-project-result/v3',original_modified:false,draft_saved:true,project_published:true,before_project_sha256:source,after_project_sha256:source,policy_sha256:policy,plan_sha256:nativeInitPlanHash(source,policy,authority),final_revision:1,generation:0};}
function recipeReceipt(){return {schema:'bugu.sme.create-scene-result/v1',scope:'ordinary_project_not_runtime_qualified',source_count:16,source_bytes:1024,recipe_sha256:h('4'),project_sha256:source,spec_sha256:h('5'),script_sha256:h('6')};}
function cleanDraft(cue=false){return {schema:'bugu.sme.web-draft/v3',base_project_sha256:source,draft_sha256:source,policy_sha256:policy,document_revision:1,saved_revision:1,generation:0,dirty:false,source_dirty:false,history_dirty:false,can_undo:false,can_redo:false,...(cue?{cue_timing:{}}:{})};}

test('explicit creation protocol preserves omitted/recipe default and admits only named profiles',()=>{
 for(const profile of [undefined,'recipe','graph-v3','graph-cue-v3']){const request=profile===undefined?body:{...body,profile};const p=parseCreateRequest(request);assert.equal(p.profile,profile??'recipe');assert.deepEqual(p.body,request);}
 for(const profile of [null,false,true,0,1,{},[],undefined,'v3','graph','graph-v2','GRAPH-V3','graph-v3 ','../policy'])assert.throws(()=>parseCreateRequest({...body,profile}),apiError('invalid_create_profile'));
 for(const field of ['path','policy','policyPath','argv','output','projectId','expectedRevision'])assert.throws(()=>parseCreateRequest({...body,[field]:'forbidden'}),apiError('invalid_fields'));
 for(const field of Object.keys(body)){const bad={...body};delete bad[field];assert.throws(()=>parseCreateRequest(bad));}
});
test('generated graph policy has exactly four immutable supported strings and a bounded reservation',()=>{
 for(const [profile,cue] of [['graph-v3',false],['graph-cue-v3',true]]){const text=graphCreatePolicy(profile);assert.equal(parseSupportedV3Policy(text),cue);assert.equal(Object.keys(JSON.parse(text)).length,4);assert.equal(graphCreatePolicy(profile),text);}
 assert.throws(()=>graphCreatePolicy('recipe'));assert.equal(GRAPH_CREATE_RESERVATION,96*1024*1024);assert.ok(GRAPH_CREATE_RESERVATION>=4*20*1024*1024+LIMITS.logBytes);assert.ok(GRAPH_CREATE_RESERVATION<LIMITS.workBytes);
});
test('recipe stage receipt binds all captured hashes and exact ordinary creation scope',()=>{
 const expected={recipe:h('4'),project:source,spec:h('5'),script:h('6')};validateRecipeStageReceipt(recipeReceipt(),expected);
 const arrays=recipeReceipt();for(const key of ['recipe','project','spec','script'])arrays[`${key}_sha256`]=Array.from(expected[key],c=>c.charCodeAt(0));validateRecipeStageReceipt(arrays,expected);
 for(const [key,value] of [['schema','other'],['scope','runtime_qualified'],['source_count',15],['source_bytes',0],['source_bytes',16*1024*1024+1],['source_bytes','1024'],['recipe_sha256',h('a')],['project_sha256',h('b')],['spec_sha256',h('c')],['script_sha256',h('d')],['extra',true]])assert.throws(()=>validateRecipeStageReceipt({...recipeReceipt(),[key]:value},expected));
});
test('native init receipt verifies complete generation-zero state and independent canonical plan hash',()=>{
 validateGraphInitReceipt(initReceipt(),source,policy,authority);
 assert.equal(nativeInitPlanHash(source,policy,authority),sha256(JSON.stringify(initialV3Plan(source,policy,authority,1))));
 assert.notEqual(nativeInitPlanHash(source,policy,authority),sha256(JSON.stringify(initialV3Plan(source,policy,authority,1))+'\n'));
 const arrays=initReceipt();for(const key of ['before_project_sha256','after_project_sha256','policy_sha256','plan_sha256'])arrays[key]=Array.from(arrays[key],c=>c.charCodeAt(0));validateGraphInitReceipt(arrays,source,policy,authority);
 for(const [key,value] of [['schema','bugu.sme.fixed-sidechain-edit-project-result/v1'],['original_modified',true],['draft_saved',false],['project_published',false],['before_project_sha256',h('0')],['after_project_sha256',h('0')],['policy_sha256',h('0')],['plan_sha256',h('0')],['plan_sha256',sha256(JSON.stringify(initialV3Plan(source,policy,authority,1))+'\n')],['generation',1],['generation','0'],['final_revision',2],['runtime_qualified',false]])assert.throws(()=>validateGraphInitReceipt({...initReceipt(),[key]:value},source,policy,authority));
 for(const key of Object.keys(initReceipt())){const bad=initReceipt();delete bad[key];assert.throws(()=>validateGraphInitReceipt(bad,source,policy,authority));}
});
test('fresh graph reopening requires exact chosen Cue presence and clean initial history',()=>{
 validateFreshGraphDraft(cleanDraft(),'graph-v3',source,policy);validateFreshGraphDraft(cleanDraft(true),'graph-cue-v3',source,policy);
 assert.throws(()=>validateFreshGraphDraft(cleanDraft(true),'graph-v3',source,policy));assert.throws(()=>validateFreshGraphDraft(cleanDraft(),'graph-cue-v3',source,policy));
 for(const [key,value] of [['schema','bugu.sme.web-draft/v2'],['base_project_sha256',h('0')],['draft_sha256',h('0')],['policy_sha256',h('0')],['document_revision',2],['saved_revision',2],['generation',1],['dirty',true],['source_dirty',true],['history_dirty',true],['can_undo',true],['can_redo',true],['stinger_overlay',{}],['fixed_sidechain',{}]])assert.throws(()=>validateFreshGraphDraft({...cleanDraft(),[key]:value},'graph-v3',source,policy));
});
test('stage markers have independent identity and fixed operation-relative paths',()=>{
 const stage=createStagePublication(opId,stageId);assert.deepEqual(parseCreateStagePublication(stage,opId),stage);
 for(const key of ['outputRelativePath','intentRelativePath','receiptRelativePath'])assert.throws(()=>parseCreateStagePublication({...stage,[key]:'../elsewhere'},opId));
 const intent=createStageRecord(opId,stage,null),receipt=createStageRecord(opId,stage,recipeReceipt());assert.equal(intent.status,'unknown');assert.equal(receipt.status,'observed');parseCreateStageRecord(intent,opId,stage,true);parseCreateStageRecord(receipt,opId,stage,false);
 for(const [key,value] of [['operationId',finalId],['outputId',finalId],['outputRelativePath','operations/other'],['status','unknown'],['extra',true]])assert.throws(()=>parseCreateStageRecord({...receipt,[key]:value},opId,stage,false));
 assert.throws(()=>parseCreateStageRecord(intent,opId,stage,false));assert.throws(()=>parseCreateStageRecord(receipt,opId,stage,true));
 const malformed=createStageRecord(opId,stage,{schema:'other'});assert.equal(malformed.status,'unknown');assert.deepEqual(malformed.receipt,{schema:'other'});
});

test('HTTP capability requires project pin only; malformed or unavailable profiles never reserve work',async()=>{
 const exe=await realpath(process.execPath),pin={path:exe,sha256:sha256(await readFile(exe))};
 for(const extra of [{},{runtimeV3:pin},{projectV3:pin},{projectV3:pin,runtimeV3:pin}]){
  const root=await fixtureDirectory('graph-create-http-simulation'),workRoot=path.join(root,'work'),recipeRoot=path.join(root,'recipe');await mkdir(recipeRoot);await writeFile(path.join(recipeRoot,'recipe.json'),'{}');
  const server=await startServer({workRoot,executables:{author:pin,preview:pin,runtime:pin,...extra},projects:[],recipes:[{id:body.recipeId,name:'Simulation recipe',path:path.join(recipeRoot,'recipe.json')}]});
  try{
   const headers={'X-Bugu-Token':server.token,'Origin':server.origin,'Content-Type':'application/json'};
   const boot=await(await fetch(server.origin+'/api/bootstrap',{headers})).json();assert.equal(boot.capabilities.graphCreateV3,Boolean(extra.projectV3));assert.equal(boot.capabilities.graphBuildV3,Boolean(extra.projectV3&&extra.runtimeV3));
   for(const profile of [null,'other',{},1]){const response=await fetch(server.origin+'/api/projects/create',{method:'POST',headers,body:JSON.stringify({...body,profile})});assert.equal(response.status,400);}
   if(!extra.projectV3)for(const profile of ['graph-v3','graph-cue-v3']){const response=await fetch(server.origin+'/api/projects/create',{method:'POST',headers,body:JSON.stringify({...body,profile})});assert.equal(response.status,409);}
   assert.deepEqual(await readdir(path.join(workRoot,'operations')),[]);
  }finally{await server.close();}
 }
});

async function catalogFixture({status='failed',stageStatus='observed',marker=true,intent=true,receipt=true,envelope=true}={}){
 const root=await fixtureDirectory('graph-create-catalog-simulation');await mkdir(path.join(root,'sessions'));await mkdir(path.join(root,'operations'));const dir=path.join(root,'operations',opId);await mkdir(dir);
 await writeFile(path.join(root,'owner.json'),JSON.stringify({recoverySchema:RESTART_SCHEMA,instanceId,pid:process.pid}));await writeFile(path.join(root,'shutdown.json'),JSON.stringify({schema:RESTART_SCHEMA,instanceId,clean:true}));
 const stage={...createStagePublication(opId,stageId),status:stageStatus};const publication={status:status==='succeeded'?'observed':'unknown',purpose:'create',outputId:finalId,receiptId:opId,outputRelativePath:`operations/${opId}/created-project`,receiptRelativePath:`operations/${opId}/publication.json`,registered:status==='succeeded',beforeSha256:source,afterSha256:source,planSha256:nativeInitPlanHash(source,policy,authority),staging:stage};
 const operation={id:opId,kind:'create',status,phase:status,receiptStatus:'persisted',...(envelope?{publication}:{}),...(status==='succeeded'?{session:{id:instanceId,revision:1,draft:{...cleanDraft(),authority_sha256:authority}}}:{}),diagnostics:[]};
 await writeFile(path.join(dir,'operation.json'),JSON.stringify(operation));if(marker)await writeFile(path.join(dir,'publication.json'),JSON.stringify({...publication,receipt:status==='succeeded'?initReceipt():null}));
 if(intent)await writeFile(path.join(dir,CREATE_STAGE_INTENT),JSON.stringify(createStageRecord(opId,stage,null)));if(receipt)await writeFile(path.join(dir,CREATE_STAGE_RECEIPT),JSON.stringify(createStageRecord(opId,stage,recipeReceipt())));
 return {root,dir,stage,publication,operation};
}
test('retained stage and final unknown are independently discovered; successful stages are not warnings',async()=>{
 const failed=await catalogFixture();let c=await loadCatalog(failed.root);assert.deepEqual(c.view.issues.map(i=>i.code).sort(),['prior_create_stage_retained','prior_publication_unknown']);
 const success=await catalogFixture({status:'succeeded'});c=await loadCatalog(success.root);assert.deepEqual(c.view.issues,[]);await verifyCatalog(c);
 const warnings=recoverySnapshot([], [failed.operation],instanceId).warnings;assert.equal(warnings.length,2);assert.equal(warnings[0].outputRelativePath,failed.stage.outputRelativePath);assert.deepEqual(warnings[0].reasons,['publication_retained']);assert.equal(warnings[1].outputRelativePath,failed.publication.outputRelativePath);
 assert.deepEqual(recoverySnapshot([], [success.operation],instanceId).warnings,[]);
});
test('crash windows retain unknown stage and discover marker-only or file-only stage references',async()=>{
 for(const opts of [{status:'running',stageStatus:'unknown',intent:false,receipt:false},{status:'running',stageStatus:'unknown',receipt:false},{status:'running',envelope:false},{status:'running',envelope:false,marker:false}]){
  const f=await catalogFixture(opts),c=await loadCatalog(f.root);assert.equal(c.view.status,'blocked');assert.ok(c.view.issues.some(i=>i.code==='prior_operation_unresolved'));assert.ok(c.view.issues.some(i=>i.code.startsWith('prior_create_stage_')));
 }
});
test('success cannot lose intent, receipt, stage identity, path binding or complete observation',async()=>{
 for(const opts of [{intent:false},{receipt:false},{stageStatus:'unknown'},{envelope:false},{marker:false}]){const f=await catalogFixture({status:'succeeded',...opts});await assert.rejects(loadCatalog(f.root));}
 for(const [key,value] of [['outputId',finalId],['operationId',instanceId],['outputRelativePath','../source'],['status','unknown']]){const f=await catalogFixture({status:'succeeded'}),file=path.join(f.dir,CREATE_STAGE_RECEIPT),r=JSON.parse(await readFile(file));r[key]=value;await writeFile(file,JSON.stringify(r));await assert.rejects(loadCatalog(f.root));}
 const f=await catalogFixture({status:'succeeded'}),file=path.join(f.dir,'publication.json'),p=JSON.parse(await readFile(file));p.outputId=stageId;await writeFile(file,JSON.stringify(p));await assert.rejects(loadCatalog(f.root));
});
test('catalog fingerprint captures stage byte changes, removals and late receipt appearance',async()=>{
 const changed=await catalogFixture(),c=await loadCatalog(changed.root);await writeFile(path.join(changed.dir,CREATE_STAGE_RECEIPT),'changed');await assert.rejects(verifyCatalog(c),apiError('recovery_changed'));
 const missing=await catalogFixture(),m=await loadCatalog(missing.root);await rename(path.join(missing.dir,CREATE_STAGE_INTENT),path.join(missing.dir,'retained-intent-backup.json'));await assert.rejects(verifyCatalog(m),apiError('recovery_changed'));
 const late=await catalogFixture({stageStatus:'unknown',receipt:false}),l=await loadCatalog(late.root);await writeFile(path.join(late.dir,CREATE_STAGE_RECEIPT),JSON.stringify(createStageRecord(opId,late.stage,recipeReceipt())));await assert.rejects(verifyCatalog(l),apiError('recovery_changed'));
});
test('imported stage integrity blocker remains blocked in subsequent generations',async()=>{
 const f=await catalogFixture();await writeFile(path.join(f.root,'imported-recovery.json'),JSON.stringify({schema:RESTART_SCHEMA,issues:[{code:'invalid_create_stage',operationId:opId}]}));assert.equal((await loadCatalog(f.root)).view.status,'blocked');
});

test('unreadable or oversized staged evidence retains a sticky stage-specific error',async()=>{
 for(const oversized of [false,true]){const f=await catalogFixture({status:'succeeded'}),file=path.join(f.dir,CREATE_STAGE_RECEIPT);await rename(file,file+'.backup');if(oversized)await writeFile(file,'x'.repeat(128*1024+1));else await symlink(file+'.backup',file);await assert.rejects(loadCatalog(f.root),apiError('invalid_create_stage'));}
});
test('distinct final publication IDs cannot hide behind the same stage identity',async()=>{
 const f=await catalogFixture({status:'succeeded'}),file=path.join(f.dir,'publication.json'),p=JSON.parse(await readFile(file));p.outputId=instanceId;await writeFile(file,JSON.stringify(p));await assert.rejects(loadCatalog(f.root),apiError('invalid_create_stage'));
});

test('successful source summary binds complete native stage receipt before discovery',async()=>{
 for(const change of [r=>r.receipt.project_sha256=h('f'),r=>r.receipt.recipe_sha256='bad',r=>r.receipt.scope='runtime_qualified',r=>r.receipt.source_count=12,r=>delete r.receipt.spec_sha256]){const f=await catalogFixture({status:'succeeded'}),file=path.join(f.dir,CREATE_STAGE_RECEIPT),r=JSON.parse(await readFile(file));change(r);await writeFile(file,JSON.stringify(r));await assert.rejects(loadCatalog(f.root),apiError('invalid_create_stage'));}
 for(const key of ['beforeSha256','afterSha256']){const f=await catalogFixture({status:'succeeded'}),file=path.join(f.dir,'publication.json'),r=JSON.parse(await readFile(file));r[key]=h('f');await writeFile(file,JSON.stringify(r));await assert.rejects(loadCatalog(f.root),apiError('invalid_create_stage'));}
});

test('successful recovery binds the raw final init receipt and mirrored plan to the created session',async()=>{
 for(const [key,value] of [['before_project_sha256',h('f')],['after_project_sha256',h('f')],['policy_sha256',h('f')],['plan_sha256',h('f')],['generation',1],['final_revision',2],['original_modified',true],['draft_saved',false],['project_published',false],['scope','extra']]){const f=await catalogFixture({status:'succeeded'}),file=path.join(f.dir,'publication.json'),p=JSON.parse(await readFile(file));p.receipt[key]=value;await writeFile(file,JSON.stringify(p));await assert.rejects(loadCatalog(f.root),apiError('invalid_create_stage'));}
 const mismatch=await catalogFixture({status:'succeeded'}),file=path.join(mismatch.dir,'operation.json'),op=JSON.parse(await readFile(file));op.publication.planSha256=h('f');await writeFile(file,JSON.stringify(op));await assert.rejects(loadCatalog(mismatch.root),apiError('invalid_create_stage'));
 const absent=await catalogFixture({status:'succeeded'}),opfile=path.join(absent.dir,'operation.json'),missing=JSON.parse(await readFile(opfile));delete missing.session;await writeFile(opfile,JSON.stringify(missing));await assert.rejects(loadCatalog(absent.root),apiError('invalid_create_stage'));
});
test('successful V3 create cannot silently downgrade recovery when all staging references disappear',async()=>{
 const f=await catalogFixture({status:'succeeded'});for(const file of ['operation.json','publication.json']){const p=path.join(f.dir,file),raw=JSON.parse(await readFile(p));delete (file==='operation.json'?raw.publication:raw).staging;await writeFile(p,JSON.stringify(raw));}
 for(const file of [CREATE_STAGE_INTENT,CREATE_STAGE_RECEIPT])await rename(path.join(f.dir,file),path.join(f.dir,file+'.retained'));
 await assert.rejects(loadCatalog(f.root),apiError('invalid_create_stage'));
});

// Synthetic receipt boundary, not native media evidence.
test('uploaded-source creation binds native aggregate bytes before graph initialization',()=>{
 const expected={recipe:h('4'),project:source,spec:h('5'),script:h('6'),sourceBytes:1024};
 validateRecipeStageReceipt(recipeReceipt(),expected);
 for(const source_bytes of [1023,1025])assert.throws(()=>validateRecipeStageReceipt({...recipeReceipt(),source_bytes},expected),apiError('create_receipt_mismatch'));
});
