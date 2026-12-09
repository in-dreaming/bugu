/** Synthetic wire/durable fixtures exercise fail-closed guards, never native/audio evidence. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {parseCommand,commandToPlanAction,validateDraft,initialPlan,planFor} from '../server.ts';
import {V3_PLAN,V3_DRAFT,initialV3Plan,parseV3Plan,v3CommandToAction,v3RecoveryBinding} from '../graph_v3.ts';
import {RESTART_SCHEMA,parseDurable} from '../restart.ts';
import {sha256} from '../safety.ts';
import {apiError} from './test-helpers.mjs';
const h=c=>c.repeat(64),binding={expectedSourceSha256:h('a'),expectedPolicySha256:h('b')};
const instance='11111111-1111-1111-1111-111111111111',session='22222222-2222-2222-2222-222222222222';
const layer=id=>({id,name:id,sound_id:`sound-${id}`,sound_name:id,path:`media/${id}.wav`,gain_db:-6});
function fixture(){
  const plan=initialV3Plan(h('a'),h('b'),h('c'),7),planHash=sha256(JSON.stringify(plan)+'\n');
  const draft={schema:V3_DRAFT,base_project_sha256:h('a'),draft_sha256:h('a'),policy_sha256:h('b'),authority_sha256:h('c'),plan_sha256:planHash,document_revision:7,saved_revision:7,dirty:false,source_dirty:false,history_dirty:false,can_undo:true,can_redo:true,published:false,validation_status:'not_run',generation:2,
    states:[{id:'dawn',name:'Dawn',segment_id:'dawn-segment',layers:[layer('melody'),layer('harmony')]},{id:'pursuit',name:'Pursuit',segment_id:'pursuit-segment',layers:[layer('drums')]},{id:'aftermath',name:'Aftermath',segment_id:'aftermath-segment',layers:[layer('bells')]}],
    edges:[{id:'dawn-pursuit',from:'dawn',to:'pursuit'},{id:'pursuit-aftermath',from:'pursuit',to:'aftermath'},{id:'dawn-aftermath',from:'dawn',to:'aftermath'}],initial_state:'dawn',route:{state_ids:['dawn','pursuit','aftermath'],edge_ids:['dawn-pursuit','pursuit-aftermath']},script_sha256:h('d'),provenance_sha256:h('e'),route_binding_sha256:h('f')};
  return {draft,plan,planHash};
}
const commands={
  split:{type:'split-state',stateId:'dawn',layerId:'harmony',newStateId:'interlude',newEdgeId:'dawn-interlude',...binding},
  merge:{type:'merge-state',stateId:'aftermath',expectedPredecessorId:'pursuit',expectedEdgeId:'pursuit-aftermath',...binding},
  add:{type:'add-edge',edgeId:'aftermath-dawn',fromId:'aftermath',toId:'dawn',...binding},
  remove:{type:'remove-edge',edgeId:'dawn-aftermath',expectedFrom:'dawn',expectedTo:'aftermath',...binding},
};
const native={
  split:{operation:'split_state',split_state:{state:'dawn',layer:'harmony',new_state:'interlude',new_edge:'dawn-interlude'}},
  merge:{operation:'merge_state',merge_state:{state:'aftermath',expected_predecessor:'pursuit',expected_edge:'pursuit-aftermath'}},
  add:{operation:'add_edge',add_edge:{edge:'aftermath-dawn',from:'aftermath',to:'dawn'}},
  remove:{operation:'remove_edge',remove_edge:{edge:'dawn-aftermath',expected_from:'dawn',expected_to:'aftermath'}},
};
function draftFor(key){const d=fixture().draft;if(key==='merge')d.edges.pop();return d;}
function planned(key){const f=fixture();f.plan.actions=[{...structuredClone(native[key]),expected_revision:7,expected_source_sha256:h('a')}];return f;}
function durable(key){const f=planned(key);Object.assign(f.draft,{draft_sha256:h('9'),document_revision:8,dirty:true,source_dirty:true,history_dirty:true});return {schema:RESTART_SCHEMA,instanceId:instance,sessionId:session,project:{id:'original',name:'Graph',path:'/tmp/structural-v3-original',seal:h('7'),baseHash:h('a'),planSchema:V3_PLAN,derived:false},revision:2,snapshotHash:sha256('snapshot'),draftHash:h('9'),dirty:true,generation:2,operationId:null,plan:f.plan,v3:v3RecoveryBinding(f.draft)};}
test('all structural commands map exact camelCase Web fields to source-bound native variants without editing draft',()=>{
  for(const [key,command] of Object.entries(commands)){
    const d=draftFor(key),before=JSON.stringify(d);assert.deepEqual(parseCommand(command),command);
    assert.deepEqual(v3CommandToAction(command,d),{...native[key],expected_revision:7,expected_source_sha256:h('a')});assert.equal(JSON.stringify(d),before);
  }
});
test('structural Web commands reject missing/extra fields, aliases, non-string IDs and stale source/policy',()=>{
  for(const [key,command] of Object.entries(commands)){
    for(const field of Object.keys(command)){const bad={...command};delete bad[field];assert.throws(()=>parseCommand(bad));}
    assert.throws(()=>parseCommand({...command,nativePayload:{}}));
    for(const field of Object.keys(command).filter(k=>k.endsWith('Id')||k.startsWith('expectedFrom')||k.startsWith('expectedTo'))){for(const value of [1,null,{},'', 'bad\n','é'.repeat(65)])assert.throws(()=>parseCommand({...command,[field]:value}));}
    for(const patch of [{expectedSourceSha256:h('9')},{expectedPolicySha256:h('0')}])assert.throws(()=>v3CommandToAction({...command,...patch},draftFor(key)),apiError('stale_graph',409));
  }
});
test('new state profile and generated edge path byte bounds are explicit',()=>{
  for(const id of ['éclair','2fast','with space','a'.repeat(33),'-state','state/path'])assert.throws(()=>parseCommand({...commands.split,newStateId:id}));
  for(const id of ['A','state_2','a'.repeat(32)])assert.equal(parseCommand({...commands.split,newStateId:id}).newStateId,id);
  for(const command of [commands.split,commands.add]){const field=command.type==='split-state'?'newEdgeId':'edgeId';assert.throws(()=>parseCommand({...command,[field]:'e'.repeat(124)}));assert.equal(parseCommand({...command,[field]:'e'.repeat(123)})[field].length,123);}
  assert.throws(()=>parseCommand({...commands.add,fromId:'dawn',toId:'dawn'}));
  assert.throws(()=>parseCommand({...commands.merge,stateId:'pursuit'}));
});
test('split requires an existing donor track, leaves one track and respects state/edge/total limits',()=>{
  for(const patch of [{stateId:'unknown'},{layerId:'bells'},{layerId:'unknown'},{stateId:'pursuit',layerId:'drums'}])assert.throws(()=>v3CommandToAction({...commands.split,...patch},fixture().draft));
  for(const bound of ['states','edges','tracks']){const d=fixture().draft;if(bound==='states')for(let i=3;i<8;i++){d.states.push({id:`s${i}`,name:`s${i}`,segment_id:`segment${i}`,layers:[layer(`l${i}`)]});d.edges.push({id:`e${i}`,from:'dawn',to:`s${i}`});}if(bound==='edges')for(const [i,from,to] of [[0,'pursuit','dawn'],[1,'aftermath','dawn'],[2,'aftermath','pursuit'],[3,'dawn','x'],[4,'x','dawn']])d.edges.push({id:`extra${i}`,from,to});if(bound==='tracks')d.states[1].layers=Array.from({length:16},(_,i)=>layer(`extra${i}`));assert.throws(()=>v3CommandToAction(commands.split,d));}
});
test('new requested and generated identities cannot collide with visible authored identities or each other',()=>{
  for(const patch of [{newStateId:'dawn'},{newStateId:'harmony'},{newEdgeId:'dawn-pursuit'},{newEdgeId:'sound-harmony'},{newEdgeId:'interlude'},{newEdgeId:'interlude-selector'},{newStateId:'new',newEdgeId:'new-entry'}])assert.throws(()=>v3CommandToAction({...commands.split,...patch},fixture().draft),apiError('identity_collision'));
  const d=fixture().draft;d.states[1].segment_id='interlude-candidate';assert.throws(()=>v3CommandToAction(commands.split,d),apiError('identity_collision'));
  for(const edgeId of ['dawn','dawn-segment','drums','sound-bells','dawn-pursuit'])assert.throws(()=>v3CommandToAction({...commands.add,edgeId},fixture().draft),apiError('identity_collision'));
  const edgePath=fixture().draft;edgePath.states[1].segment_id='aftermath-dawn-path';assert.throws(()=>v3CommandToAction(commands.add,edgePath),apiError('identity_collision'));
});
test('merge only consumes a noninitial single-incoming leaf, preserving 2 states and predecessor capacity',()=>{
  assert.throws(()=>v3CommandToAction(commands.merge,fixture().draft),apiError('stale_graph',409));
  for(const patch of [{stateId:'unknown'},{expectedPredecessorId:'dawn'},{expectedEdgeId:'wrong'}])assert.throws(()=>v3CommandToAction({...commands.merge,...patch},draftFor('merge')));
  const outgoing=draftFor('merge');outgoing.edges.push({id:'back',from:'aftermath',to:'dawn'});assert.throws(()=>v3CommandToAction(commands.merge,outgoing),apiError('invalid_merge'));
  const capacity=draftFor('merge');capacity.states[1].layers=Array.from({length:4},(_,i)=>layer(`p${i}`));assert.throws(()=>v3CommandToAction(commands.merge,capacity),apiError('invalid_merge'));
  const two=draftFor('merge');two.states.splice(0,1);two.initial_state='pursuit';two.edges.shift();assert.throws(()=>v3CommandToAction(commands.merge,two),apiError('graph_limit'));
  const initial=draftFor('merge');initial.edges=[{id:'back',from:'pursuit',to:'dawn'},{id:'leaf',from:'pursuit',to:'aftermath'}];assert.throws(()=>v3CommandToAction({...commands.merge,stateId:'dawn',expectedEdgeId:'back'},initial),apiError('invalid_merge'));
});
test('add and remove edges reject unknown/duplicate/self endpoints, stale endpoints and disconnected result',()=>{
  for(const patch of [{fromId:'missing'},{toId:'missing'},{fromId:'dawn',toId:'pursuit'},{fromId:'dawn',toId:'dawn'}])assert.throws(()=>v3CommandToAction({...commands.add,...patch},fixture().draft));
  for(const patch of [{edgeId:'missing'},{expectedFrom:'pursuit'},{expectedTo:'pursuit'}])assert.throws(()=>v3CommandToAction({...commands.remove,...patch},fixture().draft));
  assert.throws(()=>v3CommandToAction({...commands.remove,edgeId:'dawn-pursuit',expectedTo:'pursuit'},fixture().draft),apiError('unreachable_graph'));
  const d=fixture().draft;d.states=d.states.slice(0,2);d.edges=d.edges.slice(0,1);assert.throws(()=>v3CommandToAction({...commands.remove,edgeId:'dawn-pursuit',expectedTo:'pursuit'},d),apiError('graph_limit'));
  const maximum=fixture().draft;for(let i=3;i<8;i++){maximum.states.push({id:`s${i}`,name:`s${i}`,segment_id:`segment${i}`,layers:[layer(`l${i}`)]});maximum.edges.push({id:`e${i}`,from:'dawn',to:`s${i}`});}assert.throws(()=>v3CommandToAction(commands.add,maximum),apiError('graph_limit'));
});
test('V3 retarget and native preview metadata also reject disconnected graphs',()=>{
  const f=fixture();assert.throws(()=>v3CommandToAction({type:'retarget',edgeId:'dawn-pursuit',expectedFrom:'dawn',expectedTo:'pursuit',newFrom:'aftermath',newTo:'dawn',...binding},f.draft),apiError('unreachable_graph'));
  f.draft.edges=f.draft.edges.filter(e=>e.id!=='dawn-pursuit');assert.throws(()=>validateDraft(f.draft,f.plan,f.planHash),apiError('invalid_preview',422));
});
test('strict plans and durable sessions retain all four structural variants with undo/redo',()=>{
  for(const key of Object.keys(commands)){
    const f=planned(key);f.plan.actions.push({operation:'undo',expected_revision:8,expected_source_sha256:h('9')},{operation:'redo',expected_revision:9,expected_source_sha256:h('a')});assert.deepEqual(parseV3Plan(f.plan),f.plan);
    const state=durable(key);assert.deepEqual(parseDurable(JSON.parse(JSON.stringify(state)),'/tmp/prior',instance),state);
    assert.deepEqual(planFor({project:state.project,actions:state.plan.actions,draft:{...f.draft,document_revision:8}}),state.plan);
  }
});
test('strict structural plan variants reject foreign, missing, mixed and malformed payloads before recovery',()=>{
  for(const key of Object.keys(commands)){
    const operation=native[key].operation;
    for(const mutate of [a=>delete a[operation],a=>a[operation]=null,a=>a[operation].extra='x',a=>a[operation][Object.keys(a[operation])[0]]=7,a=>a.retarget={},a=>a.operation='save',a=>a.expected_revision++,a=>a.expected_source_sha256=h('0'),a=>a.document_id=1,a=>a.swap=null]){
      const f=planned(key);mutate(f.plan.actions[0]);assert.throws(()=>parseV3Plan(f.plan));
      const state=durable(key);state.plan=f.plan;assert.throws(()=>parseDurable(state,'/tmp/prior',instance));
    }
    for(const field of Object.keys(native[key][operation])){const f=planned(key);f.plan.actions=structuredClone(f.plan.actions);delete f.plan.actions[0][operation][field];assert.throws(()=>parseV3Plan(f.plan));}
  }
});
test('V1 and V2 never implicitly upgrade to structural commands or persisted V3 plans',()=>{
  for(const schema of ['bugu.sme.scene-edit/v1','bugu.sme.scene-edit/v2']){
    assert.equal(initialPlan({planSchema:schema,baseHash:h('a')}).schema,schema);
    for(const command of Object.values(commands))assert.throws(()=>commandToPlanAction(command,1),apiError('unsupported_command',409));
    for(const key of Object.keys(commands)){
      const state=durable(key);state.project.planSchema=schema;assert.throws(()=>parseDurable(state,'/tmp/prior',instance));
      delete state.v3;state.plan={schema,expected_project_sha256:h('a'),actions:[{...native[key],expected_revision:1,document_id:1,swap:null},{operation:'save',expected_revision:2,document_id:1,swap:null}]};assert.throws(()=>parseDurable(state,'/tmp/prior',instance));
    }
  }
});
