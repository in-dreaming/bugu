/** Synthetic wire guards, not native bank or PCM evidence. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {fixedMeterFacts,isFixedMeter} from '../fixed_meter.ts';
import {isConstantTempo} from '../constant_tempo.ts';
import {graphCreatePolicy} from '../graph_creation.ts';
import {parseV3PolicyFacts,assertV3PolicyTiming,initialV3Plan,validateV3Draft,v3CommandToAction,v3RecoveryBinding,validateV3Bundle,validateV3Runtime} from '../graph_v3.ts';
import {auditionStopAtFrame,parseRouteAuditionRequest,routeAuditionArtifact} from '../route_audition.ts';
import {supportsDraftAudition} from '../draft_audition.ts';
import {supportsMediaCatalog} from '../media_catalog.ts';
import {supportsMediaUpdate} from '../media_update.ts';
import {assertExportBinding} from '../portable_export.ts';
import {syntheticBundle,syntheticZeroHopRuntime} from './draft-audition-synthetic-fixture.mjs';
import {sha256} from '../safety.ts';
const h=c=>c.repeat(64);
function draft(){const policy=graphCreatePolicy('graph-fixed-meter-v3'),plan=initialV3Plan(h('a'),sha256(policy),h('b'),1),planHash=sha256(JSON.stringify(plan)+'\n');const d={schema:'bugu.sme.web-draft/v3',base_project_sha256:h('a'),draft_sha256:h('a'),policy_sha256:sha256(policy),authority_sha256:h('b'),plan_sha256:planHash,document_revision:1,saved_revision:1,dirty:false,source_dirty:false,history_dirty:false,can_undo:false,can_redo:false,published:false,validation_status:'not_run',generation:0,fixed_meter:fixedMeterFacts(),fixed_meter_edit:{schema:'bugu.sme.fixed-meter-edit/v1'},author_layout:{schema:'bugu.sme.canvas-layout/v1',positions:[]},initial_state_edit:{schema:'bugu.sme.initial-state-edit/v1'},layer_sound_swap:{schema:'bugu.sme.layer-sound-swap/v1',different_states:true},layer_membership_edit:{schema:'bugu.sme.layer-membership-edit/v1',min_tracks:1,max_tracks:4,max_total_tracks:16,available_sound_ids:Array.from({length:14},(_,i)=>'unused-'+i)},layer_gain_edit:{schema:'bugu.sme.layer-gain-edit/v1',min_db:-60,max_db:0,step_db:1},states:['one','two'].map(id=>({id,name:id,segment_id:'segment-'+id,layers:[{id:'layer-'+id,name:id,sound_id:'sound-'+id,sound_name:id,path:`audio/${id}.wav`,gain_db:-6}]})),edges:[{id:'edge-one',from:'one',to:'two'},{id:'edge-two',from:'two',to:'one'}],initial_state:'one',route:{state_ids:['one'],edge_ids:[]},script_sha256:h('c'),provenance_sha256:h('d'),route_binding_sha256:h('e')};return {d,policy,plan,planHash};}
test('fixed meter facts and policy are exact and never admitted as old constant tempo',()=>{
 const f=fixedMeterFacts();assert.equal(isFixedMeter(f),true);assert.equal(isConstantTempo(f),false);assert.equal(isFixedMeter(Object.assign(Object.create(null),f)),true);
 for(const key of Object.keys(f)){const v={...f};delete v[key];assert.equal(isFixedMeter(v),false,key);}
 for(const patch of [{bpm:125},{bpm_unit:'dotted-quarter'},{meter_numerator:4},{beat_groups:[1,1,1,1,1,1]},{beat_groups:[3,3,0]},{bar_frames:96000},{loop_frames:384000},{extra:true}])assert.equal(isFixedMeter({...f,...patch}),false);
 const p=graphCreatePolicy('graph-fixed-meter-v3');assert.deepEqual(parseV3PolicyFacts(p),{mode:'meter'});
 for(const patch of [{bpm:125},{beat_groups:[2,2,2]},{generator:'bugu.sme.graph-preview/v1'},{profile:'bounded-directed-constant-tempo/v1'},{extra:true}])assert.throws(()=>parseV3PolicyFacts(JSON.stringify({...JSON.parse(p),...patch})));
});
test('fixed meter native marker requires all exact projections and rejects mixed/forged identities',()=>{
 const f=draft();validateV3Draft(f.d,f.plan,f.planHash);assertV3PolicyTiming(f.policy,f.d);
 for(const change of [d=>delete d.fixed_meter,d=>delete d.fixed_meter_edit,d=>d.fixed_meter_edit.extra=true,d=>d.fixed_meter.bar_ticks=3840,d=>d.constant_tempo_edit={},d=>d.cue_timing={},d=>d.stinger_overlay={},d=>delete d.author_layout,d=>delete d.layer_membership_edit]){const d=structuredClone(f.d);change(d);assert.throws(()=>validateV3Draft(d,f.plan,f.planHash));}
 const changed=structuredClone(f.d);changed.fixed_meter.loop_frames++;assert.notEqual(v3RecoveryBinding(changed).graphHash,v3RecoveryBinding(f.d).graphHash);
});
test('fixed meter arrangement accepted, unsupported auxiliary paths fail before ordinary fallback',()=>{
 const {d}=draft(),binding={expectedSourceSha256:d.draft_sha256,expectedPolicySha256:d.policy_sha256};
 assert.equal(v3CommandToAction({type:'set-node-position',stateId:'one',x:10,y:20,...binding},d).operation,'set_node_position');
 assert.equal(v3CommandToAction({type:'undo'},d).operation,'undo');
 for(const type of ['set-exit-cue','set-stinger-overlay','set-fixed-sidechain'])assert.throws(()=>v3CommandToAction({type,...binding},d));
 assert.equal(supportsDraftAudition(d),false);assert.equal(supportsMediaCatalog(d),false);assert.equal(supportsMediaUpdate(d),false);
 assert.throws(()=>parseRouteAuditionRequest({},d,true),e=>e.code==='unsupported_route_audition');
 assert.throws(()=>assertExportBinding({draft:d},{},{kind:'build'},{}),e=>e.code==='unsupported_export');
 assert.equal(auditionStopAtFrame(d,['one','two']),Math.floor(72000/256)*256+51200);
 assert.throws(()=>routeAuditionArtifact(d,'custom',h('a')));
});
test('native bundle and internal runtime evidence bind 6/8 facts, not legacy timings',()=>{
 const f=draft(),built=syntheticBundle(f.d,f.policy),m=JSON.parse(built.files['manifest.json']),p=JSON.parse(built.files['preview-provenance.json']);
 m.profile='bounded_directed_fixed_meter_v1';m.fixed_meter=fixedMeterFacts();p.generator='bugu.sme.graph-fixed-meter-preview/v1';
 built.files['preview-provenance.json']=Buffer.from(JSON.stringify(p)+'\n');m.preview_provenance.bytes=built.files['preview-provenance.json'].length;m.preview_provenance.sha256=sha256(built.files['preview-provenance.json']);built.draft.provenance_sha256=m.preview_provenance.sha256;built.summary.preview_provenance_sha256=m.preview_provenance.sha256;
 built.files['manifest.json']=Buffer.from(JSON.stringify(m)+'\n');built.summary.manifest_sha256=sha256(built.files['manifest.json']);
 const facts=validateV3Bundle(built.summary,built.draft,built.files),runtime=syntheticZeroHopRuntime(built.files);runtime.report.fixed_meter=fixedMeterFacts();for(const s of runtime.report.resolved_sources)s.frames=288000;validateV3Runtime(runtime.report,built.draft,facts,runtime.wav);
 for(const patch of [{profile:'bounded_directed_scene_v3'},{fixed_meter:undefined},{fixed_meter:{...fixedMeterFacts(),loop_frames:384000}}]){const files={...built.files,'manifest.json':Buffer.from(JSON.stringify({...m,...patch}))};assert.throws(()=>validateV3Bundle({...built.summary,manifest_sha256:sha256(files['manifest.json'])},built.draft,files));}
 runtime.report.resolved_sources[0].frames=384000;assert.throws(()=>validateV3Runtime(runtime.report,built.draft,facts,runtime.wav));runtime.report.resolved_sources[0].frames=288000;
 delete runtime.report.fixed_meter;assert.throws(()=>validateV3Runtime(runtime.report,built.draft,facts,runtime.wav));
});
test('recovery binds all five fixed-meter projections, including empty layout and pool capability',()=>{
 const {d}=draft(),base=v3RecoveryBinding(d).graphHash;
 for(const key of ['fixed_meter_edit','author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit','layer_gain_edit']){const changed=structuredClone(d);delete changed[key];assert.notEqual(v3RecoveryBinding(changed).graphHash,base,key);}
});
test('custom route is an explicit 409, never silently reduced to default',()=>{
 const {d}=draft();assert.throws(()=>parseRouteAuditionRequest({stateIds:['one','two'],expectedSourceSha256:d.draft_sha256,expectedPolicySha256:d.policy_sha256},d,true),e=>e.status===409&&e.code==='unsupported_route_audition');
});
