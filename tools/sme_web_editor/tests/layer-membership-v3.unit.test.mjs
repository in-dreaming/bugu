import test from 'node:test';
import assert from 'node:assert/strict';
import {parseCommand,commandToPlanAction,validateDraft} from '../server.ts';
import {initialV3Plan,parseV3Plan,v3CommandToAction,v3RecoveryBinding} from '../graph_v3.ts';
import {sha256} from '../safety.ts';
const h=c=>c.repeat(64),binding={expectedSourceSha256:h('a'),expectedPolicySha256:h('b')};
const add={type:'add-layer',...binding,stateId:'dawn',segmentId:'segment-dawn',layerId:'new-track',soundId:'sound-3',expectedLayerCount:2};
const remove={type:'remove-layer',...binding,stateId:'dawn',segmentId:'segment-dawn',layerId:'layer-0',expectedSoundId:'sound-0',expectedGainDb:-6,expectedLayerCount:2};
function fixture(){
 const plan=initialV3Plan(h('a'),h('b'),h('c'),1),planHash=sha256(JSON.stringify(plan)+'\n');
 const draft={schema:'bugu.sme.web-draft/v3',base_project_sha256:h('a'),draft_sha256:h('a'),policy_sha256:h('b'),authority_sha256:h('c'),plan_sha256:planHash,document_revision:1,saved_revision:1,dirty:false,source_dirty:false,history_dirty:false,can_undo:false,can_redo:false,published:false,validation_status:'not_run',generation:0,states:['dawn','night'].map((id,i)=>({id,name:id,segment_id:`segment-${id}`,layers:(i?[2]:[0,1]).map(n=>({id:`layer-${n}`,name:`track ${n}`,sound_id:`sound-${n}`,sound_name:`sound ${n}`,path:`audio/${n}.wav`,gain_db:-6}))})),edges:[{id:'edge',from:'dawn',to:'night'}],initial_state:'dawn',route:{state_ids:['dawn','night'],edge_ids:['edge']},script_sha256:h('d'),provenance_sha256:h('e'),route_binding_sha256:h('f'),layer_membership_edit:{schema:'bugu.sme.layer-membership-edit/v1',min_tracks:1,max_tracks:4,max_total_tracks:16,available_sound_ids:Array.from({length:13},(_,i)=>`sound-${i+3}`)}};
 return {plan,planHash,draft};
}
test('membership commands map to exact native actions, separate from V1/V2',()=>{
 const {draft,plan}=fixture();
 for(const c of [add,remove]){assert.deepEqual(parseCommand(c),c);assert.throws(()=>commandToPlanAction(c,1));}
 assert.deepEqual(v3CommandToAction(add,draft),{operation:'add_layer',expected_revision:1,expected_source_sha256:h('a'),add_layer:{state:'dawn',segment:'segment-dawn',layer:'new-track',sound:'sound-3',expected_layer_count:2}});
 assert.deepEqual(v3CommandToAction(remove,draft),{operation:'remove_layer',expected_revision:1,expected_source_sha256:h('a'),remove_layer:{state:'dawn',segment:'segment-dawn',layer:'layer-0',expected_sound:'sound-0',expected_gain_db:-6,expected_layer_count:2}});
 for(const type of ['add-track','remove-track'])assert.throws(()=>v3CommandToAction({...add,type},draft));
 plan.actions=[v3CommandToAction(add,draft),{operation:'undo',expected_revision:2,expected_source_sha256:h('d')},{operation:'redo',expected_revision:3,expected_source_sha256:h('a')}];assert.deepEqual(parseV3Plan(plan),plan);
});
test('strict commands reject missing, additional, malformed fields and track bounds',()=>{
 for(const c of [add,remove]){
  for(const key of Object.keys(c)){const bad={...c};delete bad[key];assert.throws(()=>parseCommand(bad));}
  assert.throws(()=>parseCommand({...c,extra:1}));
  for(const expectedLayerCount of [0,5,1.5,'2',null,true,NaN,Infinity])assert.throws(()=>parseCommand({...c,expectedLayerCount}));
  for(const key of ['stateId','segmentId','layerId',c===add?'soundId':'expectedSoundId'])for(const value of ['',2,null,'bad\0id','界'.repeat(43)])assert.throws(()=>parseCommand({...c,[key]:value}));
 }
 for(const c of [add,remove])for(const key of ['layerId',c===add?'soundId':'expectedSoundId'])assert.throws(()=>parseCommand({...c,[key]:'\ud800'}));
 assert.throws(()=>parseCommand({...add,expectedLayerCount:4}));assert.throws(()=>parseCommand({...remove,expectedLayerCount:1}));
 for(const expectedGainDb of [-61,1,0.5,'-6',null,true])assert.throws(()=>parseCommand({...remove,expectedGainDb}));
});
test('current source, policy, membership, counts, sound and gain are bound without mutation',()=>{
 const {draft}=fixture(),before=JSON.stringify(draft);
 for(const c of [add,remove])for(const patch of [{stateId:'missing'},{segmentId:'segment-night'},{expectedLayerCount:3},{expectedSourceSha256:h('9')},{expectedPolicySha256:h('9')}])assert.throws(()=>v3CommandToAction({...c,...patch},draft));
 for(const patch of [{layerId:'missing'},{layerId:'layer-2'},{expectedSoundId:'sound-1'},{expectedGainDb:-7}])assert.throws(()=>v3CommandToAction({...remove,...patch},draft));
 for(const soundId of ['sound-0','unknown'])assert.throws(()=>v3CommandToAction({...add,soundId},draft));
 for(const layerId of ['dawn','segment-night','layer-2','sound-3','sound-0','edge'])assert.throws(()=>v3CommandToAction({...add,layerId},draft));
 for(const layer_membership_edit of [undefined,null,{}, {...draft.layer_membership_edit,max_tracks:5}])for(const c of [add,remove])assert.throws(()=>v3CommandToAction(c,{...draft,layer_membership_edit}));
 for(const key of ['stinger_overlay','fixed_sidechain'])for(const c of [add,remove])assert.throws(()=>v3CommandToAction(c,{...draft,[key]:{}}));
 assert.equal(JSON.stringify(draft),before);
});
test('native capability is optional but exact, with sixteen unique active plus available sounds',()=>{
 const {draft,plan,planHash}=fixture();assert.equal(validateDraft(draft,plan,planHash),draft);
 const old={...draft};delete old.layer_membership_edit;assert.equal(validateDraft(old,plan,planHash),old);
 const cap=draft.layer_membership_edit;
 for(const layer_membership_edit of [null,{}, {...cap,extra:1},{...cap,schema:'other'},{...cap,min_tracks:0},{...cap,max_tracks:5},{...cap,max_total_tracks:17},{...cap,available_sound_ids:null},{...cap,available_sound_ids:[]},{...cap,available_sound_ids:[...cap.available_sound_ids,'extra']},{...cap,available_sound_ids:cap.available_sound_ids.map((v,i)=>i===0?'sound-0':v)},{...cap,available_sound_ids:cap.available_sound_ids.map((v,i)=>i===0?'sound-4':v)}])assert.throws(()=>validateDraft({...draft,layer_membership_edit},plan,planHash));
 for(const id of ['',null,1,'bad\n','\ud800','界'.repeat(86)]){const bad=structuredClone(draft);bad.layer_membership_edit.available_sound_ids[0]=id;assert.throws(()=>validateDraft(bad,plan,planHash));}
 for(const gain_db of [-61,1,-0.5]){const bad=structuredClone(draft);bad.states[0].layers[0].gain_db=gain_db;assert.throws(()=>validateDraft(bad,plan,planHash));}
 for(const patch of [{document_revision:2},{policy_sha256:h('9')},{base_project_sha256:h('9')},{saved_revision:2}])assert.throws(()=>validateDraft({...draft,...patch},plan,planHash));
});
test('empty pool at sixteen active sounds is valid and blocks adds; duplicate active identities fail',()=>{
 const {draft,plan,planHash}=fixture();draft.states=Array.from({length:4},(_,i)=>({id:`state-${i}`,name:`state-${i}`,segment_id:`segment-${i}`,layers:Array.from({length:4},(_,j)=>({id:`layer-${i*4+j}`,name:'track',sound_id:`sound-${i*4+j}`,sound_name:'sound',path:`audio/${i*4+j}.wav`,gain_db:0}))}));draft.edges=[0,1,2].map(i=>({id:`edge-${i}`,from:`state-${i}`,to:`state-${i+1}`}));draft.initial_state='state-0';draft.route={state_ids:['state-0'],edge_ids:[]};draft.layer_membership_edit.available_sound_ids=[];
 assert.equal(validateDraft(draft,plan,planHash),draft);assert.throws(()=>v3CommandToAction({...add,stateId:'state-0',segmentId:'segment-0',expectedLayerCount:4},draft));
 draft.states[0].layers[0].sound_id='sound-1';assert.throws(()=>validateDraft(draft,plan,planHash));
});
test('durable parser preserves strict membership actions and rejects payload/revision corruption',()=>{
 for(const c of [add,remove]){
  const {draft,plan}=fixture();plan.actions=[v3CommandToAction(c,draft)];assert.deepEqual(parseV3Plan(plan),plan);const op=plan.actions[0].operation;
  for(const mutate of [p=>delete p.actions[0][op].layer,p=>p.actions[0][op].extra=true,p=>p.actions[0][op].expected_layer_count='2',p=>p.actions[0][op].expected_layer_count=op==='add_layer'?4:1,p=>p.actions[0].expected_revision=2,p=>p.actions[0].expected_source_sha256=h('9'),p=>p.actions[0].set_layer_gain={}]){const bad=structuredClone(plan);mutate(bad);assert.throws(()=>parseV3Plan(bad));}
 }
 const {draft}=fixture(),changed=structuredClone(draft);changed.states[0].layers.pop();assert.notEqual(v3RecoveryBinding(changed).graphHash,v3RecoveryBinding(draft).graphHash);
});
test('Cue profiles allow membership while visible Cue identities stay reserved',()=>{
 const {draft,plan,planHash}=fixture();draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',sample_rate:48000,ppq:960,bpm:120,frames_per_tick:25,min_tick:2880,max_tick:4608,states:draft.states.map(s=>({state:s.id,segment:s.segment_id,cue:`${s.id}-exit`,tick:3840,frame:96000}))};
 assert.equal(validateDraft(draft,plan,planHash),draft);assert.equal(v3CommandToAction(add,draft).operation,'add_layer');assert.equal(v3CommandToAction(remove,draft).operation,'remove_layer');assert.throws(()=>v3CommandToAction({...add,layerId:'dawn-exit'},draft));
 assert.equal(v3CommandToAction({...add,layerId:'轨道🎵'},draft).add_layer.layer,'轨道🎵');
});

test('C1 restriction applies only to newly created layer IDs, including durable replay',()=>{
 const {draft,plan}=fixture();
 for(const control of ['\u0080','\u0085','\u009f']){
  assert.throws(()=>parseCommand({...add,layerId:`new${control}track`}));
  const bad=structuredClone(plan);bad.actions=[v3CommandToAction(add,draft)];bad.actions[0].add_layer.layer=`new${control}track`;assert.throws(()=>parseV3Plan(bad));
  for(const c of [add,remove])for(const key of ['stateId','segmentId',c===add?'soundId':'expectedSoundId',...(c===remove?['layerId']:[])])assert.equal(parseCommand({...c,[key]:`old${control}id`})[key],`old${control}id`);
  const retained=structuredClone(plan);retained.actions=[v3CommandToAction(remove,draft)];for(const key of ['state','segment','layer','expected_sound'])retained.actions[0].remove_layer[key]=`old${control}id`;assert.deepEqual(parseV3Plan(retained),retained);
 }
});
