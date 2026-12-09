/** Strict synthetic wire/recovery checks, not native or browser evidence. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {parseCommand,commandToPlanAction,validateDraft} from '../server.ts';
import {initialV3Plan,parseV3Plan,v3CommandToAction,v3RecoveryBinding,parseV3RecoveryBinding} from '../graph_v3.ts';
import {sha256} from '../safety.ts';
const h=c=>c.repeat(64);
const command={type:'set-node-position',stateId:'dawn',x:0,y:4096,expectedSourceSha256:h('a'),expectedPolicySha256:h('b')};
const draft={document_revision:1,draft_sha256:h('a'),policy_sha256:h('b'),states:[{id:'dawn'}],author_layout:{schema:'bugu.sme.canvas-layout/v1',positions:[]}};
test('layout command is explicit V3, exact integer bounded payload, and source bound',()=>{
 assert.deepEqual(parseCommand(command),command);
 assert.throws(()=>commandToPlanAction(command,1));
 const action=v3CommandToAction(command,draft);
 assert.deepEqual(action,{operation:'set_node_position',expected_revision:1,expected_source_sha256:h('a'),set_node_position:{state:'dawn',x:0,y:4096}});
 const plan=initialV3Plan(h('a'),h('b'),h('c'),1);plan.actions.push(action);assert.deepEqual(parseV3Plan(plan),plan);
 for(const key of Object.keys(command)){const bad={...command};delete bad[key];assert.throws(()=>parseCommand(bad));}
 for(const value of [-1,4097,1.5,NaN,Infinity,'1',null,true])for(const axis of ['x','y'])assert.throws(()=>parseCommand({...command,[axis]:value}));
 assert.throws(()=>parseCommand({...command,extra:1}));
 assert.throws(()=>v3CommandToAction({...command,stateId:'missing'},draft));
 const oldDraft={...draft};delete oldDraft.author_layout;assert.throws(()=>v3CommandToAction(command,oldDraft),error=>error.code==='unsupported_command'&&error.status===409);
 assert.throws(()=>v3CommandToAction({...command,expectedSourceSha256:h('d')},draft));
 assert.throws(()=>v3CommandToAction({...command,expectedPolicySha256:h('d')},draft));
 assert.throws(()=>v3CommandToAction(command,{...draft,author_layout:{schema:'bugu.sme.canvas-layout/v1',positions:[{state:'dawn',x:0,y:4096}]}}));
});
test('durable layout plans reject malformed numeric payloads and mixed operations',()=>{
 const plan=initialV3Plan(h('a'),h('b'),h('c'),1);plan.actions=[v3CommandToAction(command,draft)];
 for(const value of [-1,4097,1.5,'0',null]){const p=structuredClone(plan);p.actions[0].set_node_position.x=value;assert.throws(()=>parseV3Plan(p));}
 for(const mutate of [p=>p.actions[0].set_node_position.extra=1,p=>delete p.actions[0].set_node_position.y,p=>p.actions[0].retarget={},p=>p.actions[0].operation='move_state']){const p=structuredClone(plan);mutate(p);assert.throws(()=>parseV3Plan(p));}
});
test('recovery graph binding includes nonempty author layout and old empty layout remains compatible',()=>{
 const d={...draft,authority_sha256:h('c'),saved_revision:1,can_undo:false,can_redo:false,route_binding_sha256:h('d'),script_sha256:h('e'),provenance_sha256:h('f'),edges:[],initial_state:'dawn',route:{state_ids:['dawn'],edge_ids:[]}};
 const empty=v3RecoveryBinding(d);const absent={...d};delete absent.author_layout;assert.deepEqual(v3RecoveryBinding(absent),empty);
 const placed=v3RecoveryBinding({...d,author_layout:{schema:'bugu.sme.canvas-layout/v1',positions:[{state:'dawn',x:0,y:4096}]}});
 assert.notEqual(placed.graphHash,empty.graphHash);assert.deepEqual(parseV3RecoveryBinding(placed),placed);
});

test('native layout preview is current-state only and rejects malformed or extra metadata',()=>{
 const plan=initialV3Plan(h('a'),h('b'),h('c'),1),planHash=sha256(JSON.stringify(plan)+'\n');
 const raw={schema:'bugu.sme.web-draft/v3',base_project_sha256:h('a'),draft_sha256:h('a'),policy_sha256:h('b'),authority_sha256:h('c'),plan_sha256:planHash,document_revision:1,saved_revision:1,dirty:false,source_dirty:false,history_dirty:false,can_undo:false,can_redo:false,published:false,validation_status:'not_run',generation:0,states:['dawn','night'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,path:`audio/${id}.wav`,gain_db:-6}]})),edges:[{id:'edge',from:'dawn',to:'night'}],initial_state:'dawn',route:{state_ids:['dawn','night'],edge_ids:['edge']},script_sha256:h('d'),provenance_sha256:h('e'),route_binding_sha256:h('f')};
 assert.equal(validateDraft(raw,plan,planHash),raw);
 const good={schema:'bugu.sme.canvas-layout/v1',positions:[{state:'dawn',x:0,y:4096}]};
 assert.deepEqual(validateDraft({...raw,author_layout:good},plan,planHash).author_layout,good);
 for(const layout of [null,[],{}, {...good,schema:'other'}, {...good,extra:true}, {...good,positions:[{state:'removed',x:1,y:2}]}, {...good,positions:[...good.positions,...good.positions]}, {...good,positions:[{state:'dawn',x:1.5,y:2}]}, {...good,positions:[{state:'dawn',x:1,y:4097}]}, {...good,positions:[{state:'dawn',x:1,y:2,hidden:1}]}])assert.throws(()=>validateDraft({...raw,author_layout:layout},plan,planHash));
});
