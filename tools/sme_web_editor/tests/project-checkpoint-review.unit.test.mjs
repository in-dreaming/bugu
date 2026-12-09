/** Independent synthetic wire review only, not native/PCM qualification. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {CHECKPOINT_SCHEMA,validateCheckpointReceipt,validateCheckpointReopened,checkpointHistoryActions} from '../project_checkpoint.ts';
import {sha256} from '../safety.ts';
const h=n=>String(n).repeat(64);
function fixture(count=63,pending=1){
 const plan={schema:'bugu.sme.scene-edit/v3',expected_project_sha256:h(1),expected_policy_sha256:h(2),expected_provenance_sha256:h(3),expected_revision:count+1,actions:Array.from({length:pending},()=>({operation:'undo'}))};
 const text=JSON.stringify(plan)+'\n';
 const draft={schema:'bugu.sme.web-draft/v3',saved_revision:count+1,document_revision:count+pending+1,generation:8,draft_sha256:h(4),policy_sha256:h(2),states:[{id:'a',layers:[{id:'l',gain_db:-12,path:'media/a.wav'}]}],edges:[{id:'e',from:'a',to:'b'}],initial_state:'a',route:{state_ids:['a','b'],edge_ids:['e']},author_layout:{a:{x:10,y:20}},cue_timing:{a:2881},script_sha256:h(6),provenance_sha256:h(7),route_binding_sha256:h(8)};
 const receipt={schema:CHECKPOINT_SCHEMA,original_modified:false,history_reset:true,old_history_migrated:false,project_published:true,before_project_sha256:h(1),before_policy_sha256:h(2),before_provenance_sha256:h(3),before_journal_sha256:h(5),plan_sha256:sha256(text),current_project_sha256:h(4),after_project_sha256:h(4),after_policy_sha256:h(2),after_provenance_sha256:h(9),after_journal_sha256:h(0),saved_revision:count+1,current_revision:count+pending+1,source_generation:8,source_history_actions:count,plan_actions:pending,final_revision:1,generation:0,history_actions:0,can_undo:false,can_redo:false};
 const next={...structuredClone(draft),dirty:false,source_dirty:false,history_dirty:false,can_undo:false,can_redo:false,document_revision:1,saved_revision:1,generation:0,base_project_sha256:h(4),authority_sha256:h(9)};
 return {plan,text,draft,receipt,next,count};
}
function check(f,r=f.receipt){return validateCheckpointReceipt(r,f.draft,f.plan,f.text,h(5),f.count);}
test('review: checkpoint receipt supports exact generation8/history64 and pending63+1 boundaries',()=>{for(const [count,pending] of [[64,0],[63,1],[0,0]]){const f=fixture(count,pending);check(f);validateCheckpointReopened(f.next,f.draft,f.receipt);}});
test('review: every receipt identity, reset flag and counter mutation is rejected',()=>{
 const f=fixture();for(const [key,value] of Object.entries(f.receipt)){const changed=['after_provenance_sha256','after_journal_sha256'].includes(key)?'invalid':typeof value==='boolean'?!value:typeof value==='number'?value+1:value==='bugu.sme.graph-checkpoint-result/v1'?'wrong':h('a');assert.throws(()=>check(f,{...f.receipt,[key]:changed}),key);}
});
test('review: source-history receipt count cannot be plausible but wrong',()=>{const f=fixture();for(const n of [0,62,64,-1,65,63.5,'63',null])assert.throws(()=>check(f,{...f.receipt,source_history_actions:n}));});
test('review: reset reopen rejects graph, gain, source, Cue, layout and history drift',()=>{
 const f=fixture();const changes={states:[],edges:[],initial_state:'b',route:{state_ids:['a'],edge_ids:[]},author_layout:{a:{x:11,y:20}},cue_timing:{a:2880},policy_sha256:h('a'),script_sha256:h('a'),provenance_sha256:h('a'),route_binding_sha256:h('a'),draft_sha256:h('a'),base_project_sha256:h('a'),authority_sha256:h('a'),generation:1,document_revision:2,saved_revision:2,dirty:true,source_dirty:true,history_dirty:true,can_undo:true,can_redo:true,stinger_overlay:{},fixed_sidechain:{}};
 for(const [key,value] of Object.entries(changes))assert.throws(()=>validateCheckpointReopened({...f.next,[key]:value},f.draft,f.receipt),key);
 const altered=structuredClone(f.next);altered.states[0].layers[0].gain_db=-6;assert.throws(()=>validateCheckpointReopened(altered,f.draft,f.receipt));
});
test('review: history-only source equality does not preserve old undo/redo or old revision',()=>{const f=fixture();f.draft.draft_sha256=h(1);f.receipt.current_project_sha256=h(1);f.receipt.after_project_sha256=h(1);f.next.draft_sha256=h(1);f.next.base_project_sha256=h(1);check(f);validateCheckpointReopened(f.next,f.draft,f.receipt);assert.throws(()=>validateCheckpointReopened({...f.next,can_redo:true},f.draft,f.receipt));});
test('review: saved journal actions count includes undo/redo and empty generations',()=>{const generations=[[],[{operation:'undo'},{operation:'redo'}],Array(62).fill({operation:'set_layer_gain'})].map(actions=>({plan:JSON.stringify({actions})}));assert.equal(checkpointHistoryActions(Buffer.from(JSON.stringify({schema:'bugu.sme.graph-project-history/v3',generations}))),64);});

import path from 'node:path';
import {mkdir,writeFile} from 'node:fs/promises';
import {loadCatalog,parseDurable,RESTART_SCHEMA} from '../restart.ts';
import {fixtureDirectory} from './test-helpers.mjs';
const instance='11111111-1111-1111-1111-111111111111',sid='22222222-2222-2222-2222-222222222222',oid='33333333-3333-3333-3333-333333333333';
async function catalogFixture(){const root=await fixtureDirectory('checkpoint-review');await mkdir(path.join(root,'sessions'));await mkdir(path.join(root,'operations'));await writeFile(path.join(root,'owner.json'),JSON.stringify({recoverySchema:RESTART_SCHEMA,instanceId:instance,pid:process.pid}));await writeFile(path.join(root,'shutdown.json'),JSON.stringify({schema:RESTART_SCHEMA,instanceId:instance,clean:true}));return root;}
test('review: inherited unresolved checkpoint cannot regain admission next server generation',async()=>{const root=await catalogFixture();await writeFile(path.join(root,'imported-recovery.json'),JSON.stringify({schema:RESTART_SCHEMA,issues:[{code:'prior_checkpoint_unregistered',operationId:oid}]}));assert.equal((await loadCatalog(root)).view.status,'blocked');});
test('review: failed checkpoint cannot register candidate when publication mirrors are absent',async()=>{
 const root=await catalogFixture();await mkdir(path.join(root,'operations',oid));await writeFile(path.join(root,'operations',oid,'operation.json'),JSON.stringify({id:oid,kind:'checkpoint',status:'failed',phase:'failed',receiptStatus:'persisted',sessionId:sid}));
 const f=fixture(0,0),snapshot={id:sid,revision:1,draft:f.next};const snapshotText=JSON.stringify(snapshot);
 const plan={schema:'bugu.sme.scene-edit/v3',expected_project_sha256:f.next.draft_sha256,expected_policy_sha256:f.next.policy_sha256,expected_provenance_sha256:f.next.authority_sha256,expected_revision:1,actions:[]};
 const state={schema:RESTART_SCHEMA,instanceId:instance,sessionId:sid,project:{id:'new-project',name:'Copy',path:path.join(root,'operations',oid,'checkpoint-project'),seal:h(1),baseHash:f.next.draft_sha256,planSchema:plan.schema,derived:true},revision:1,snapshotHash:sha256(snapshotText),draftHash:f.next.draft_sha256,dirty:false,generation:0,operationId:null,plan,v3:{policyHash:f.next.policy_sha256,authorityHash:f.next.authority_sha256,savedRevision:1,documentRevision:1,canUndo:false,canRedo:false,routeBindingHash:h(8),scriptHash:h(6),provenanceHash:h(7),graphHash:h(2)}};
 parseDurable(state,root,instance);
 await writeFile(path.join(root,'sessions',sid+'.json'),snapshotText);await writeFile(path.join(root,'sessions',sid+'.restart.json'),JSON.stringify(state));
 let rejected=false;try{const result=await loadCatalog(root);rejected=result.view.status==='blocked'||result.view.candidates.length===0;}catch{rejected=true;}assert.equal(rejected,true);
});

import {scanTree} from '../safety.ts';
async function successfulCatalogFixture(){
 const root=await catalogFixture(),dir=path.join(root,'operations',oid);await mkdir(dir);const input=path.join(dir,'input-project'),output=path.join(dir,'checkpoint-project');
 const source='saved source',current='draft source',policy='policy',authority='old authority',newAuthority='new authority';const journal=JSON.stringify({schema:'bugu.sme.graph-project-history/v3',generations:[]}),newJournal='new journal';
 for(const [folder,values] of [[input,{'project.toml':source,'author-spec.json':policy,'source-provenance-v3.json':authority,'.sme-v3-history/journal.json':journal}],[output,{'project.toml':current,'author-spec.json':policy,'source-provenance-v3.json':newAuthority,'.sme-v3-history/journal.json':newJournal}]]){await mkdir(path.join(folder,'.sme-v3-history'),{recursive:true});for(const [name,value] of Object.entries(values))await writeFile(path.join(folder,name),value);}
 const f=fixture(0,0);Object.assign(f.plan,{expected_project_sha256:sha256(source),expected_policy_sha256:sha256(policy),expected_provenance_sha256:sha256(authority)});f.text=JSON.stringify(f.plan)+'\n';Object.assign(f.draft,{draft_sha256:sha256(current),policy_sha256:sha256(policy),plan_sha256:sha256(f.text)});Object.assign(f.receipt,{before_project_sha256:sha256(source),before_policy_sha256:sha256(policy),before_provenance_sha256:sha256(authority),before_journal_sha256:sha256(journal),plan_sha256:sha256(f.text),current_project_sha256:sha256(current),after_project_sha256:sha256(current),after_policy_sha256:sha256(policy),after_provenance_sha256:sha256(newAuthority),after_journal_sha256:sha256(newJournal)});Object.assign(f.next,{draft_sha256:sha256(current),base_project_sha256:sha256(current),policy_sha256:sha256(policy),authority_sha256:sha256(newAuthority)});
 const prior={id:sid,revision:1,projectId:'old',draft:f.draft},location=`operations/${oid}/checkpoint-project`,next={id:sid,revision:2,projectId:'copy',projectLocation:location,actionCount:0,artifact:null,draft:f.next};
 const publication={receiptId:oid,outputId:'44444444-4444-4444-4444-444444444444',purpose:'checkpoint',status:'observed',registered:true,outputRelativePath:location,receiptRelativePath:`operations/${oid}/publication.json`,beforeSha256:f.receipt.before_project_sha256,afterSha256:f.receipt.after_project_sha256,planSha256:f.receipt.plan_sha256};
 const op={id:oid,kind:'checkpoint',status:'succeeded',phase:'complete',receiptStatus:'persisted',sessionId:sid,session:next,project:{id:'copy',derived:true,location},publication};
 const seal=(await scanTree(input,32*1024*1024)).hash,intent={schema:'bugu.sme.web-checkpoint-intent/v1',operationId:oid,instanceId:instance,request:{requestId:'request',name:'Copy',expectedRevision:1,expectedDraftSha256:f.draft.draft_sha256,expectedPlanSha256:f.draft.plan_sha256,acknowledged:true},session:prior,draft:f.draft,plan:f.plan,planSha256:sha256(f.text),originalProject:{id:'old',path:'/tmp/original',seal},beforeJournalSha256:sha256(journal),sourceHistoryActions:0,capturedSeal:seal};
 for(const [name,value] of Object.entries({'operation.json':op,'checkpoint-intent.json':intent,'checkpoint-receipt.json':f.receipt,'publication.json':{...publication,receipt:f.receipt}}))await writeFile(path.join(dir,name),JSON.stringify(value));await writeFile(path.join(dir,'checkpoint-plan.json'),f.text);
 const state={schema:RESTART_SCHEMA,instanceId:instance,sessionId:sid,project:{id:'copy',name:'Copy',path:output,seal:(await scanTree(output,32*1024*1024)).hash,baseHash:f.next.draft_sha256,planSchema:f.plan.schema,derived:true},revision:2,snapshotHash:sha256(JSON.stringify(next)),draftHash:f.next.draft_sha256,dirty:false,generation:0,operationId:null,plan:{...f.plan,expected_project_sha256:f.next.draft_sha256,expected_provenance_sha256:f.next.authority_sha256},v3:{policyHash:f.next.policy_sha256,authorityHash:f.next.authority_sha256,savedRevision:1,documentRevision:1,canUndo:false,canRedo:false,routeBindingHash:h(8),scriptHash:h(6),provenanceHash:h(7),graphHash:h(2)}};
 const save=async()=>{parseDurable(state,root,instance);await writeFile(path.join(root,'sessions',sid+'.json'),JSON.stringify(next));await writeFile(path.join(root,'sessions',sid+'.restart.json'),JSON.stringify(state));};await save();return {root,state,next,save};
}
test('review: successful checkpoint exact candidate is available but same-hash path substitution is not',async()=>{const f=await successfulCatalogFixture();assert.equal((await loadCatalog(f.root)).view.candidates.length,1);f.state.project.path=path.join(f.root,'operations',oid,'unrelated-project');await f.save();assert.equal((await loadCatalog(f.root)).view.candidates.length,0);});
test('review: successful checkpoint may be explicitly opened as another legitimate session',async()=>{
 const f=await successfulCatalogFixture(),other='55555555-5555-5555-5555-555555555555';const next={...f.next,id:other,revision:1},state={...f.state,sessionId:other,revision:1,snapshotHash:sha256(JSON.stringify(next))};
 await writeFile(path.join(f.root,'sessions',other+'.json'),JSON.stringify(next));await writeFile(path.join(f.root,'sessions',other+'.restart.json'),JSON.stringify(state));const catalog=await loadCatalog(f.root);assert.ok(catalog.view.candidates.some(c=>c.id===other));
});
test('review: receipt schema is exact, missing/extra and coercible field types fail closed',()=>{
 const f=fixture();for(const key of Object.keys(f.receipt)){const missing={...f.receipt};delete missing[key];assert.throws(()=>check(f,missing),key);}
 for(const extra of ['route','path','runtime_qualified','old_history_archive','unknown'])assert.throws(()=>check(f,{...f.receipt,[extra]:null}),extra);
 for(const [key,value] of Object.entries(f.receipt))if(typeof value==='boolean'||typeof value==='number')for(const bad of [String(value),null,[],{}])assert.throws(()=>check(f,{...f.receipt,[key]:bad}),key);
});

test('checkpoint reopen preserves constant timing and separate graph capabilities exactly',async()=>{
 const {constantTempoFacts}=await import('../constant_tempo.ts');
 for(const bpm of [120,125,128,144,150]){
  const f=fixture();delete f.draft.cue_timing;delete f.next.cue_timing;
  const capabilities={constant_tempo:constantTempoFacts(bpm),constant_tempo_edit:{schema:'bugu.sme.constant-tempo-edit/v1'},constant_tempo_checkpoint:{schema:'bugu.sme.constant-tempo-checkpoint/v1'},initial_state_edit:{schema:'bugu.sme.initial-state-edit/v1'}};
  Object.assign(f.draft,structuredClone(capabilities));Object.assign(f.next,structuredClone(capabilities));
  check(f);validateCheckpointReopened(f.next,f.draft,f.receipt);
  for(const key of Object.keys(capabilities)){const next=structuredClone(f.next);delete next[key];assert.throws(()=>validateCheckpointReopened(next,f.draft,f.receipt),key);}
  assert.throws(()=>validateCheckpointReopened({...f.next,constant_tempo:constantTempoFacts(bpm===150?128:150)},f.draft,f.receipt));
 }
});
