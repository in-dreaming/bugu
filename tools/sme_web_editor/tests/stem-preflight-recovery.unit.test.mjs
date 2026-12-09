import {constantTempoFacts} from '../constant_tempo.ts';
/** Synthetic receipt/restart fixtures only. These checks do not execute native
 * validation, decode media, qualify audio, publish projects, or resume jobs. */
import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import {mkdir,writeFile,readFile,unlink,rename,symlink} from 'node:fs/promises';
import {loadCatalog,verifyCatalog,RESTART_SCHEMA} from '../restart.ts';
import {parseStemUpload,captureStemUpload} from '../stem_upload.ts';
import {STEM_CHECK_RECEIPT,rejectedStemCheck} from '../stem_preflight.ts';
import {createStagePublication,createStageRecord,graphCreatePolicy,nativeInitPlanHash,CREATE_STAGE_INTENT,CREATE_STAGE_RECEIPT} from '../graph_creation.ts';
import {initialV3Plan} from '../graph_v3.ts';
import {scanTree,sha256} from '../safety.ts';
import {fixtureDirectory,apiError} from './test-helpers.mjs';
const instance='11111111-1111-4111-8111-111111111111',operation='22222222-2222-4222-8222-222222222222',stageId='33333333-3333-4333-8333-333333333333',output='44444444-4444-4444-8444-444444444444',session='55555555-5555-4555-8555-555555555555';
const hash=c=>c.repeat(64),source=hash('a'),authority=hash('b'),tool=hash('9'),intentFile='stem-upload-intent.json';
function uploadBody(profile,bpm){
 // Synthetic RIFF envelope, not native-qualified audio. Native receipts below
 // are deliberate fixtures used only to exercise recovery binding checks.
 const wav=Buffer.alloc(12);wav.write('RIFF');wav.writeUInt32LE(4,4);wav.write('WAVE',8);
 const manifest={schema:bpm===undefined?'bugu.sme.stem-upload/v1':'bugu.sme.stem-upload/constant-tempo-v1',profile,...(bpm===undefined?{}:{bpm}),scenes:Array.from({length:4},(_,i)=>({name:`Scene${i}`,stems:Array.from({length:4},(_,j)=>({name:`Stem${j}`,filename:`Original-${i}-${j}.wav`,license:'Synthetic unit fixture only',bytes:wav.length,sha256:sha256(wav)}))}))};
 const text=Buffer.from(JSON.stringify(manifest,null,2)+'\n'),header=Buffer.alloc(12);header.write('BUGUSTM1');header.writeUInt32LE(text.length,8);return Buffer.concat([header,text,...Array(16).fill(wav)]);
}
async function fixture({profile='graph-v3',kind='check-stems',rejected=false,durable=true,bpm}={}){
 const root=await fixtureDirectory('stem-preflight-recovery-simulation'),dir=path.join(root,'operations',operation),input=path.join(dir,'input-recipe');
 await mkdir(path.join(root,'sessions'));await mkdir(dir,{recursive:true});
 const write=(name,value)=>writeFile(path.join(dir,name),JSON.stringify(value)+'\n');
 const owner={recoverySchema:RESTART_SCHEMA,instanceId:instance,pid:process.pid,stemCheckToolSha256:tool};
 await writeFile(path.join(root,'owner.json'),JSON.stringify(owner));await writeFile(path.join(root,'shutdown.json'),JSON.stringify({schema:RESTART_SCHEMA,instanceId:instance,clean:true}));
 const body=uploadBody(profile,bpm),parsed=parseStemUpload(body);await writeFile(path.join(dir,'stem-input.bin'),body);await captureStemUpload(parsed,input);
 const intent={schema:'bugu.sme.stem-upload-intent/v2',operationId:operation,requestId:'check-request',name:'Uploaded stems',instanceId:instance,archiveSha256:sha256(body),archiveBytes:body.length,manifestSha256:sha256(await readFile(path.join(input,'stem-upload-manifest.json'))),recipeSha256:sha256(await readFile(path.join(input,'recipe.json'))),inputTreeSha256:(await scanTree(input,20*1024*1024)).hash};
 const native={schema:bpm===undefined?'bugu.sme.stem-preflight/v1':'bugu.sme.stem-preflight/constant-tempo-v1',scope:bpm===undefined?'fixed_scene_inputs_not_published':'constant_tempo_inputs_not_published',...(bpm===undefined?{}:{constant_tempo:constantTempoFacts(bpm)}),published:false,runtime_executed:false,recipe_sha256:intent.recipeSha256,project_sha256:source,spec_sha256:hash('c'),script_sha256:hash('d'),source_count:16,source_bytes:parsed.sourceBytes,sources:parsed.sources.map((s,i)=>({scene_index:Math.floor(i/4),stem_index:i%4,scene:s.scene,stem:s.stem,sound:`sound-${i}-${s.stem}`,original_path:s.path,path:`audio/stem-${i}-${s.stem}.wav`,bytes:s.bytes,sha256:s.sha256,sample_rate_hz:48000,channels:1,source_frames:parsed.recipe.timing.loop_end}))};
 const rejection={schema_version:1,command:'check-scene',success:false,outputs:[],diagnostics:[{code:'scene.StemPreflightRejected',severity:'error',args:{operation:'open',reason:'InvalidAudio',field:'scenes[0].stems[0].path',publication:{payload_published:false,container_retained:false,container_location:'none',payload_cleanup:'not_needed'}}}]};
 const result=rejected?rejectedStemCheck(rejection,parsed):{schema:'bugu.sme.web-stem-check/v1',status:'passed',archiveSha256:intent.archiveSha256,recipeSha256:intent.recipeSha256,sourceCount:16,sourceBytes:parsed.sourceBytes};
 const check={schema:'bugu.sme.stem-check-receipt/v1',operationId:operation,archiveSha256:intent.archiveSha256,recipeSha256:intent.recipeSha256,toolSha256:tool,result,nativeReceipt:rejected?rejection:native};
 const op={id:operation,kind,status:rejected?'failed':'succeeded',phase:rejected?'failed':'complete',receiptStatus:'persisted',sessionId:null,stemUpload:{...intent},stemCheck:structuredClone(result)};
 const policy=sha256(graphCreatePolicy(profile,bpm)),stage={...createStagePublication(operation,stageId),status:'observed'};
 const nativeStage={schema:bpm===undefined?'bugu.sme.create-scene-result/v1':'bugu.sme.create-scene-result/constant-tempo-v1',...(bpm===undefined?{}:{constant_tempo:constantTempoFacts(bpm)}),scope:'ordinary_project_not_runtime_qualified',source_count:16,source_bytes:parsed.sourceBytes,recipe_sha256:intent.recipeSha256,project_sha256:source,spec_sha256:native.spec_sha256,script_sha256:native.script_sha256};
 const nativeFinal={schema:'bugu.sme.edit-project-result/v3',original_modified:false,draft_saved:true,project_published:true,before_project_sha256:source,after_project_sha256:source,policy_sha256:policy,plan_sha256:nativeInitPlanHash(source,policy,authority),final_revision:1,generation:0};
 const publication={status:'observed',purpose:'create',outputId:output,receiptId:operation,outputRelativePath:`operations/${operation}/created-project`,receiptRelativePath:`operations/${operation}/publication.json`,registered:true,beforeSha256:source,afterSha256:source,planSha256:nativeFinal.plan_sha256,staging:stage};
 const snapshot={id:session,revision:1,artifact:null,draft:{schema:'bugu.sme.web-draft/v3',...(bpm===undefined?{}:{constant_tempo:constantTempoFacts(bpm)}),base_project_sha256:source,draft_sha256:source,policy_sha256:policy,authority_sha256:authority,saved_revision:1,document_revision:1,generation:0,dirty:false}};
 const marker={...publication,registered:false,receipt:nativeFinal},published=kind==='create'&&!rejected;
 if(published){op.publication=publication;op.session=snapshot;op.sessionId=session;}
 async function save(){await write('operation.json',op);await write(intentFile,intent);await write(STEM_CHECK_RECEIPT,check);if(published){await write('publication.json',marker);await write(CREATE_STAGE_INTENT,createStageRecord(operation,stage,null));await write(CREATE_STAGE_RECEIPT,createStageRecord(operation,stage,nativeStage));}}
 await save();
 if(durable){
  const text=JSON.stringify(snapshot);await writeFile(path.join(root,'sessions',session+'.json'),text);
  await writeFile(path.join(root,'sessions',session+'.restart.json'),JSON.stringify({schema:RESTART_SCHEMA,instanceId:instance,sessionId:session,project:{id:published?output:'unrelated-original',name:published?intent.name:'Unrelated saved project',path:published?path.join(dir,'created-project'):path.join(root,'unrelated-original'),seal:hash('e'),baseHash:source,planSchema:'bugu.sme.scene-edit/v3',derived:published},revision:1,snapshotHash:sha256(text),draftHash:source,dirty:false,generation:0,operationId:null,plan:initialV3Plan(source,policy,authority,1),v3:{policyHash:policy,authorityHash:authority,savedRevision:1,documentRevision:1,canUndo:false,canRedo:false,routeBindingHash:hash('1'),scriptHash:hash('2'),provenanceHash:hash('3'),graphHash:hash('4')}}));
 }
 return {root,dir,input,body,parsed,owner,intent,native,rejection,result,check,op,stage,nativeStage,nativeFinal,publication,marker,save,write};
}
function mirror(f){f.op.stemCheck=structuredClone(f.check.result);}
async function blocked(f,code='invalid_stem_check_receipt'){await assert.rejects(loadCatalog(f.root),apiError(code));}

test('passed check-only and v2 create retain exact provenance for both graph profiles without changing disk',async()=>{
 for(const profile of ['graph-v3','graph-cue-v3'])for(const kind of ['check-stems','create']){
  const f=await fixture({profile,kind});if(kind==='create')await mkdir(path.join(f.dir,'graph-init-input'));
  const before=await scanTree(f.root,20*1024*1024),catalog=await loadCatalog(f.root);
  assert.equal(catalog.view.status,'available');assert.deepEqual(catalog.view.issues,[]);assert.equal(catalog.candidates.size,1);assert.equal(catalog.view.candidates[0].blocked,false);await verifyCatalog(catalog);assert.deepEqual(await scanTree(f.root,20*1024*1024),before);
  if(kind==='check-stems')assert.equal(catalog.candidates.get(session).project.derived,false);
 }
});
test('ordinary native rejection for check-only and create leaves unrelated sessions recoverable',async()=>{
 for(const kind of ['check-stems','create']){const f=await fixture({kind,rejected:true}),before=await scanTree(f.root,20*1024*1024),catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'available');assert.deepEqual(catalog.view.issues,[]);assert.equal(catalog.view.candidates[0].blocked,false);assert.deepEqual(await scanTree(f.root,20*1024*1024),before);}
});
test('running checks, unknown custody and unconfirmed final envelopes stay blocked without resuming work',async()=>{
 for(const patch of [{status:'running',phase:'checking-stems',receiptStatus:'pending'},{status:'failed',phase:'custody-unknown'},{receiptStatus:'failed'}]){
  const f=await fixture();Object.assign(f.op,patch);await f.save();const before=await scanTree(f.root,20*1024*1024),catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'blocked');assert.equal(catalog.view.candidates[0].blocked,true);assert.ok(catalog.view.issues.some(i=>['prior_operation_unresolved','prior_receipt_unconfirmed'].includes(i.code)));assert.deepEqual(await scanTree(f.root,20*1024*1024),before);
 }
});
test('immutable receipt is discovered when the operation mirror is stale',async()=>{
 for(const rejected of [false,true]){const f=await fixture({rejected});f.op.status='running';f.op.phase='checking-stems';f.op.receiptStatus='pending';delete f.op.stemCheck;delete f.op.stemUpload;await f.write('operation.json',f.op);const catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'blocked');assert.ok(catalog.view.issues.some(i=>i.code==='prior_operation_unresolved'));}
 const f=await fixture({rejected:true});delete f.op.stemCheck;await f.write('operation.json',f.op);assert.equal((await loadCatalog(f.root)).view.status,'available');
});
test('v2 never recovers without complete immutable preflight evidence',async()=>{
 for(const kind of ['check-stems','create'])for(const rejected of [false,true]){const f=await fixture({kind,rejected});await unlink(path.join(f.dir,STEM_CHECK_RECEIPT));await blocked(f);}
 for(const mutate of [f=>delete f.op.stemCheck,f=>f.op.stemCheck=null,f=>f.check.nativeReceipt=null,f=>delete f.check.result,f=>f.check.extra=true,f=>f.check.schema='future']){const f=await fixture();mutate(f);await f.save();await blocked(f);}
});
test('immutable check receipt binds owner tool, operation and frozen upload hashes',async()=>{
 for(const mutate of [f=>f.check.operationId=output,f=>f.check.archiveSha256=hash('f'),f=>f.check.recipeSha256=hash('f'),f=>f.check.toolSha256=hash('f'),f=>f.check.toolSha256=Array(64).fill(97)]){const f=await fixture();mutate(f);await f.save();await blocked(f);}
 for(const mutate of [o=>delete o.stemCheckToolSha256,o=>o.stemCheckToolSha256=hash('f'),o=>o.stemCheckToolSha256='invalid']){const f=await fixture();mutate(f.owner);await writeFile(path.join(f.root,'owner.json'),JSON.stringify(f.owner));await blocked(f);}
});
test('public result fields and operation mirror cannot disagree or expand',async()=>{
 for(const mutate of [r=>r.schema='future',r=>r.status='unknown',r=>r.archiveSha256=hash('f'),r=>r.recipeSha256=hash('f'),r=>r.sourceCount=15,r=>r.sourceBytes++,r=>r.extra=true,r=>r.issue={code:'InvalidAudio',message:'Unexpected failure.'}]){const f=await fixture();mutate(f.result);mirror(f);await f.save();await blocked(f);}
 for(const mutate of [r=>r.archiveSha256=hash('f'),r=>r.recipeSha256=hash('f'),r=>r.sourceBytes++,r=>r.status='failed']){const f=await fixture();mutate(f.op.stemCheck);await f.save();await blocked(f);}
});
test('native success must bind the fixed scope, flags, recipe and all sixteen source facts',async()=>{
 for(const mutate of [n=>n.schema='future',n=>n.scope='published',n=>n.published=true,n=>n.runtime_executed=true,n=>n.recipe_sha256=hash('f'),n=>n.project_sha256='invalid',n=>n.spec_sha256='invalid',n=>n.script_sha256='invalid',n=>n.source_count=15,n=>n.source_bytes++,n=>n.sources.pop(),n=>n.sources.reverse(),n=>n.extra=true]){const f=await fixture();mutate(f.native);await f.save();await blocked(f);}
 for(const [key,value] of Object.entries({scene_index:1,stem_index:1,scene:'Other',stem:'Other',sound:'sound-99-Stem0',original_path:'audio/other.wav',path:'audio/other.wav',bytes:13,sha256:hash('f'),sample_rate_hz:44100,channels:2,source_frames:383999,extra:true})){const f=await fixture();f.native.sources[0][key]=value;await f.save();await blocked(f);}
});
test('native create must reproduce the preflight project, spec and script, including failed publications',async()=>{
 for(const failed of [false,true])for(const key of ['project_sha256','spec_sha256','script_sha256']){const f=await fixture({kind:'create'});f.native[key]=hash('f');if(failed){f.op.status='failed';f.op.phase='failed';delete f.op.session;f.op.sessionId=null;f.publication.registered=false;}await f.save();await blocked(f,'invalid_stem_upload_intent');}
});
test('rejected checks require the original native no-publication rejection and exact public diagnostic',async()=>{
 for(const mutate of [f=>f.op.status='succeeded',f=>f.check.nativeReceipt=null,f=>f.check.nativeReceipt=f.native,f=>delete f.result.issue,f=>f.result.issue.extra=true,f=>f.result.issue.sceneIndex=4,f=>f.result.issue.stemIndex=-1,f=>f.result.issue.message='',f=>f.result.issue.code='',f=>f.rejection.command='create-scene',f=>f.rejection.diagnostics[0].args.operation='write',f=>f.rejection.success=true,f=>f.rejection.outputs.push({path:'published'}),f=>f.rejection.diagnostics=[],f=>f.rejection.diagnostics[0].args.publication.payload_published=true,f=>f.rejection.diagnostics[0].args.reason='OtherError',f=>f.rejection.diagnostics[0].args.field='scenes[1].stems[0].path']){const f=await fixture({rejected:true});mutate(f);mirror(f);await f.save();await blocked(f);}
});
test('check-only jobs cannot expose publication, session, project, artifacts or hidden fixed output paths',async()=>{
 for(const rejected of [false,true])for(const [key,value] of Object.entries({publication:{status:'unknown'},session:{id:session},sessionId:session,project:{id:output},artifact:{id:output},portableExport:{id:output}})){const f=await fixture({rejected});f.op[key]=value;await f.save();await blocked(f);}
 for(const name of ['publication.json',CREATE_STAGE_INTENT,CREATE_STAGE_RECEIPT,'recipe-stage','created-project','graph-init-input']){const f=await fixture();if(name.endsWith('.json'))await f.write(name,{});else await mkdir(path.join(f.dir,name));await blocked(f);}
});
test('check-only and rejected create cannot hide orphan durable sessions behind missing operation references',async()=>{
 for(const kind of ['check-stems','create'])for(const byPath of [false,true]){
  const f=await fixture({kind,rejected:kind==='create'}),file=path.join(f.root,'sessions',session+'.restart.json'),state=JSON.parse(await readFile(file,'utf8'));
  if(byPath){state.project.derived=true;state.project.path=path.join(f.dir,'created-project');}else state.operationId=operation;
  await writeFile(file,JSON.stringify(state));await blocked(f);
 }
});
test('a failed native create check cannot authorize any stage or final publication',async()=>{
 for(const name of ['publication.json',CREATE_STAGE_INTENT,CREATE_STAGE_RECEIPT,'recipe-stage','created-project','graph-init-input']){const f=await fixture({kind:'create',rejected:true});if(name.endsWith('.json'))await f.write(name,{});else await mkdir(path.join(f.dir,name));await blocked(f);}
 for(const key of ['session','project','artifact']){const f=await fixture({kind:'create',rejected:true});f.op[key]={id:output};await f.save();await blocked(f);}
});
test('failed or unknown v2 publication remains blocked even with a valid passed preflight',async()=>{
 for(const unknown of [false,true]){const f=await fixture({kind:'create'});f.op.status='failed';f.op.phase='failed';delete f.op.session;f.op.sessionId=null;f.publication.registered=false;if(unknown){f.publication.status=f.stage.status='unknown';Object.assign(f.marker,{...f.publication,receipt:null});}await f.save();if(unknown)await unlink(path.join(f.dir,CREATE_STAGE_RECEIPT));const catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'blocked');assert.equal(catalog.view.candidates[0].blocked,true);assert.ok(catalog.view.issues.some(i=>i.code==='prior_stem_creation_unregistered'));}
});
test('retained check receipts and check-only kind prevent silent downgrade to legacy v1',async()=>{
 for(const kind of ['check-stems','create']){const f=await fixture({kind});f.intent.schema='bugu.sme.stem-upload-intent/v1';f.op.stemUpload={...f.intent};delete f.op.stemCheck;await f.save();await blocked(f);}
 const f=await fixture();delete f.op.stemUpload;delete f.op.stemCheck;await f.write('operation.json',f.op);await unlink(path.join(f.dir,intentFile));await blocked(f);
 for(const hidden of ['recipe-stage','created-project','graph-init-input','durable-session','operation-session','none']){
  const f=await fixture({kind:'create',rejected:true});delete f.op.stemUpload;delete f.op.stemCheck;
  await unlink(path.join(f.dir,intentFile));await unlink(path.join(f.dir,STEM_CHECK_RECEIPT));
  if(['recipe-stage','created-project','graph-init-input'].includes(hidden))await mkdir(path.join(f.dir,hidden));
  if(hidden==='operation-session')f.op.session={id:session};
  if(hidden==='durable-session'){const file=path.join(f.root,'sessions',session+'.restart.json'),state=JSON.parse(await readFile(file,'utf8'));state.project.derived=true;state.project.path=path.join(f.dir,'created-project');await writeFile(file,JSON.stringify(state));}
  await f.write('operation.json',f.op);
  if(hidden==='none')assert.equal((await loadCatalog(f.root)).view.status,'available');else await blocked(f,'invalid_stem_upload_intent');
 }
});
test('v2 request identity, selected profile and captured source stay bound to immutable evidence',async()=>{
 const request=await fixture();request.op.stemUpload.requestId='other-request';await request.save();await blocked(request,'invalid_stem_upload_intent');
 const sourceMutation=await fixture();await writeFile(path.join(sourceMutation.input,'audio/source-00.wav'),'mutated');sourceMutation.intent.inputTreeSha256=(await scanTree(sourceMutation.input,20*1024*1024)).hash;sourceMutation.op.stemUpload={...sourceMutation.intent};await sourceMutation.save();await blocked(sourceMutation,'invalid_stem_upload_intent');
 const f=await fixture({kind:'create'}),policy=sha256(graphCreatePolicy('graph-cue-v3'));f.op.session.draft.policy_sha256=f.nativeFinal.policy_sha256=policy;f.nativeFinal.plan_sha256=nativeInitPlanHash(source,policy,authority);f.publication.planSha256=f.marker.planSha256=f.nativeFinal.plan_sha256;await f.save();await blocked(f,'invalid_stem_upload_intent');
});
test('malformed, oversized and symlinked preflight receipts fail closed',async()=>{
 for(const bytes of ['{','x'.repeat(128*1024+1)]){const f=await fixture();await writeFile(path.join(f.dir,STEM_CHECK_RECEIPT),bytes);await blocked(f);}
 const f=await fixture(),file=path.join(f.dir,STEM_CHECK_RECEIPT);await rename(file,file+'.retained');await symlink(file+'.retained',file);await blocked(f);
});
test('preflight mutation, disappearance and late fixed outputs invalidate discovered fingerprints',async()=>{
 for(const change of ['mutate','remove','output','graph-init-input']){const f=await fixture(),catalog=await loadCatalog(f.root);if(change==='mutate')await writeFile(path.join(f.dir,STEM_CHECK_RECEIPT),'changed');if(change==='remove')await unlink(path.join(f.dir,STEM_CHECK_RECEIPT));if(change==='output')await mkdir(path.join(f.dir,'recipe-stage'));if(change==='graph-init-input')await mkdir(path.join(f.dir,'graph-init-input'));await assert.rejects(verifyCatalog(catalog),apiError('recovery_changed',409));}
 const f=await fixture({kind:'create'});f.intent.schema='bugu.sme.stem-upload-intent/v1';f.op.stemUpload={...f.intent};delete f.op.stemCheck;await f.save();await rename(path.join(f.dir,STEM_CHECK_RECEIPT),path.join(f.dir,STEM_CHECK_RECEIPT+'.retained'));await mkdir(path.join(f.dir,'graph-init-input'));const catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'available');await rename(path.join(f.dir,STEM_CHECK_RECEIPT+'.retained'),path.join(f.dir,STEM_CHECK_RECEIPT));await assert.rejects(verifyCatalog(catalog),apiError('recovery_changed',409));
});
test('preflight blockers survive another recovery owner',async()=>{
 const f=await fixture();await writeFile(path.join(f.root,'imported-recovery.json'),JSON.stringify({schema:RESTART_SCHEMA,issues:[{code:'invalid_stem_check_receipt',operationId:operation}]}));const catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'blocked');assert.equal(catalog.view.candidates[0].blocked,true);
});

test('constant-tempo check and staged creation recovery preserve captured BPM and reject relabelled facts',async()=>{
 for(const bpm of [120,125,128,144,150])for(const kind of ['check-stems','create']){const f=await fixture({profile:'graph-constant-tempo-v3',bpm,kind});assert.equal((await loadCatalog(f.root)).view.status,'available');}
 const wrong=await fixture({profile:'graph-constant-tempo-v3',bpm:128,kind:'create'});wrong.nativeStage.constant_tempo=constantTempoFacts(150);await wrong.save();await assert.rejects(loadCatalog(wrong.root));
});
