/** Synthetic production-fragment regressions: no native/audio qualification.
 * Execute exact server closures/guards with explicit dependency injection, so
 * changing/removing a custody call fails without compiling native fixtures.
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile,writeFile} from 'node:fs/promises';
import {stripTypeScriptTypes} from 'node:module';
import path from 'node:path';
import {assert as apiAssert,sha256,readBounded} from '../safety.ts';
import {supportsConstantTempoStingerSidechainEdit} from '../graph_v3.ts';
import {constantTempoFacts} from '../constant_tempo.ts';
import {fixtureDirectory} from './test-helpers.mjs';
const source=await readFile(new URL('../server.ts',import.meta.url),'utf8');
function between(text,start,end){const a=text.indexOf(start);assert.notEqual(a,-1,`Missing production fragment: ${start}`);const b=text.indexOf(end,a+start.length);assert.notEqual(b,-1,`Missing production end: ${end}`);return text.slice(a,b);}
async function execute(body,deps){const keys=Object.keys(deps);return new Function(...keys,stripTypeScriptTypes('async function productionFragment(){\n'+body+'\n}')+'\nreturn productionFragment();')(...keys.map(k=>deps[k]));}
const portable=between(source,"if((match=url.match(/^\\/api\\/sessions\\/([a-f0-9-]{36})\\/export$/)))","if((match=url.match(/^\\/api\\/sessions\\/([a-f0-9-]{36})\\/draft-audition$/)))");
const get=between(source,"if(req.method==='GET'&&(match=url.match(/^\\/api\\/exports\\/([a-f0-9-]{36})$/)))","if(req.method==='GET'&&(match=url.match(/^\\/api\\/artifacts\\/([a-f0-9-]{36})$/)))");

test('portable POST verifies native custody before packaging and again before commit',async()=>{
 const before=between(portable,'const exportCheck=','const output=');
 assert.ok(portable.indexOf('const exportCheck=')<portable.indexOf('await packageConstantTempoStingerProject'));
 for(const combo of [true,false]){
  const events=[],op={control:{}},current={draft:{combo}};
  await execute(before,{op,current,a:{},isTempoStinger:d=>d.combo,requireOperationNotCancelled:()=>{},runtimeBuildUnchanged:async()=>events.push('custody')});
  assert.deepEqual(events,combo?['custody']:[]);
 }
 await assert.rejects(execute(before,{op:{control:{}},current:{draft:{}},a:{},isTempoStinger:()=>true,requireOperationNotCancelled:()=>{},runtimeBuildUnchanged:async()=>{throw Error('tampered build evidence');}}),/tampered build evidence/);
 const commit=between(portable,'if(isTempoStinger(current.draft))op.beforeCommit=','op.commit=');
 const events=[],op={},s={project:{}},deps={op,s,current:{draft:{}},a:{view:{}},build:{view:{}},b:{},exportCheck:()=>{},isTempoStinger:()=>true,unchanged:async()=>events.push('source'),snapshot:x=>x,portableBinding:()=>events.push('binding'),runtimeBuildUnchanged:async()=>events.push('custody')};
 await execute(commit,deps);await op.beforeCommit();assert.deepEqual(events,['source','binding','custody']);
 deps.runtimeBuildUnchanged=async()=>{throw Error('receipt changed before commit');};await execute(commit,deps);await assert.rejects(op.beforeCommit(),/receipt changed/);
});

test('portable GET repeats native custody before and after reading ZIP, with no delivery on either failure',async()=>{
 const id='11111111-1111-1111-1111-111111111111',wav=Buffer.from('synthetic wav'),zip=Buffer.from('synthetic zip');
 for(const failAt of [0,1,2]){
  const events=[],audio={path:'wav',view:{bytes:wav.length,sha256:sha256(wav)}},session={draft:{},project:{}},entry={sessionId:'s',operationId:'e',path:'zip',view:{artifactId:'a',bytes:zip.length,sha256:sha256(zip),filename:'x.zip'}};let calls=0;
  const deps={req:{method:'GET'},url:'/api/exports/'+id,draftDownloadReading:false,assert:apiAssert,exports:new Map([[id,entry]]),getSession:()=>session,operations:new Map([['e',{view:{}}]]),gate:{active:false,poisoned:false},isTempoStinger:()=>true,assertCurrentConstantTempoStingerExport:()=>events.push('binding'),assertCurrentExport:()=>{throw Error('legacy branch forbidden');},snapshot:x=>x,unchanged:async()=>events.push('source'),artifacts:new Map([['a',audio]]),runtimeBuildUnchanged:async()=>{events.push('custody');if(++calls===failAt)throw Error('custody changed');},readBounded:async name=>{events.push('read:'+name);return name==='wav'?wav:zip;},sha256,LIMITS:{wavBytes:100},EXPORT_LIMITS:{zipBytes:100},res:{writeHead:()=>events.push('headers'),end:()=>events.push('delivered')}};
  const run=()=>execute('let match;\n'+get,deps);
  if(failAt){await assert.rejects(run(),/custody changed/);assert.ok(!events.includes('headers'));assert.ok(!events.includes('delivered'));}
  else {await run();assert.equal(calls,2);assert.ok(events.indexOf('custody')<events.indexOf('read:wav'));assert.ok(events.lastIndexOf('custody')>events.indexOf('read:zip'));assert.equal(events.at(-1),'delivered');}
 }
});

test('import rejects a source/archive role mismatch before registration or native preview',async()=>{
 const fragment=between(source,"await phase(op,'verifying-import');assert(await projectAuthorRole(destination)",'project.savedRevision=parsed.project.savedRevision;');
 for(const combo of [true,false])for(const role of ['constantTempoStingerProjectV1','projectV3']){
  const events=[],deps={op:{},phase:async()=>{},projectAuthorRole:async()=>role,destination:'synthetic',combo,assert:apiAssert,registerProject:async()=>{events.push('registered');return {};},request:{name:'Synthetic'}};
  if(role===(combo?'constantTempoStingerProjectV1':'projectV3')){await execute(fragment,deps);assert.deepEqual(events,['registered']);}
  else {await assert.rejects(execute(fragment,deps),e=>e.code==='import_binding_mismatch');assert.deepEqual(events,[]);}
 }
});

test('dirty render custody binds private save stdout, publisher stdout and saved plan to their original bytes',async()=>{
 const fragment=between(source,"const privateReceiptPath=path.join(op.dir,'draft-private-save.stdout.log')",'op.beforeCommit=async()=>{await checkSession();await checkCustody();};');
 const root=await fixtureDirectory('constant-tempo-stinger-custody'),privateReceipt=path.join(root,'draft-private-save.stdout.log'),plan=path.join(root,'saved-plan.json'),publisher=path.join(root,'publisher.log'),draftPlan=path.join(root,'draft-plan.json');
 const bytes={private:'validated private save stdout\n',plan:'captured saved plan\n',publisher:'validated publisher stdout\n',draft:'captured cumulative draft plan\n'};
 async function reset(){for(const [name,data]of [[privateReceipt,bytes.private],[plan,bytes.plan],[publisher,bytes.publisher],[draftPlan,bytes.draft]])await writeFile(name,data);}
 const evidence={planPath:plan,planSha256:sha256(bytes.plan),receiptPath:publisher,receiptSha256:sha256(bytes.publisher),inputPath:'input',inputSha256:'input-seal',bundlePath:'bundle',bundleSha256:'bundle-seal',outputPath:'output',outputSha256:'output-seal'};
 const deps={path,op:{dir:root},saved:{stdout:bytes.private},sha256,readBounded,result:{evidence},assert:apiAssert,unchanged:async()=>{},s:{project:{}},captured:'captured',capturedSeal:'capture-seal',planPath:draftPlan,proof:{draftPlanSha256:sha256(bytes.draft)},privateProject:{},scanTree:async target=>({hash:{captured:'capture-seal',input:'input-seal',bundle:'bundle-seal',output:'output-seal'}[target]}),INPUT_BYTES:1024};
 await reset();const check=await execute(fragment+'return checkCustody;',deps);await check();
 for(const name of [privateReceipt,plan,publisher,draftPlan]){await reset();await writeFile(name,'tampered');await assert.rejects(check(),e=>e.code==='draft_input_changed');}
 // Crucial: late capture must not bless private receipt corruption during render.
 await reset();await writeFile(privateReceipt,'changed before custody closure');const late=await execute(fragment+'return checkCustody;',deps);await assert.rejects(late(),e=>e.code==='draft_input_changed');
});

test('versioned saved Build requires all three pins before trigger validation or admission; legacy branches retain their guards',async()=>{
 const pins=between(source,'function constantTempoStingerPins()','function constantTempoStingerTools()');
 const guard=between(source,"if(action==='build'){if(isTempoStinger(s.draft))",'const command=');
 const start=source.indexOf(guard),submitAt=source.indexOf("const id=await submit(action==='commands'",start);assert.ok(submitAt>start+guard.length,'Pin guard must precede operation submission');
 const roles=['constantTempoStingerProjectV1','constantTempoStingerPublisherV1','constantTempoStingerRuntimeV1'];
 const full=Object.fromEntries(roles.map(role=>[role,{sha256:'a'.repeat(64)}]));
 async function run(draft,executables,trigger=draft.stinger_overlay?256:undefined){
  const events=[];
  const deps={action:'build',config:{executables},s:{draft},b:{triggerAtFrame:trigger},V3_DRAFT:'bugu.sme.web-draft/v3',isTempoStinger:d=>d.combo===true,supportsConstantTempoStingerSidechainEdit,assert:apiAssert,triggerFrame:()=>events.push('trigger'),submit:async()=>events.push('admitted')};
  try {await execute(pins+'\n'+guard+'\nawait submit();',deps);return {events};}catch(error){return {events,error};}
 }
 const combo={schema:'bugu.sme.web-draft/v3',combo:true,stinger_overlay:{}};
 assert.deepEqual(await run(combo,full),{events:['trigger','admitted']});
 for(const role of roles){const missing={...full};delete missing[role];const result=await run(combo,missing);assert.equal(result.error?.code,'unsupported_constant_tempo_stinger_build',role);assert.equal(result.error?.status,409,role);assert.deepEqual(result.events,[],role+' must fail before trigger or admission');}
 const ordinary=await run({schema:'bugu.sme.web-draft/v3'},{},undefined);assert.deepEqual(ordinary,{events:['admitted']});
 const legacyOverlay=await run({schema:'bugu.sme.web-draft/v3',stinger_overlay:{}},{});assert.deepEqual(legacyOverlay,{events:['trigger','admitted']});
 const sidechain={schema:'bugu.sme.web-draft/v3',stinger_overlay:{},fixed_sidechain:{}};
 const blocked=await run(sidechain,{});assert.equal(blocked.error?.code,'unsupported_sidechain_build');assert.deepEqual(blocked.events,[]);
 assert.deepEqual(await run(sidechain,{projectV3:{},sidechainPublisherV1:{},sidechainRuntimeV1:{}}),{events:['trigger','admitted']});
 // The actual new-role predicate is injected, not an always-false compatibility stub.
 const newRoles=['constantTempoStingerSidechainProjectV1','constantTempoStingerSidechainPublisherV1','constantTempoStingerSidechainRuntimeV1'];
 const newFull=Object.fromEntries(newRoles.map(role=>[role,{sha256:'b'.repeat(64)}]));
 const newDraft={...sidechain,constant_tempo:constantTempoFacts(128),constant_tempo_stinger_sidechain_edit:{schema:'bugu.sme.constant-tempo-stinger-sidechain-edit/v1'}};
 assert.equal(supportsConstantTempoStingerSidechainEdit(newDraft),true);
 assert.deepEqual(await run(newDraft,newFull),{events:['trigger','admitted']});
 const legacyPins={...full,projectV3:{},sidechainPublisherV1:{},sidechainRuntimeV1:{}};
 for(const role of newRoles){const missing={...legacyPins,...newFull};delete missing[role];const result=await run(newDraft,missing);assert.equal(result.error?.code,'unsupported_sidechain_build',role);assert.equal(result.error?.status,409,role);assert.deepEqual(result.events,[],role+' must fail before trigger/admission without legacy fallback');}
 const oldOnly=await run(newDraft,legacyPins);assert.equal(oldOnly.error?.code,'unsupported_sidechain_build');assert.deepEqual(oldOnly.events,[]);

});

test('saved versioned audio GET locks through delivery and checks full custody on both sides of WAV read',async()=>{
 const {EventEmitter}=await import('node:events');
 const branch=between(source,"if(req.method==='GET'&&(match=url.match(/^\\/api\\/artifacts\\/([a-f0-9-]{36})$/)))","if(req.method==='POST'&&url==='/api/audio/prepare-wav')");
 const id='11111111-1111-1111-1111-111111111111',wav=Buffer.from('synthetic saved audio');
 for(const mode of ['saved','first-custody-fails','second-custody-fails','disconnected','legacy']){
  const events=[],locks=[],final=[],combo=mode!=='legacy';let calls=0;
  const artifact={path:'wav',sessionId:'s',operationId:'b',view:{id,sha256:sha256(wav),bytes:wav.length,...(combo?{constantTempoStinger:{schema:'bugu.sme.constant-tempo-stinger-artifact/v1',bpm:128}}:{})}},session={id:'s',revision:1,project:{},draft:{schema:'bugu.sme.web-draft/v3',draft_sha256:'a'.repeat(64),policy_sha256:'b'.repeat(64)}};
  const res=new EventEmitter();res.destroyed=mode==='disconnected';res.writeHead=()=>events.push('headers');res.end=()=>{events.push('delivered');res.emit('finish');};res.destroy=()=>{res.destroyed=true;res.emit('close');};
  const deps={req:{method:'GET'},url:'/api/artifacts/'+id,artifacts:new Map([[id,artifact]]),assert:apiAssert,getSession:()=>session,operations:new Map([['b',{view:{kind:'build'}}]]),draftDownloadReading:false,closing:false,preparationDownloadReading:false,uploadReading:false,waveformAbort:null,gate:{active:false,poisoned:false},res,snapshot:x=>x,runtimeBinding:()=>events.push('saved-binding'),unchanged:async()=>events.push('source'),runtimeBuildUnchanged:null,custody:async()=>{events.push('custody');calls++;if((mode==='first-custody-fails'&&calls===1)||(mode==='second-custody-fails'&&calls===2))throw Error('saved custody changed');},onLock:value=>locks.push(value),onFinal:value=>final.push(value),assertCurrentArtifact:()=>events.push('legacy-binding'),readBounded:async()=>{events.push('wav-read');return wav;},LIMITS:{wavBytes:100},V3_DRAFT:'bugu.sme.web-draft/v3',sha256,setTimeout,clearTimeout};
  const wrapped="let match;runtimeBuildUnchanged=async(...args)=>{onLock(draftDownloadReading);return custody(...args);};try{\n"+branch+"\n}finally{onFinal(draftDownloadReading);}";
  if(mode.includes('fails'))await assert.rejects(execute(wrapped,deps),/saved custody changed/);
  else if(mode==='disconnected')await assert.rejects(execute(wrapped,deps),e=>e.code==='download_closed');
  else await execute(wrapped,deps);
  assert.deepEqual(final,[false],mode+' must release lock');
  if(mode==='saved'){assert.deepEqual(locks,[true,true]);assert.equal(calls,2);assert.ok(events.indexOf('custody')<events.indexOf('wav-read'));assert.ok(events.lastIndexOf('custody')>events.indexOf('wav-read'));assert.equal(events.filter(x=>x==='saved-binding').length,2);assert.equal(events.at(-1),'delivered');assert.ok(!events.includes('legacy-binding'));}
  else if(mode==='legacy'){assert.deepEqual(locks,[]);assert.equal(calls,0);assert.equal(events.filter(x=>x==='legacy-binding').length,2);assert.ok(!events.includes('saved-binding'));assert.equal(events.at(-1),'delivered');}
  else {assert.ok(!events.includes('headers'));assert.ok(!events.includes('delivered'));assert.ok(locks.every(Boolean));}
 }
});
