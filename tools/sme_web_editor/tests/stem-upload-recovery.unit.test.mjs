import {fixedMeterFacts} from '../fixed_meter.ts';
/** Synthetic receipt/restart fixtures only. No native execution, media decoding,
 * audible output, quality qualification or publication success is claimed. */
import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import {mkdir,writeFile,readFile,unlink,rename,symlink} from 'node:fs/promises';
import {loadCatalog,verifyCatalog,RESTART_SCHEMA} from '../restart.ts';
import {parseStemUpload,captureStemUpload} from '../stem_upload.ts';
import {createStagePublication,createStageRecord,graphCreatePolicy,nativeInitPlanHash,CREATE_STAGE_INTENT,CREATE_STAGE_RECEIPT} from '../graph_creation.ts';
import {initialV3Plan} from '../graph_v3.ts';
import {scanTree,sha256} from '../safety.ts';
import {fixtureDirectory,apiError} from './test-helpers.mjs';
const instance='11111111-1111-4111-8111-111111111111',operation='22222222-2222-4222-8222-222222222222',stageId='33333333-3333-4333-8333-333333333333',output='44444444-4444-4444-8444-444444444444',session='55555555-5555-4555-8555-555555555555';
const hash=c=>c.repeat(64),source=hash('a'),authority=hash('b');
const intentFile='stem-upload-intent.json';
function uploadBody(profile){
 // Deliberately only a RIFF envelope, not valid/qualified native WAV media.
 const wav=Buffer.alloc(12);wav.write('RIFF');wav.writeUInt32LE(4,4);wav.write('WAVE',8);
 const manifest={schema:'bugu.sme.stem-upload/v1',profile,scenes:Array.from({length:4},(_,i)=>({name:`Scene${i}`,stems:Array.from({length:4},(_,j)=>({name:`Stem${j}`,filename:`Original-${i}-${j}.wav`,license:'Synthetic unit fixture only',bytes:wav.length,sha256:sha256(wav)}))}))};
 if(profile==='graph-fixed-meter-v3')Object.assign(manifest,{schema:'bugu.sme.stem-upload/fixed-meter-v1',bpm:120,bpm_unit:'quarter',meter_numerator:6,meter_denominator:8,beat_groups:[3,3]});
 // Raw whitespace is provenance and must survive capture and restart.
 const text=Buffer.from(JSON.stringify(manifest,null,2)+'\n'),header=Buffer.alloc(12);header.write('BUGUSTM1');header.writeUInt32LE(text.length,8);return Buffer.concat([header,text,...Array(16).fill(wav)]);
}
async function fixture({profile='graph-v3',durable=false}={}){
 const root=await fixtureDirectory('stem-upload-recovery-simulation');await mkdir(path.join(root,'sessions'));const dir=path.join(root,'operations',operation);await mkdir(dir,{recursive:true});
 const write=(name,value)=>writeFile(path.join(dir,name),JSON.stringify(value)+'\n');
 await writeFile(path.join(root,'owner.json'),JSON.stringify({recoverySchema:RESTART_SCHEMA,instanceId:instance,pid:process.pid}));await writeFile(path.join(root,'shutdown.json'),JSON.stringify({schema:RESTART_SCHEMA,instanceId:instance,clean:true}));
 const body=uploadBody(profile),parsed=parseStemUpload(body),input=path.join(dir,'input-recipe');await writeFile(path.join(dir,'stem-input.bin'),body);await captureStemUpload(parsed,input);
 const intent={schema:'bugu.sme.stem-upload-intent/v1',operationId:operation,requestId:'upload-request',name:'Uploaded stems',instanceId:instance,archiveSha256:sha256(body),archiveBytes:body.length,manifestSha256:sha256(await readFile(path.join(input,'stem-upload-manifest.json'))),recipeSha256:sha256(await readFile(path.join(input,'recipe.json'))),inputTreeSha256:(await scanTree(input,20*1024*1024)).hash};
 const policy=sha256(graphCreatePolicy(profile)),stage={...createStagePublication(operation,stageId),status:'observed'};
 const nativeStage={schema:'bugu.sme.create-scene-result/v1',scope:'ordinary_project_not_runtime_qualified',source_count:16,source_bytes:parsed.sourceBytes,recipe_sha256:intent.recipeSha256,project_sha256:source,spec_sha256:hash('c'),script_sha256:hash('d')};
 if(profile==='graph-fixed-meter-v3')Object.assign(nativeStage,{schema:'bugu.sme.create-scene-result/fixed-meter-v1',fixed_meter:fixedMeterFacts()});
 const nativeFinal={schema:'bugu.sme.edit-project-result/v3',original_modified:false,draft_saved:true,project_published:true,before_project_sha256:source,after_project_sha256:source,policy_sha256:policy,plan_sha256:nativeInitPlanHash(source,policy,authority),final_revision:1,generation:0};
 const publication={status:'observed',purpose:'create',outputId:output,receiptId:operation,outputRelativePath:`operations/${operation}/created-project`,receiptRelativePath:`operations/${operation}/publication.json`,registered:true,beforeSha256:source,afterSha256:source,planSha256:nativeFinal.plan_sha256,staging:stage};
 const snapshot={id:session,revision:1,artifact:null,draft:{schema:'bugu.sme.web-draft/v3',base_project_sha256:source,draft_sha256:source,policy_sha256:policy,authority_sha256:authority,saved_revision:1,document_revision:1,generation:0,dirty:false}};
 if(profile==='graph-fixed-meter-v3')Object.assign(snapshot.draft,{fixed_meter:fixedMeterFacts(),fixed_meter_edit:{schema:'bugu.sme.fixed-meter-edit/v1'}});
 const op={id:operation,kind:'create',status:'succeeded',phase:'complete',receiptStatus:'persisted',stemUpload:{...intent},publication,session:snapshot};
 const marker={...publication,registered:false,receipt:nativeFinal};
 async function save(){await write('operation.json',op);await write(intentFile,intent);await write('publication.json',marker);await write(CREATE_STAGE_INTENT,createStageRecord(operation,stage,null));await write(CREATE_STAGE_RECEIPT,createStageRecord(operation,stage,nativeStage));}await save();
 if(durable){const text=JSON.stringify(snapshot);await writeFile(path.join(root,'sessions',session+'.json'),text);await writeFile(path.join(root,'sessions',session+'.restart.json'),JSON.stringify({schema:RESTART_SCHEMA,instanceId:instance,sessionId:session,project:{id:output,name:intent.name,path:path.join(dir,'created-project'),seal:hash('e'),baseHash:source,planSchema:'bugu.sme.scene-edit/v3',derived:true},revision:1,snapshotHash:sha256(text),draftHash:source,dirty:false,generation:0,operationId:null,plan:initialV3Plan(source,policy,authority,1),v3:{policyHash:policy,authorityHash:authority,savedRevision:1,documentRevision:1,canUndo:false,canRedo:false,routeBindingHash:hash('1'),scriptHash:hash('2'),provenanceHash:hash('3'),graphHash:hash('4')}}));}
 return {root,dir,input,body,parsed,intent,stage,nativeStage,nativeFinal,publication,marker,op,save,write};
}
function bindIntent(f){f.op.stemUpload={...f.intent};}
async function prepublication(f){f.op.status='failed';f.op.phase='failed';delete f.op.session;delete f.op.publication;await f.write('operation.json',f.op);for(const name of ['publication.json',CREATE_STAGE_INTENT,CREATE_STAGE_RECEIPT])await unlink(path.join(f.dir,name));}

test('successful ordinary and Cue stem creation retain complete read-only provenance and explicit candidates',async()=>{
 for(const profile of ['graph-v3','graph-cue-v3','graph-fixed-meter-v3']){const f=await fixture({profile,durable:true}),before=await scanTree(f.root,20*1024*1024),catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'available');assert.deepEqual(catalog.view.issues,[]);assert.equal(catalog.candidates.size,1);assert.equal(catalog.view.candidates[0].blocked,false);await verifyCatalog(catalog);assert.deepEqual(await scanTree(f.root,20*1024*1024),before);}
});
test('successful stem creation requires independent intent, frozen body, exact capture and operation provenance',async()=>{
 for(const name of [intentFile,'stem-input.bin','input-recipe/recipe.json','input-recipe/stem-upload-manifest.json','input-recipe/audio/source-00.wav']){const f=await fixture();await unlink(path.join(f.dir,name));await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));}
 for(const mutate of [f=>delete f.op.stemUpload,f=>f.op.stemUpload=null,f=>f.op.kind='import',f=>f.publication.registered=false,f=>f.op.session.artifact={id:'unexpected'}]){const f=await fixture();mutate(f);await f.save();await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));}
});
test('stem intent exact fields, bounds, owner, operation and envelope bindings fail closed',async()=>{
 for(const mutate of [i=>i.schema='future',i=>i.instanceId=output,i=>i.operationId=output,i=>i.requestId='../request',i=>i.name=' bad',i=>i.archiveSha256=hash('f'),i=>i.archiveBytes++,i=>i.archiveBytes=0,i=>i.archiveBytes=16*1024*1024+64*1024+13,i=>i.manifestSha256=hash('f'),i=>i.recipeSha256=hash('f'),i=>i.inputTreeSha256=hash('f'),i=>i.extra=true,i=>delete i.recipeSha256]){const f=await fixture();mutate(f.intent);bindIntent(f);await f.save();await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));}
 for(const key of ['requestId','name','archiveSha256','manifestSha256','recipeSha256','inputTreeSha256']){const f=await fixture();f.op.stemUpload[key]=key==='name'?'Changed name':key==='requestId'?'other-request':hash('f');await f.save();await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));}
});
test('tampered frozen source, manifest or capture cannot hide behind recomputed tree hashes',async()=>{
 for(const name of ['recipe.json','stem-upload-manifest.json','audio/source-00.wav','extra.txt']){const f=await fixture();await writeFile(path.join(f.input,name),'tampered');f.intent.inputTreeSha256=(await scanTree(f.input,20*1024*1024)).hash;bindIntent(f);await f.save();await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));}
 const f=await fixture(),body=Buffer.from(f.body);body[body.length-1]^=1;await writeFile(path.join(f.dir,'stem-input.bin'),body);f.intent.archiveSha256=sha256(body);bindIntent(f);await f.save();await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));
});
test('native recipe receipt binds stem recipe hash and exact source bytes even after failure',async()=>{
 for(const failed of [false,true])for(const key of ['recipe_sha256','source_bytes']){const f=await fixture();f.nativeStage[key]=key==='source_bytes'?f.nativeStage.source_bytes+1:hash('f');if(failed){f.op.status='failed';delete f.op.session;f.publication.registered=false;}await f.save();await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));}
 const f=await fixture();for(const receipt of [f.nativeStage,f.nativeFinal])for(const key of Object.keys(receipt).filter(key=>key.endsWith('_sha256')))receipt[key]=Array.from(receipt[key],c=>c.charCodeAt(0));await f.save();assert.equal((await loadCatalog(f.root)).view.status,'available');
});
test('self-consistent final receipt cannot replace the uploaded immutable graph profile',async()=>{
 const f=await fixture(),policy=sha256(graphCreatePolicy('graph-cue-v3'));f.op.session.draft.policy_sha256=f.nativeFinal.policy_sha256=policy;f.nativeFinal.plan_sha256=nativeInitPlanHash(source,policy,authority);f.publication.planSha256=f.marker.planSha256=f.nativeFinal.plan_sha256;await f.save();await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));
});
test('failed, cancelled, running and receipt-uncertain publications never authorize an orphaned session',async()=>{
 for(const patch of [{status:'failed',phase:'failed'},{status:'cancelled',phase:'cancelled'},{status:'running',phase:'initializing-graph',receiptStatus:'pending'},{status:'succeeded',phase:'complete',receiptStatus:'failed'}]){const f=await fixture({durable:true});Object.assign(f.op,patch);if(patch.status!=='succeeded'){delete f.op.session;f.publication.registered=false;}await f.save();const before=await scanTree(f.root,20*1024*1024),catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'blocked');assert.equal(catalog.view.candidates[0].blocked,true);assert.ok(catalog.view.issues.some(i=>i.code===(patch.status==='succeeded'?'prior_receipt_unconfirmed':'prior_stem_creation_unregistered')));assert.deepEqual(await scanTree(f.root,20*1024*1024),before);}
});
test('stale operation discovers immutable stem intent and separate stage publication without replay',async()=>{
 for(const marker of [true,false]){const f=await fixture();f.op.status='failed';delete f.op.stemUpload;delete f.op.session;delete f.op.publication;await f.save();if(!marker)await unlink(path.join(f.dir,'publication.json'));const catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'blocked');assert.ok(catalog.view.issues.some(i=>i.code==='prior_stem_creation_unregistered'));assert.equal(catalog.candidates.size,0);}
 const f=await fixture();await prepublication(f);delete f.op.stemUpload;await f.write('operation.json',f.op);const catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'available');assert.deepEqual(catalog.view.issues,[]);assert.equal(catalog.candidates.size,0);
});
test('unknown final and private stage intents block recovery without manufacturing observation',async()=>{
 const f=await fixture();f.op.status='failed';delete f.op.session;f.publication.registered=false;f.publication.status='unknown';f.stage.status='unknown';Object.assign(f.marker,{...f.publication,receipt:null});await f.save();await unlink(path.join(f.dir,CREATE_STAGE_RECEIPT));const catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'blocked');for(const code of ['prior_create_stage_unknown','prior_stem_creation_unregistered','prior_publication_unknown'])assert.ok(catalog.view.issues.some(i=>i.code===code));assert.equal(catalog.candidates.size,0);
});
test('torn graph publication still fails independently of valid frozen stem provenance',async()=>{
 for(const name of ['publication.json',CREATE_STAGE_INTENT,CREATE_STAGE_RECEIPT]){const f=await fixture();await unlink(path.join(f.dir,name));await assert.rejects(loadCatalog(f.root),apiError('invalid_create_stage'));}
});
test('intent-only terminal failure stays retained without recreating native work',async()=>{
 const f=await fixture();await prepublication(f);const before=await scanTree(f.root,20*1024*1024),catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'available');assert.deepEqual(catalog.view.issues,[]);assert.equal(catalog.candidates.size,0);await verifyCatalog(catalog);assert.deepEqual(await scanTree(f.root,20*1024*1024),before);
});
test('malformed, oversized and symlinked upload evidence fails with a sticky stem-specific error',async()=>{
 for(const name of [intentFile,'stem-input.bin','input-recipe/recipe.json']){const f=await fixture(),file=path.join(f.dir,name);await rename(file,file+'.backup');await symlink(file+'.backup',file);await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));}
 for(const bytes of ['{','x'.repeat(128*1024+1)]){const f=await fixture();await writeFile(path.join(f.dir,intentFile),bytes);await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));}
});
test('late appearance, removal and mutations of frozen evidence invalidate discovered fingerprints',async()=>{
 for(const name of [intentFile,'stem-input.bin','input-recipe/recipe.json','input-recipe/stem-upload-manifest.json','input-recipe/audio/source-15.wav'])for(const remove of [false,true]){const f=await fixture(),catalog=await loadCatalog(f.root);if(remove)await unlink(path.join(f.dir,name));else await writeFile(path.join(f.dir,name),'changed');await assert.rejects(verifyCatalog(catalog),apiError('recovery_changed',409));}
 const f=await fixture();await prepublication(f);delete f.op.stemUpload;await f.write('operation.json',f.op);await rename(path.join(f.dir,intentFile),path.join(f.dir,intentFile+'.retained'));const catalog=await loadCatalog(f.root);await rename(path.join(f.dir,intentFile+'.retained'),path.join(f.dir,intentFile));await assert.rejects(verifyCatalog(catalog),apiError('recovery_changed',409));
});
test('stem integrity and unregistered-publication blockers survive subsequent recovery owners',async()=>{
 for(const code of ['invalid_stem_upload_intent','prior_stem_creation_unregistered']){const f=await fixture({durable:true});await writeFile(path.join(f.root,'imported-recovery.json'),JSON.stringify({schema:RESTART_SCHEMA,issues:[{code,operationId:operation}]}));const catalog=await loadCatalog(f.root);assert.equal(catalog.view.status,'blocked');assert.equal(catalog.view.candidates[0].blocked,true);assert.deepEqual(catalog.view.issues,[{code,operationId:operation}]);}
});
test('stale or live owners cannot transfer a stem upload to another instance',async()=>{
 const live=await fixture();await unlink(path.join(live.root,'shutdown.json'));await assert.rejects(loadCatalog(live.root),apiError('recovery_owner_active'));
 const stale=await fixture();await writeFile(path.join(stale.root,'owner.json'),JSON.stringify({recoverySchema:RESTART_SCHEMA,instanceId:output,pid:process.pid}));await assert.rejects(loadCatalog(stale.root),apiError('invalid_stem_upload_intent'));
});

test('published stem creation cannot downgrade when both upload intent references disappear',async()=>{
 for(const failed of [false,true])for(const keepBody of [false,true]){const f=await fixture();delete f.op.stemUpload;if(failed){f.op.status='failed';delete f.op.session;}await f.save();await unlink(path.join(f.dir,intentFile));if(!keepBody)await unlink(path.join(f.dir,'stem-input.bin'));await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));}
 const f=await fixture();f.publication.receiptId=session;await f.save();await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));
});

test('late fixed stem-origin markers invalidate otherwise generic publication catalogs',async()=>{
 for(const file of ['stem-input.bin','input-recipe/stem-upload-manifest.json']){const f=await fixture();delete f.op.stemUpload;await f.save();for(const name of [intentFile,'stem-input.bin','input-recipe/stem-upload-manifest.json'])await unlink(path.join(f.dir,name));const catalog=await loadCatalog(f.root);await writeFile(path.join(f.dir,file),'new fixed origin marker');await assert.rejects(verifyCatalog(catalog),apiError('recovery_changed',409));await assert.rejects(loadCatalog(f.root),apiError('invalid_stem_upload_intent'));}
});

test('fixed meter recovered creation cannot be relabeled as legacy timing or a different grouping',async()=>{for(const mutate of [f=>delete f.op.session.draft.fixed_meter,f=>f.op.session.draft.constant_tempo={},f=>f.op.session.draft.fixed_meter.beat_groups=[2,2,2],f=>f.nativeStage.fixed_meter.bar_frames=96000]){const f=await fixture({profile:'graph-fixed-meter-v3'});mutate(f);await f.save();await assert.rejects(loadCatalog(f.root));}});
