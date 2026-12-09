import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import { mkdir, writeFile, readFile, symlink } from 'node:fs/promises';
import { RESTART_SCHEMA, parseDurable, loadCatalog, verifyCatalog } from '../restart.ts';
import { parseStartupConfig } from '../config.ts';
import { fixtureDirectory, apiError } from './test-helpers.mjs';
import { sha256 } from '../safety.ts';
const instance='11111111-1111-1111-1111-111111111111';
const session='22222222-2222-2222-2222-222222222222';
const operation='33333333-3333-3333-3333-333333333333';
function state(){return {schema:RESTART_SCHEMA,instanceId:instance,sessionId:session,project:{id:'original',name:'Original',path:'/tmp/original',seal:'a'.repeat(64),baseHash:'b'.repeat(64),derived:false},revision:2,snapshotHash:sha256('snapshot'),draftHash:'c'.repeat(64),dirty:true,generation:0,operationId:null,plan:{schema:'bugu.sme.scene-edit/v1',expected_project_sha256:'b'.repeat(64),actions:[{operation:'gain',document_id:1,expected_revision:1,swap:null,gain:{layer:'layer-0',expected_gain_db:0,gain_db:-12}},{operation:'save',document_id:1,expected_revision:2,swap:null}]}};}
async function fixture({retired=true,op=null}={}){
 const root=await fixtureDirectory('restart');await mkdir(path.join(root,'sessions'));await mkdir(path.join(root,'operations'));
 await writeFile(path.join(root,'owner.json'),JSON.stringify({recoverySchema:RESTART_SCHEMA,instanceId:instance,pid:process.pid}));
 if(retired)await writeFile(path.join(root,'shutdown.json'),JSON.stringify({schema:RESTART_SCHEMA,instanceId:instance,clean:true}));
 await writeFile(path.join(root,'sessions',`${session}.json`),'snapshot');
 await writeFile(path.join(root,'sessions',`${session}.restart.json`),JSON.stringify(state()));
 if(op){await mkdir(path.join(root,'operations',operation));await writeFile(path.join(root,'operations',operation,'operation.json'),JSON.stringify({id:operation,status:'failed',receiptStatus:'persisted',phase:'failed',...op}));}
 return root;
}
test('versioned draft parses without trusting arbitrary serialized source text',()=>{
 const parsed=parseDurable(state(),'/tmp/retired',instance);assert.equal(parsed.plan.actions[0].gain.gain_db,-12);assert.equal(parsed.project.id,'original');
});
test('unknown versions owners and extra fields are rejected',()=>{
 for(const patch of [{schema:'future'},{instanceId:'another'},{source:'pretend TOML'}])assert.throws(()=>parseDurable({...state(),...patch},'/tmp/retired',instance));
});
test('unsafe or out-of-root derived paths cannot become recovery capabilities',()=>{
 for(const location of ['/tmp/outside','/tmp/retired/../outside','relative']){const s=state();s.project={...s.project,derived:true,path:location};assert.throws(()=>parseDurable(s,'/tmp/retired',instance));}
});
test('recovery plan must contain only ordered edits plus one final inert save marker',()=>{
 for(const mutation of [p=>p.actions[0].operation='save',p=>p.actions[1].operation='undo',p=>p.actions[0].expected_revision=2,p=>p.actions[0].gain.gain_db=1,p=>p.actions[0].gain.gain_db=-12.5,p=>p.actions.push(p.actions[1]),p=>p.actions[0].path='/tmp/write']){const s=state();mutation(s.plan);assert.throws(()=>parseDurable(s,'/tmp/retired',instance));}
});
test('clean retired owner permits explicit candidates while current owner does not',async()=>{
 const ready=await loadCatalog(await fixture());assert.equal(ready.view.candidates.length,1);assert.equal(ready.view.candidates[0].blocked,false);
 await assert.rejects(loadCatalog(await fixture({retired:false})),apiError('recovery_owner_active'));
});
test('snapshot-envelope mismatch is quarantined without deleting either file',async()=>{
 const root=await fixture();await writeFile(path.join(root,'sessions',`${session}.json`),'newer snapshot');
 const catalog=await loadCatalog(root);assert.equal(catalog.view.candidates.length,0);assert.equal(catalog.view.issues[0].code,'prior_session_invalid');assert.equal(await readFile(path.join(root,'sessions',`${session}.json`),'utf8'),'newer snapshot');
});
test('interrupted operation blocks replay and preserves explicit unknown publication',async()=>{
 const catalog=await loadCatalog(await fixture({op:{status:'running',receiptStatus:'pending',publication:{status:'unknown'}}}));
 assert.equal(catalog.view.status,'blocked');assert.equal(catalog.view.candidates[0].blocked,true);
 assert.deepEqual(catalog.view.issues.map(x=>x.code),['prior_operation_unresolved','prior_receipt_unconfirmed','prior_publication_unknown']);
});
test('terminal publication uncertainty is reported without auto publication or retry',async()=>{
 const catalog=await loadCatalog(await fixture({op:{publication:{status:'unknown'}}}));
 assert.deepEqual(catalog.view.issues,[{code:'prior_publication_unknown',operationId:operation}]);
 assert.equal(catalog.view.candidates[0].blocked,false);
});
test('retained warnings survive another service generation',async()=>{
 const root=await fixture();await writeFile(path.join(root,'imported-recovery.json'),JSON.stringify({schema:RESTART_SCHEMA,issues:[{code:'prior_publication_unknown',operationId:operation}]}));
 assert.deepEqual((await loadCatalog(root)).view.issues,[{code:'prior_publication_unknown',operationId:operation}]);
});
test('metadata mutation after discovery prevents replay',async()=>{
 const root=await fixture();const catalog=await loadCatalog(root);await writeFile(path.join(root,'sessions',`${session}.json`),'changed');await assert.rejects(verifyCatalog(catalog),apiError('recovery_changed',409));
});
test('symlinked state file is not followed',async()=>{
 const root=await fixture();const other=await fixtureDirectory('restart-link');await writeFile(path.join(other,'bytes'),'anything');
 const name='44444444-4444-4444-4444-444444444444.restart.json';await symlink(path.join(other,'bytes'),path.join(root,'sessions',name));await assert.rejects(loadCatalog(root),apiError('unsafe_path'));
});
test('missing operation receipt fails closed rather than assuming no job ran',async()=>{
 const root=await fixture();await mkdir(path.join(root,'operations',operation));await assert.rejects(loadCatalog(root));
});

test('unconfirmed final receipt blocks import of a possibly obsolete draft',async()=>{
 const catalog=await loadCatalog(await fixture({op:{status:'succeeded',receiptStatus:'failed'}}));assert.equal(catalog.view.status,'blocked');assert.equal(catalog.view.candidates[0].blocked,true);
});
test('older snapshot pair is refused when latest operation proves a newer revision',async()=>{
 const catalog=await loadCatalog(await fixture({op:{status:'succeeded',session:{id:session,revision:3,draft:{draft_sha256:'d'.repeat(64)}}}}));assert.equal(catalog.view.candidates.length,0);assert.equal(catalog.view.issues.at(-1).code,'prior_session_invalid');
});

test('persisted expected old gain follows finite f32 protocol rather than new-value range',()=>{
 for(const value of [0.5,1,-61]){const s=state();s.plan.actions[0].gain.expected_gain_db=value;assert.equal(parseDurable(s,'/tmp/retired',instance).plan.actions[0].gain.expected_gain_db,value);}
 for(const value of [null,'0',Infinity,NaN]){const s=state();s.plan.actions[0].gain.expected_gain_db=value;assert.throws(()=>parseDurable(s,'/tmp/retired',instance));}
});

test('restart retains complete track exchange bindings and rejects mixed or incomplete payloads',()=>{
 const s=state();s.plan.actions[0]={operation:'exchange',document_id:1,expected_revision:1,swap:null,exchange:{layer_a:'a',layer_b:'b',expected_segment_a:'scene-a',expected_segment_b:'scene-b'}};
 assert.deepEqual(parseDurable(s,'/tmp/retired',instance).plan.actions[0],s.plan.actions[0]);
 for(const mutate of [a=>delete a.exchange.expected_segment_a,a=>a.exchange.extra=true,a=>a.gain={layer:'a',expected_gain_db:0,gain_db:-12},a=>a.operation='undo']){
  const copy=structuredClone(s);mutate(copy.plan.actions[0]);assert.throws(()=>parseDurable(copy,'/tmp/retired',instance));
 }
});

test('independent publication marker survives kill before operation envelope update',async()=>{
 const root=await fixture({op:{status:'running',receiptStatus:'pending'}});
 await writeFile(path.join(root,'operations',operation,'publication.json'),JSON.stringify({receiptId:operation,status:'unknown'}));
 const catalog=await loadCatalog(root);assert.equal(catalog.view.status,'blocked');assert.ok(catalog.view.issues.some(i=>i.code==='prior_publication_unknown'&&i.operationId===operation));
 const frozen=catalog.fingerprint;await writeFile(path.join(root,'operations',operation,'publication.json'),JSON.stringify({receiptId:operation,status:'observed'}));assert.notEqual((await loadCatalog(root)).fingerprint,frozen);await assert.rejects(verifyCatalog(catalog),apiError('recovery_changed',409));
});
test('mismatched or malformed independent publication markers fail closed',async()=>{
 for(const marker of [{receiptId:session,status:'unknown'},{receiptId:operation,status:'invented'}]){
  const root=await fixture({op:{status:'running',receiptStatus:'pending'}});await writeFile(path.join(root,'operations',operation,'publication.json'),JSON.stringify(marker));await assert.rejects(loadCatalog(root));
 }
});

test('legacy records are only V1; explicit capability must agree with the plan',()=>{
 const old=state();assert.equal(parseDurable(old,'/tmp/retired',instance).project.planSchema,'bugu.sme.scene-edit/v1');
 for(const mutate of [s=>s.plan.schema='bugu.sme.scene-edit/v2',s=>s.project.planSchema='future',s=>s.project.planSchema='bugu.sme.scene-edit/v2']){
  const s=state();mutate(s);assert.throws(()=>parseDurable(s,'/tmp/retired',instance));
 }
});
test('V2 restart preserves strict add/remove membership bindings without V1 upgrade',()=>{
 const s=state();s.project.planSchema=s.plan.schema='bugu.sme.scene-edit/v2';
 const add={operation:'add_track',document_id:1,expected_revision:1,swap:null,add_track:{layer:'new',segment:'scene',sound:'unused',expected_layer_count:2}};
 const remove={operation:'remove_track',document_id:1,expected_revision:1,swap:null,remove_track:{layer:'old',expected_segment:'scene',expected_sound:'sound'}};
 for(const action of [add,remove]){
  s.plan.actions[0]=action;assert.deepEqual(parseDurable(s,'/tmp/retired',instance).plan.actions[0],action);
  const v1=structuredClone(s);v1.project.planSchema=v1.plan.schema='bugu.sme.scene-edit/v1';assert.throws(()=>parseDurable(v1,'/tmp/retired',instance));
  const mixed=structuredClone(s);mixed.plan.actions[0].gain={layer:'old',expected_gain_db:0,gain_db:-12};assert.throws(()=>parseDurable(mixed,'/tmp/retired',instance));
 }
 s.plan.actions[0]=add;
 for(const count of [0,4,1.5,'2']){const x=structuredClone(s);x.plan.actions[0].add_track.expected_layer_count=count;assert.throws(()=>parseDurable(x,'/tmp/retired',instance));}
 for(const key of ['layer','segment','sound','expected_layer_count']){const x=structuredClone(s);delete x.plan.actions[0].add_track[key];assert.throws(()=>parseDurable(x,'/tmp/retired',instance));}
 for(const key of ['layer','expected_segment','expected_sound']){const x=structuredClone(s);x.plan.actions[0]=structuredClone(remove);delete x.plan.actions[0].remove_track[key];assert.throws(()=>parseDurable(x,'/tmp/retired',instance));}
});
