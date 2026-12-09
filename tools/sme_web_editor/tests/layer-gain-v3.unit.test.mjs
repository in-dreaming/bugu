import test from 'node:test';
import assert from 'node:assert/strict';
import {parseCommand,commandToPlanAction,validateDraft} from '../server.ts';
import {initialV3Plan,parseV3Plan,v3CommandToAction,v3RecoveryBinding} from '../graph_v3.ts';
import {sha256} from '../safety.ts';
const h=c=>c.repeat(64),capability={schema:'bugu.sme.layer-gain-edit/v1',min_db:-60,max_db:0,step_db:1};
const command={type:'set-layer-gain',stateId:'dawn',segmentId:'segment-dawn',layerId:'layer-dawn',expectedGainDb:-6,gainDb:-12,expectedSourceSha256:h('a'),expectedPolicySha256:h('b')};
function fixture(){const plan=initialV3Plan(h('a'),h('b'),h('c'),1),planHash=sha256(JSON.stringify(plan)+'\n');const draft={schema:'bugu.sme.web-draft/v3',base_project_sha256:h('a'),draft_sha256:h('a'),policy_sha256:h('b'),authority_sha256:h('c'),plan_sha256:planHash,document_revision:1,saved_revision:1,dirty:false,source_dirty:false,history_dirty:false,can_undo:false,can_redo:false,published:false,validation_status:'not_run',generation:0,states:['dawn','night'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,path:`audio/${id}.wav`,gain_db:-6}]})),edges:[{id:'edge',from:'dawn',to:'night'}],initial_state:'dawn',route:{state_ids:['dawn','night'],edge_ids:['edge']},script_sha256:h('d'),provenance_sha256:h('e'),route_binding_sha256:h('f'),layer_gain_edit:capability};return {plan,planHash,draft};}
test('V3 track gain is a distinct exact source/policy-bound operation, never legacy gain',()=>{
 const {draft,plan}=fixture();assert.deepEqual(parseCommand(command),command);assert.throws(()=>commandToPlanAction(command,1));
 const action=v3CommandToAction(command,draft);assert.deepEqual(action,{operation:'set_layer_gain',expected_revision:1,expected_source_sha256:h('a'),set_layer_gain:{state:'dawn',segment:'segment-dawn',layer:'layer-dawn',expected_gain_db:-6,gain_db:-12}});
 plan.actions=[action];assert.deepEqual(parseV3Plan(plan),plan);
 assert.throws(()=>v3CommandToAction({type:'gain',layerId:'layer-dawn',expectedGainDb:-6,gainDb:-12},draft));
 for(const gainDb of [-60,0])assert.equal(v3CommandToAction({...command,gainDb},draft).set_layer_gain.gain_db,gainDb);
});
test('track gain rejects missing/extra/wrongly typed fields, bounds and no-op',()=>{
 for(const key of Object.keys(command)){const bad={...command};delete bad[key];assert.throws(()=>parseCommand(bad));}
 assert.throws(()=>parseCommand({...command,extra:1}));
 for(const value of [-61,1,1.5,-0.5,NaN,Infinity,'-12',null,true])for(const field of ['expectedGainDb','gainDb'])assert.throws(()=>parseCommand({...command,[field]:value}));
 assert.throws(()=>parseCommand({...command,gainDb:-6}));
 for(const field of ['stateId','segmentId','layerId'])for(const value of ['',1,'bad\0id','界'.repeat(43)])assert.throws(()=>parseCommand({...command,[field]:value}));
});
test('track gain rejects stale identities and absent/unsupported native capability without touching the draft',()=>{
 const {draft}=fixture(),before=JSON.stringify(draft);
 for(const patch of [{stateId:'night'},{segmentId:'segment-night'},{layerId:'layer-night'},{expectedGainDb:-7},{expectedSourceSha256:h('9')},{expectedPolicySha256:h('9')}])assert.throws(()=>v3CommandToAction({...command,...patch},draft));
 for(const layer_gain_edit of [undefined,null,{}, {...capability,schema:'other'},{...capability,min_db:-80},{...capability,step_db:0.5}])assert.throws(()=>v3CommandToAction(command,{...draft,layer_gain_edit}));
 for(const extension of ['stinger_overlay','fixed_sidechain'])assert.throws(()=>v3CommandToAction(command,{...draft,[extension]:{}}));
 assert.equal(JSON.stringify(draft),before);
});
test('durable plans retain gain actions and reject malformed/mixed payloads',()=>{
 const {draft,plan}=fixture();plan.actions=[v3CommandToAction(command,draft)];
 for(const mutate of [p=>delete p.actions[0].set_layer_gain.layer,p=>p.actions[0].set_layer_gain.extra=true,p=>p.actions[0].set_layer_gain.gain_db=-6,p=>p.actions[0].set_layer_gain.expected_gain_db='-6',p=>p.actions[0].set_layer_gain.gain_db=-61,p=>p.actions[0].retarget={},p=>p.actions[0].operation='gain']){const bad=structuredClone(plan);mutate(bad);assert.throws(()=>parseV3Plan(bad));}
 const changed=structuredClone(draft);changed.states[0].layers[0].gain_db=-12;
 assert.notEqual(v3RecoveryBinding(changed).graphHash,v3RecoveryBinding(draft).graphHash);
});
test('native gain capability is optional for old tools but exact and range checked when present',()=>{
 const {draft,plan,planHash}=fixture();assert.equal(validateDraft(draft,plan,planHash),draft);const old={...draft};delete old.layer_gain_edit;assert.equal(validateDraft(old,plan,planHash),old);
 for(const layer_gain_edit of [null,{}, {...capability,extra:1},{...capability,min_db:-80},{...capability,max_db:6},{...capability,step_db:2},{...capability,schema:'other'}])assert.throws(()=>validateDraft({...draft,layer_gain_edit},plan,planHash));
 for(const gain_db of [-61,1,-0.5]){const bad=structuredClone(draft);bad.states[0].layers[0].gain_db=gain_db;assert.throws(()=>validateDraft(bad,plan,planHash));}
});
