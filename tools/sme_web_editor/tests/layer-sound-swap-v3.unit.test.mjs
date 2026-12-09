import test from 'node:test';
import assert from 'node:assert/strict';
import {parseCommand,commandToPlanAction,validateDraft} from '../server.ts';
import {initialV3Plan,parseV3Plan,v3CommandToAction,v3RecoveryBinding} from '../graph_v3.ts';
import {sha256} from '../safety.ts';
const h=c=>c.repeat(64),capability={schema:'bugu.sme.layer-sound-swap/v1',different_states:true};
const command={type:'swap-layer-sounds',stateAId:'dawn',segmentAId:'segment-dawn',layerAId:'layer-dawn',expectedSoundAId:'sound-dawn',stateBId:'night',segmentBId:'segment-night',layerBId:'layer-night',expectedSoundBId:'sound-night',expectedSourceSha256:h('a'),expectedPolicySha256:h('b')};
function fixture(){const plan=initialV3Plan(h('a'),h('b'),h('c'),1),planHash=sha256(JSON.stringify(plan)+'\n');const draft={schema:'bugu.sme.web-draft/v3',base_project_sha256:h('a'),draft_sha256:h('a'),policy_sha256:h('b'),authority_sha256:h('c'),plan_sha256:planHash,document_revision:1,saved_revision:1,dirty:false,source_dirty:false,history_dirty:false,can_undo:false,can_redo:false,published:false,validation_status:'not_run',generation:0,states:['dawn','night'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,path:`audio/${id}.wav`,gain_db:-6}]})),edges:[{id:'edge',from:'dawn',to:'night'}],initial_state:'dawn',route:{state_ids:['dawn','night'],edge_ids:['edge']},script_sha256:h('d'),provenance_sha256:h('e'),route_binding_sha256:h('f'),layer_sound_swap:capability};return {plan,planHash,draft};}

test('paired sound swap has exact source-bound native payload and one durable history action',()=>{
 const {draft,plan}=fixture(),before=JSON.stringify(draft);assert.deepEqual(parseCommand(command),command);assert.throws(()=>commandToPlanAction(command,1));
 const action=v3CommandToAction(command,draft);assert.deepEqual(action,{operation:'swap_layer_sounds',expected_revision:1,expected_source_sha256:h('a'),swap_layer_sounds:{state_a:'dawn',segment_a:'segment-dawn',layer_a:'layer-dawn',expected_sound_a:'sound-dawn',state_b:'night',segment_b:'segment-night',layer_b:'layer-night',expected_sound_b:'sound-night'}});
 plan.actions=[action];assert.deepEqual(parseV3Plan(plan),plan);assert.equal(plan.actions.length,1);assert.equal(JSON.stringify(draft),before);
 assert.throws(()=>v3CommandToAction({type:'swap',layerAId:'layer-dawn',layerBId:'layer-night',expectedSoundAId:'sound-dawn',expectedSoundBId:'sound-night'},draft));
});
test('swap rejects missing, extra, wrong type, duplicate pair and stale fields',()=>{
 for(const key of Object.keys(command)){const bad={...command};delete bad[key];assert.throws(()=>parseCommand(bad));}
 assert.throws(()=>parseCommand({...command,extra:1}));
 for(const field of ['stateAId','segmentAId','layerAId','expectedSoundAId','stateBId','segmentBId','layerBId','expectedSoundBId'])for(const value of ['',1,null,true,'bad\0id','界'.repeat(43)])assert.throws(()=>parseCommand({...command,[field]:value}));
 for(const patch of [{stateBId:'dawn'},{layerBId:'layer-dawn'},{expectedSoundBId:'sound-dawn'}])assert.throws(()=>parseCommand({...command,...patch}),{code:'invalid_sound_swap'});
 const {draft}=fixture();
 for(const patch of [{stateAId:'absent'},{segmentAId:'absent'},{layerAId:'absent'},{stateBId:'absent'},{segmentBId:'absent'},{layerBId:'absent'}])assert.throws(()=>v3CommandToAction({...command,...patch},draft),{code:'stale_layer'});
 for(const patch of [{expectedSoundAId:'absent'},{expectedSoundBId:'absent'}])assert.throws(()=>v3CommandToAction({...command,...patch},draft),{code:'stale_layer_sound'});
 for(const patch of [{expectedSourceSha256:h('9')},{expectedPolicySha256:h('9')}])assert.throws(()=>v3CommandToAction({...command,...patch},draft),{code:'stale_graph'});
});
test('old native and composed profiles stay read-only; exact capability is optional in draft',()=>{
 const {draft,plan,planHash}=fixture();assert.equal(validateDraft(draft,plan,planHash),draft);
 const old={...draft};delete old.layer_sound_swap;assert.equal(validateDraft(old,plan,planHash),old);assert.throws(()=>v3CommandToAction(command,old));
 for(const layer_sound_swap of [null,{}, {...capability,extra:1},{...capability,schema:'other'},{...capability,different_states:false},{...capability,different_states:1}])assert.throws(()=>validateDraft({...draft,layer_sound_swap},plan,planHash));
 for(const layer_sound_swap of [undefined,null,{}, {...capability,schema:'other'},{...capability,different_states:false}])assert.throws(()=>v3CommandToAction(command,{...draft,layer_sound_swap}));
 for(const extension of ['stinger_overlay','fixed_sidechain'])assert.throws(()=>v3CommandToAction(command,{...draft,[extension]:{}}));
});
test('recovery retains exact swaps and rejects mixed payloads; sound changes bind recovery',()=>{
 const {draft,plan}=fixture();plan.actions=[v3CommandToAction(command,draft)];
 for(const mutate of [p=>delete p.actions[0].swap_layer_sounds.layer_a,p=>p.actions[0].swap_layer_sounds.extra=true,p=>p.actions[0].swap_layer_sounds.state_b='dawn',p=>p.actions[0].swap_layer_sounds.layer_b='layer-dawn',p=>p.actions[0].swap_layer_sounds.expected_sound_b='sound-dawn',p=>p.actions[0].swap_layer_sounds.expected_sound_a=2,p=>p.actions[0].set_layer_gain={},p=>p.actions[0].operation='swap']){const bad=structuredClone(plan);mutate(bad);assert.throws(()=>parseV3Plan(bad));}
 const changed=structuredClone(draft);[changed.states[0].layers[0].sound_id,changed.states[1].layers[0].sound_id]=[changed.states[1].layers[0].sound_id,changed.states[0].layers[0].sound_id];assert.notEqual(v3RecoveryBinding(changed).graphHash,v3RecoveryBinding(draft).graphHash);
 draft.states[0].layers[0].gain_db=-12;const before=JSON.stringify(draft);v3CommandToAction(command,draft);assert.equal(JSON.stringify(draft),before);
});
