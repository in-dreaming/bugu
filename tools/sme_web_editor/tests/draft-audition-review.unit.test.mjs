/** Independent synthetic safety review. No native execution or PCM claim. */
import {constantTempoFacts} from '../constant_tempo.ts';
import test from 'node:test';
import assert from 'node:assert/strict';
import {initialV3Plan,parseV3Plan} from '../graph_v3.ts';
import {draftAuditionPlan,draftAuditionArtifact,validateDraftAuditionPreview,assertCurrentDraftArtifact,parseDraftAuditionRequest} from '../draft_audition.ts';
import {routeAuditionArtifact,parseRouteAuditionRequest,auditionPlan} from '../route_audition.ts';
import {assertCurrentArtifact} from '../operation_guard.ts';
import {assertExportBinding} from '../portable_export.ts';
import {sha256} from '../safety.ts';
const h=n=>String(n).repeat(64),id='00000000-0000-4000-8000-000000000001';
function fixture(kind='dirty',custom=false,bpm){
 const actions=kind==='clean'?[]:[{operation:'set_layer_gain',expected_revision:7,expected_source_sha256:h('a'),set_layer_gain:{state:'one',segment:'segment-one',layer:'layer-one',expected_gain_db:0,gain_db:-9}},...(kind==='history'?[{operation:'undo',expected_revision:8,expected_source_sha256:h('9')}]:[])];
 const base=parseV3Plan({...initialV3Plan(h('a'),h('b'),h('c'),7),actions});
 const draft={schema:'bugu.sme.web-draft/v3',base_project_sha256:h('a'),draft_sha256:kind==='dirty'?h('9'):h('a'),policy_sha256:h('b'),authority_sha256:h('c'),plan_sha256:sha256(JSON.stringify(base)+'\n'),document_revision:7+actions.length,saved_revision:7,dirty:kind!=='clean',source_dirty:kind==='dirty',history_dirty:kind!=='clean',can_undo:true,can_redo:kind==='history',published:false,validation_status:'not_run',generation:2,
  states:['one','two'].map(s=>({id:s,name:s,segment_id:`segment-${s}`,layers:[{id:`layer-${s}`,name:s,sound_id:`sound-${s}`,sound_name:s,path:`audio/${s}.wav`,gain_db:kind==='dirty'&&s==='one'?-9:0}]})),edges:[{id:'a',from:'one',to:'two'},{id:'b',from:'two',to:'one'}],initial_state:'one',route:{state_ids:['one','two','one'],edge_ids:['a','b']},script_sha256:h('d'),provenance_sha256:h('e'),route_binding_sha256:h('f'),layer_gain_edit:{schema:'bugu.sme.layer-gain-edit/v1',min_db:-60,max_db:0,step_db:1}};
 if(bpm)Object.assign(draft,{constant_tempo:constantTempoFacts(bpm),constant_tempo_edit:{schema:'bugu.sme.constant-tempo-edit/v1'}});
 const request={stateIds:['one'],expectedSourceSha256:draft.draft_sha256,expectedPolicySha256:draft.policy_sha256};
 const plan=draftAuditionPlan(base,draft,custom?request:undefined);
 const preview={...structuredClone(draft),route:plan.route,plan_sha256:plan.sha256,...(custom?{script_sha256:h('1'),provenance_sha256:h('2'),route_binding_sha256:h('3')}:{})};
 const artifact={id,url:`/api/artifacts/${id}`,sha256:h('4'),bytes:44,revision:4,mediaType:'audio/wav',draftAudition:draftAuditionArtifact(draft,base),routeAudition:routeAuditionArtifact(preview,custom?'custom':'default',plan.sha256)};
 const session={id:'session',projectId:'project',projectName:'Review',projectLocation:null,revision:4,draft,actionCount:actions.length,maxActions:15,generation:2,locked:false,operationId:null,validation:{status:'not_run',revision:4,draftSha256:draft.draft_sha256},artifact:structuredClone(artifact),saved:kind==='clean'};
 const operation={id:'operation',kind:'draft-audition',status:'succeeded',phase:'complete',receiptStatus:'persisted',cancellable:false,cancelRequested:false,sessionId:session.id,startedAt:'2026-11-06T00:00:00.000Z',finishedAt:'2026-11-06T00:00:01.000Z',diagnostics:[],artifact:structuredClone(artifact),session:structuredClone(session)};
 return {base,draft,request,plan,preview,artifact,session,operation};
}
function verify(f){assertCurrentDraftArtifact(f.artifact,f.session,f.operation,f.base);}
test('review: clean, changed-source and history-only draft identities each own default and zero-hop audio',()=>{
 for(const kind of ['clean','dirty','history'])for(const custom of [false,true]){const f=fixture(kind,custom);verify(f);validateDraftAuditionPreview(f.preview,f.draft,f.plan,custom);assert.equal(f.artifact.draftAudition.actionCount,f.base.actions.length);assert.equal(f.artifact.draftAudition.draftPlanSha256,f.draft.plan_sha256);}
});
test('review: cumulative plan is detached, preserves every action and cannot enter durable route schema',()=>{
 const f=fixture('history',true),before=JSON.stringify(f.base);assert.deepEqual(JSON.parse(f.plan.text).actions,f.base.actions);assert.throws(()=>parseV3Plan(JSON.parse(f.plan.text)));f.base.actions[0].set_layer_gain.gain_db=-10;f.request.stateIds.push('two');assert.equal(JSON.stringify(f.plan.base),before);assert.deepEqual(JSON.parse(f.plan.text).route,['one']);assert.equal(f.plan.sha256,sha256(f.plan.text));
});
test('review: source-equal history-only draft cannot reuse clean plan or saved-route authority',()=>{
 const f=fixture('history');assert.equal(f.draft.draft_sha256,f.draft.base_project_sha256);assert.throws(()=>draftAuditionPlan({...f.base,actions:[]},f.draft));assert.throws(()=>parseRouteAuditionRequest(f.request,f.draft,true));assert.throws(()=>auditionPlan(f.base,f.draft));assert.throws(()=>assertCurrentArtifact(f.artifact,f.session,f.operation));
});
test('review: successful current-draft audio is never saved Build/export authority, including clean sources',()=>{
 for(const kind of ['clean','dirty','history']){const f=fixture(kind);assert.throws(()=>assertCurrentArtifact(f.artifact,f.session,f.operation));assert.throws(()=>assertExportBinding(f.session,f.artifact,f.operation,{expectedRevision:f.session.revision,artifactId:f.artifact.id,expectedSourceSha256:f.draft.draft_sha256,expectedPolicySha256:f.draft.policy_sha256}));}
 const f=fixture('clean');delete f.artifact.draftAudition;assert.throws(()=>assertCurrentArtifact(f.artifact,f.session,f.operation));
});
test('review: default native preview cannot change even route hashes; custom cannot change any non-route facts',()=>{
 for(const custom of [false,true])for(const mutate of [d=>d.generation++,d=>d.can_redo=!d.can_redo,d=>d.states[0].layers[0].gain_db=-7,d=>delete d.layer_gain_edit,d=>d.authority_sha256=h('0'),d=>d.document_revision++,d=>d.published=true,d=>d.validation_status='passed']){const f=fixture('history',custom);mutate(f.preview);assert.throws(()=>validateDraftAuditionPreview(f.preview,f.draft,f.plan,custom));}
 for(const field of ['script_sha256','provenance_sha256','route_binding_sha256']){const f=fixture();f.preview[field]=h('0');assert.throws(()=>validateDraftAuditionPreview(f.preview,f.draft,f.plan,false));}
});
test('review: receipt uncertainty, cancellation, publication and wrong owner always reject new draft audio',()=>{
 for(const mutate of [o=>o.status='running',o=>o.status='failed',o=>o.status='cancelled',o=>o.phase='saving-receipt',o=>o.phase='custody-unknown',o=>o.receiptStatus='pending',o=>o.receiptStatus='failed',o=>o.cancelRequested=true,o=>o.cancellable=true,o=>o.finishedAt=null,o=>o.finishedAt='invalid',o=>o.publication={},o=>o.kind='build',o=>o.sessionId='other',o=>delete o.session,o=>o.session.projectId='other',o=>o.session.draft.can_redo=false,o=>o.session.actionCount++,o=>o.session.generation++,o=>delete o.artifact]){const f=fixture('history');mutate(f.operation);assert.throws(()=>verify(f));}
});
test('review: all draft authority fields, full snapshot and exact route remain bound to the original artifact',()=>{
 for(const mutate of [f=>f.session.revision++,f=>f.session.actionCount++,f=>f.session.generation++,f=>f.session.draft.states[0].name='changed',f=>f.artifact.bytes++,f=>f.artifact.url='/wrong',f=>f.artifact.sha256=h('0'),f=>f.artifact.revision++,f=>f.artifact.sidechain={},f=>f.artifact.draftAudition.dirty=false,f=>f.artifact.draftAudition.sourceDirty=false,f=>f.artifact.draftAudition.historyDirty=false,f=>f.artifact.draftAudition.baseProjectSha256=h('0'),f=>f.artifact.draftAudition.authoritySha256=h('0'),f=>f.artifact.draftAudition.savedRevision++,f=>f.artifact.draftAudition.documentRevision++,f=>f.artifact.draftAudition.generation++,f=>f.artifact.draftAudition.draftPlanSha256=h('0'),f=>f.artifact.draftAudition.actionCount++,f=>f.artifact.routeAudition.planSha256=h('0'),f=>f.artifact.routeAudition.mode='default',f=>f.artifact.routeAudition.stopAtFrame++,f=>f.artifact.routeAudition.stateIds=['one','two']]){const f=fixture('dirty',true);mutate(f);assert.throws(()=>verify(f));}
});
test('review: request binds source and full history plan and rejects source/plan injection fields',()=>{
 const f=fixture('history'),body={requestId:'review',expectedRevision:f.session.revision,expectedDraftSha256:f.draft.draft_sha256,expectedPlanSha256:f.draft.plan_sha256,route:f.request};assert.deepEqual(parseDraftAuditionRequest(body,f.session,true),body);
 for(const patch of [{expectedRevision:3},{expectedDraftSha256:h('0')},{expectedPlanSha256:h('0')},{source:'bytes'},{plan:f.base},{triggerAtFrame:2}])assert.throws(()=>parseDraftAuditionRequest({...body,...patch},f.session,true));assert.throws(()=>parseDraftAuditionRequest(body,f.session,false));
});


test('constant-tempo draft audio binds all five timings, history, route and capability without saved authority',()=>{
 for(const bpm of [120,125,128,144,150])for(const kind of ['clean','dirty','history'])for(const custom of [false,true]){
  const f=fixture(kind,custom,bpm);verify(f);validateDraftAuditionPreview(f.preview,f.draft,f.plan,custom);
  assert.throws(()=>assertCurrentArtifact(f.artifact,f.session,f.operation));
  assert.throws(()=>assertExportBinding(f.session,f.artifact,f.operation,{expectedRevision:f.session.revision,artifactId:f.artifact.id,expectedSourceSha256:f.draft.draft_sha256,expectedPolicySha256:f.draft.policy_sha256}));
  const body={requestId:'tempo-review',expectedRevision:f.session.revision,expectedDraftSha256:f.draft.draft_sha256,expectedPlanSha256:f.draft.plan_sha256,route:f.request};
  assert.deepEqual(parseDraftAuditionRequest(body,f.session,true),body);
  for(const patch of [{expectedRevision:3},{expectedDraftSha256:h('0')},{expectedPlanSha256:h('0')},{route:{...f.request,expectedPolicySha256:h('0')}},{route:{...f.request,expectedSourceSha256:h('0')}}])assert.throws(()=>parseDraftAuditionRequest({...body,...patch},f.session,true));
  for(const mutate of [d=>delete d.constant_tempo_edit,d=>d.constant_tempo=constantTempoFacts(bpm===150?125:150),d=>d.constant_tempo_edit.extra=true]){
   const changed=structuredClone(f.preview);mutate(changed);assert.throws(()=>validateDraftAuditionPreview(changed,f.draft,f.plan,custom));
  }
  for(const mutate of [f=>delete f.session.draft.constant_tempo_edit,f=>f.session.revision++,f=>f.session.draft.constant_tempo=constantTempoFacts(bpm===150?125:150),f=>f.artifact.routeAudition.stopAtFrame++,f=>f.artifact.draftAudition.draftPlanSha256=h('0')]){
   const changed=structuredClone(f);mutate(changed);assert.throws(()=>verify(changed));
  }
  const legacy=structuredClone(f.session);delete legacy.draft.constant_tempo_edit;assert.throws(()=>parseDraftAuditionRequest(body,legacy,true),e=>e.code==='unsupported_draft_audition');
 }
});
