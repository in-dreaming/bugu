import test from 'node:test';
import assert from 'node:assert/strict';
import {parseCommand,commandToPlanAction,validateDraft} from '../server.ts';
import {initialV3Plan,parseV3Plan,v3CommandToAction,v3RecoveryBinding} from '../graph_v3.ts';
import {sha256} from '../safety.ts';
const h=c=>c.repeat(64),capability={schema:'bugu.sme.initial-state-edit/v1'};
const command={type:'set-initial-state',expectedInitialStateId:'dawn',initialStateId:'night',expectedSourceSha256:h('a'),expectedPolicySha256:h('b')};
function fixture(){const plan=initialV3Plan(h('a'),h('b'),h('c'),1),planHash=sha256(JSON.stringify(plan)+'\n');const draft={schema:'bugu.sme.web-draft/v3',base_project_sha256:h('a'),draft_sha256:h('a'),policy_sha256:h('b'),authority_sha256:h('c'),plan_sha256:planHash,document_revision:1,saved_revision:1,dirty:false,source_dirty:false,history_dirty:false,can_undo:false,can_redo:false,published:false,validation_status:'not_run',generation:0,states:['dawn','night'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,path:`audio/${id}.wav`,gain_db:-6}]})),edges:[{id:'edge',from:'dawn',to:'night'},{id:'back',from:'night',to:'dawn'}],initial_state:'dawn',route:{state_ids:['dawn','night','dawn'],edge_ids:['edge','back']},script_sha256:h('d'),provenance_sha256:h('e'),route_binding_sha256:h('f'),initial_state_edit:capability};return {plan,planHash,draft};}
test('initial state exact source/policy bound command produces native operation and survives bounded replay',()=>{
 const {draft,plan}=fixture();assert.deepEqual(parseCommand(command),command);assert.throws(()=>commandToPlanAction(command,1));
 const action=v3CommandToAction(command,draft);assert.deepEqual(action,{operation:'set_initial_state',expected_revision:1,expected_source_sha256:h('a'),set_initial_state:{expected_initial_state:'dawn',initial_state:'night'}});
 plan.actions=[action,{operation:'undo',expected_revision:2,expected_source_sha256:h('d')},{operation:'redo',expected_revision:3,expected_source_sha256:h('a')}];assert.deepEqual(parseV3Plan(plan),plan);
});
test('initial state rejects extra, missing, coercion, invalid identity and no-op requests',()=>{
 for(const key of Object.keys(command)){const bad={...command};delete bad[key];assert.throws(()=>parseCommand(bad));}
 assert.throws(()=>parseCommand({...command,extra:1}));assert.throws(()=>parseCommand({...command,initialStateId:'dawn'}));
 for(const key of ['expectedInitialStateId','initialStateId'])for(const value of ['',1,null,true,{},'bad\0id','界'.repeat(43)])assert.throws(()=>parseCommand({...command,[key]:value}));
});
test('initial state rejects stale old/source/policy, unknown, unreachable and missing/composed capabilities without mutation',()=>{
 const {draft}=fixture(),before=JSON.stringify(draft);
 for(const patch of [{expectedInitialStateId:'unknown'},{initialStateId:'unknown'},{expectedSourceSha256:h('9')},{expectedPolicySha256:h('9')}])assert.throws(()=>v3CommandToAction({...command,...patch},draft));
 for(const initial_state_edit of [undefined,null,{}, {schema:'other'}])assert.throws(()=>v3CommandToAction(command,{...draft,initial_state_edit}));
 for(const extension of ['stinger_overlay','fixed_sidechain'])assert.throws(()=>v3CommandToAction(command,{...draft,[extension]:{}}));
 assert.throws(()=>v3CommandToAction(command,{...draft,edges:draft.edges.slice(0,1)}),/reachable/);
 assert.equal(JSON.stringify(draft),before);
});
test('durable initial-state plans reject malformed payloads and mixed operations',()=>{
 const {draft,plan}=fixture();plan.actions=[v3CommandToAction(command,draft)];
 for(const mutate of [p=>delete p.actions[0].set_initial_state.initial_state,p=>p.actions[0].set_initial_state.extra=true,p=>p.actions[0].set_initial_state.initial_state='dawn',p=>p.actions[0].set_initial_state.initial_state=1,p=>p.actions[0].retarget={},p=>p.actions[0].expected_revision=2]){const bad=structuredClone(plan);mutate(bad);assert.throws(()=>parseV3Plan(bad));}
 const changed=structuredClone(draft);changed.initial_state='night';assert.notEqual(v3RecoveryBinding(changed).graphHash,v3RecoveryBinding(draft).graphHash);
});
test('native initial-state capability remains optional but exact when advertised',()=>{
 const {draft,plan,planHash}=fixture();assert.equal(validateDraft(draft,plan,planHash),draft);const old={...draft};delete old.initial_state_edit;assert.equal(validateDraft(old,plan,planHash),old);
 for(const initial_state_edit of [null,{}, {...capability,extra:1},{schema:'other'}])assert.throws(()=>validateDraft({...draft,initial_state_edit},plan,planHash));
});
