/** Synthetic protocol guards only, never native timing/audio qualification. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {constantTempoFacts,isConstantTempo,isConstantTempoBpm} from '../constant_tempo.ts';
import {parseStemUpload} from '../stem_upload.ts';
import {validateStemPreflightReceipt,stemRecipeHash,passedStemCheck,parseStemCheckResult} from '../stem_preflight.ts';
import {graphCreatePolicy,validateRecipeStageReceipt,validateFreshGraphDraft} from '../graph_creation.ts';
import {parseV3Policy,parseV3PolicyFacts,assertV3PolicyTiming,initialV3Plan,validateV3Draft,v3CommandToAction,v3RecoveryBinding,validateV3Reopened,validateV3Bundle,validateV3Runtime} from '../graph_v3.ts';
import {auditionStopAtFrame} from '../route_audition.ts';
import {supportsDraftAudition} from '../draft_audition.ts';
import {validateSourceAuditionWav} from '../source_audition.ts';
import {syntheticBundle,syntheticZeroHopRuntime} from './draft-audition-synthetic-fixture.mjs';
import {sha256} from '../safety.ts';
const h=c=>c.repeat(64),bpms=[120,125,128,144,150];
function upload(bpm=128,patch={}) {
 const wav=Buffer.alloc(44);wav.write('RIFF');wav.writeUInt32LE(36,4);wav.write('WAVE',8);
 const manifest={schema:'bugu.sme.stem-upload/constant-tempo-v1',profile:'graph-constant-tempo-v3',bpm,scenes:Array.from({length:4},(_,i)=>({name:`Scene${i}`,stems:Array.from({length:4},(_,j)=>({name:`Stem${j}`,filename:`s${i}-${j}.wav`,bytes:44,sha256:sha256(wav),license:'Synthetic guard fixture'}))})),...patch};
 const json=Buffer.from(JSON.stringify(manifest)),head=Buffer.alloc(12);head.write('BUGUSTM1');head.writeUInt32LE(json.length,8);return parseStemUpload(Buffer.concat([head,json,...Array(16).fill(wav)]));
}
function preflight(u){return {schema:'bugu.sme.stem-preflight/constant-tempo-v1',scope:'constant_tempo_inputs_not_published',constant_tempo:constantTempoFacts(u.recipe.bpm),published:false,runtime_executed:false,recipe_sha256:stemRecipeHash(u),project_sha256:h('a'),spec_sha256:h('b'),script_sha256:h('c'),source_count:16,source_bytes:u.sourceBytes,sources:u.sources.map((s,i)=>({scene_index:Math.floor(i/4),stem_index:i%4,scene:s.scene,stem:s.stem,sound:`sound-${i}-${s.stem}`,original_path:s.path,path:`audio/stem-${i}-${s.stem}.wav`,bytes:s.bytes,sha256:s.sha256,sample_rate_hz:48000,channels:1,source_frames:u.recipe.timing.loop_end}))};}
function draft(bpm=128){const policy=graphCreatePolicy('graph-constant-tempo-v3',bpm),plan=initialV3Plan(h('a'),sha256(policy),h('b'),1),planHash=sha256(JSON.stringify(plan)+'\n');const d={schema:'bugu.sme.web-draft/v3',base_project_sha256:h('a'),draft_sha256:h('a'),policy_sha256:sha256(policy),authority_sha256:h('b'),plan_sha256:planHash,document_revision:1,saved_revision:1,dirty:false,source_dirty:false,history_dirty:false,can_undo:false,can_redo:false,published:false,validation_status:'not_run',generation:0,constant_tempo:constantTempoFacts(bpm),layer_gain_edit:{schema:'bugu.sme.layer-gain-edit/v1',min_db:-60,max_db:0,step_db:1},states:['one','two'].map(id=>({id,name:id,segment_id:'segment-'+id,layers:[{id:'layer-'+id,name:id,sound_id:'sound-'+id,sound_name:id,path:`audio/${id}.wav`,gain_db:-6}]})),edges:[{id:'edge-one',from:'one',to:'two'},{id:'edge-two',from:'two',to:'one'}],initial_state:'one',route:{state_ids:['one'],edge_ids:[]},script_sha256:h('c'),provenance_sha256:h('d'),route_binding_sha256:h('e')};return {d,policy,plan,planHash};}
test('five exact native fact variants reject floats, missing and unknown fields',()=>{for(const bpm of bpms){const f=constantTempoFacts(bpm);assert.equal(isConstantTempo(f),true);for(const patch of [{bar_frames:f.bar_frames+1},{loop_frames:f.loop_frames-1},{fade_ticks:240+1},{frames_per_tick:25},{ppq:480},{schema:'other'}])assert.equal(isConstantTempo({...f,...patch}),false);}
 for(const bpm of [0,121,125.5,'128',null,NaN,Infinity])assert.equal(isConstantTempoBpm(bpm),false);
});
test('upload and generated recipe bind explicit profile BPM and exact lengths; legacy grammar unchanged',()=>{for(const bpm of bpms){const u=upload(bpm),t=constantTempoFacts(bpm);assert.equal(u.recipe.schema,'bugu.sme.scene-recipe/constant-tempo-v1');assert.equal(u.recipe.profile,'bounded-directed-constant-tempo/v1');assert.equal(u.recipe.bpm,bpm);assert.equal(u.recipe.timing.exit_frame,t.bar_frames);assert.equal(u.recipe.timing.loop_end,t.loop_frames);assert.equal(u.recipe.timing.fade_frames,6000);}
 for(const patch of [{bpm:121},{bpm:128.1},{bpm:'128'},{bpm:undefined},{schema:'bugu.sme.stem-upload/v1'},{profile:'graph-v3'},{profile:'graph-cue-v3'}])assert.throws(()=>upload(128,patch));
 assert.throws(()=>upload(128,{schema:'bugu.sme.stem-upload/v1',profile:'graph-v3',bpm:120}));
 assert.equal(upload(128,{schema:'bugu.sme.stem-upload/v1',profile:'graph-v3',bpm:undefined}).recipe.timing.loop_end,384000);
});
test('preflight timing, media frames and receipt identity cannot be relabelled',()=>{const u=upload(),r=preflight(u);validateStemPreflightReceipt(r,u);for(const mutate of [r=>r.constant_tempo=constantTempoFacts(150),r=>delete r.constant_tempo,r=>r.schema='bugu.sme.stem-preflight/v1',r=>r.scope='fixed_scene_inputs_not_published',r=>r.sources[3].source_frames=384000,r=>r.sources[3].source_frames++,r=>r.published=true,r=>r.recipe_sha256=h('f')]){const x=structuredClone(r);mutate(x);assert.throws(()=>validateStemPreflightReceipt(x,u));}assert.throws(()=>parseStemCheckResult(passedStemCheck(u),upload(150)));});
test('policy discriminants cannot admit new profile through legacy parser or infer BPM',()=>{for(const bpm of bpms){const {d,policy}=draft(bpm);assert.deepEqual(parseV3PolicyFacts(policy),{mode:'constant',bpm});assertV3PolicyTiming(policy,d);assert.throws(()=>parseV3Policy(policy));assert.throws(()=>assertV3PolicyTiming(policy,{...d,constant_tempo:constantTempoFacts(bpm===150?128:150)}));}
 const p=JSON.parse(graphCreatePolicy('graph-constant-tempo-v3',128));for(const patch of [{bpm:121},{bpm:'128'},{bpm:undefined},{generator:'bugu.sme.graph-preview/v1'},{profile:'bounded-directed-scene/v1'},{cue:true}])assert.throws(()=>parseV3PolicyFacts(JSON.stringify({...p,...patch})));
 assert.throws(()=>parseV3PolicyFacts(JSON.stringify(p).replace('"bpm":128','"bpm":128,"bpm":150')));assert.throws(()=>graphCreatePolicy('graph-v3',128));
});
test('draft facts reject unsupported capabilities and source/policy mismatch, and only gain undo redo enter plan',()=>{const f=draft();validateV3Draft(f.d,f.plan,f.planHash);validateFreshGraphDraft(f.d,'graph-constant-tempo-v3',h('a'),f.d.policy_sha256,128);for(const key of ['cue_timing','author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit','stinger_overlay','fixed_sidechain'])assert.throws(()=>validateV3Draft({...f.d,[key]:{}},f.plan,f.planHash));assert.throws(()=>validateFreshGraphDraft(f.d,'graph-v3',h('a'),f.d.policy_sha256));assert.throws(()=>validateFreshGraphDraft(f.d,'graph-constant-tempo-v3',h('a'),f.d.policy_sha256,150));
 const binding={expectedSourceSha256:f.d.draft_sha256,expectedPolicySha256:f.d.policy_sha256};v3CommandToAction({type:'set-layer-gain',...binding,stateId:'one',segmentId:'segment-one',layerId:'layer-one',expectedGainDb:-6,gainDb:-9},f.d);
 for(const type of ['retarget','split-state','merge-state','set-node-position','set-initial-state','set-exit-cue','set-stinger-overlay','set-fixed-sidechain','swap-layer-sounds','add-layer','remove-layer','add-edge','remove-edge'])assert.throws(()=>v3CommandToAction({type,...binding},f.d),e=>e.code==='unsupported_command');
 assert.equal(supportsDraftAudition(f.d),false);
});
test('recovery identity includes immutable timing and SaveAs cannot change BPM',()=>{const {d}=draft();assert.notEqual(v3RecoveryBinding(d).graphHash,v3RecoveryBinding({...d,constant_tempo:constantTempoFacts(150)}).graphHash);const next={...d,generation:1};validateV3Reopened(next,d);assert.throws(()=>validateV3Reopened({...next,constant_tempo:constantTempoFacts(150)},d));});
test('route absolute stop quantizes cumulative native bars, never rounded ticks',()=>{for(const bpm of bpms){const {d}=draft(bpm);const states=Array(9).fill('one');assert.equal(auditionStopAtFrame(d,states),Math.floor(8*constantTempoFacts(bpm).bar_frames/256)*256+51200);}});
test('new stage receipt requires selected timing and all four output hashes',()=>{const u=upload(),r=preflight(u);delete r.sources;delete r.published;delete r.runtime_executed;r.schema='bugu.sme.create-scene-result/constant-tempo-v1';r.scope='ordinary_project_not_runtime_qualified';const expected={recipe:r.recipe_sha256,project:r.project_sha256,spec:r.spec_sha256,script:r.script_sha256,sourceBytes:u.sourceBytes,bpm:128};validateRecipeStageReceipt(r,expected);for(const patch of [{bpm:150},{bpm:undefined},{spec:h('f')}])assert.throws(()=>validateRecipeStageReceipt(r,{...expected,...patch}));});
test('zero-hop bundle/runtime accept explicit timing and reject legacy alias, missing timing or wrong frames',()=>{for(const bpm of bpms){const f=draft(bpm),built=syntheticBundle(f.d,f.policy),m=JSON.parse(built.files['manifest.json']);m.profile='bounded_directed_constant_tempo_v1';m.constant_tempo=f.d.constant_tempo;built.files['manifest.json']=Buffer.from(JSON.stringify(m));built.summary.manifest_sha256=sha256(built.files['manifest.json']);const facts=validateV3Bundle(built.summary,built.draft,built.files),runtime=syntheticZeroHopRuntime(built.files);Object.assign(runtime.report,{constant_tempo:f.d.constant_tempo,held_loop_boundary:false,loop_boundary_frame:null,loop_post_boundary_frames:0});for(const s of runtime.report.resolved_sources)s.frames=f.d.constant_tempo.loop_frames;validateV3Runtime(runtime.report,built.draft,facts,runtime.wav);for(const patch of [{constant_tempo:undefined},{constant_tempo:null},{constant_tempo:constantTempoFacts(bpm===150?128:150)},{constant_tempo:{...f.d.constant_tempo,bar_frames:1}},{held_loop_boundary:true},{loop_boundary_frame:f.d.constant_tempo.loop_frames},{loop_post_boundary_frames:256}])assert.throws(()=>validateV3Runtime({...runtime.report,...patch},built.draft,facts,runtime.wav));runtime.report.resolved_sources[0].frames++;assert.throws(()=>validateV3Runtime(runtime.report,built.draft,facts,runtime.wav));for(const patch of [{profile:'bounded_directed_scene_v3'},{constant_tempo:undefined},{constant_tempo:constantTempoFacts(bpm===150?128:150)}]){const files={...built.files,'manifest.json':Buffer.from(JSON.stringify({...m,...patch}))};assert.throws(()=>validateV3Bundle({...built.summary,manifest_sha256:sha256(files['manifest.json'])},built.draft,files));}}});
test('original-source audition uses exact selected canonical loop, preserving old default',()=>{for(const bpm of bpms){const frames=constantTempoFacts(bpm).loop_frames,b=Buffer.alloc(44+frames*2);b.write('RIFF');b.writeUInt32LE(b.length-8,4);b.write('WAVEfmt ',8);b.writeUInt32LE(16,16);b.writeUInt16LE(1,20);b.writeUInt16LE(1,22);b.writeUInt32LE(48000,24);b.writeUInt32LE(96000,28);b.writeUInt16LE(2,32);b.writeUInt16LE(16,34);b.write('data',36);b.writeUInt32LE(frames*2,40);validateSourceAuditionWav(b,frames);assert.throws(()=>validateSourceAuditionWav(b,frames+1));if(bpm!==120)assert.throws(()=>validateSourceAuditionWav(b));}});

test('canonical tempo comparison requires own exact fields but ignores JSON prototypes and order',async()=>{
 const {constantTempoFacts,isConstantTempo,sameConstantTempo}=await import('../constant_tempo.ts');
 for(const bpm of [120,125,128,144,150]){const t=constantTempoFacts(bpm),nullProto=Object.assign(Object.create(null),t),reversed=Object.fromEntries(Object.entries(t).reverse());assert.equal(sameConstantTempo(t,nullProto),true);assert.equal(sameConstantTempo(t,reversed),true);assert.equal(sameConstantTempo(t,constantTempoFacts(bpm===120?125:120)),false);const inherited=Object.assign(Object.create({bpm}),t);delete inherited.bpm;inherited.extra=1;assert.equal(isConstantTempo(inherited),false);assert.equal(sameConstantTempo(t,inherited),false);assert.equal(isConstantTempo(Object.create(t)),false);assert.equal(sameConstantTempo(null,null),false);assert.equal(sameConstantTempo(undefined,undefined),false);}
});

function editable(bpm=128){
 const f=draft(bpm);Object.assign(f.d,{
 constant_tempo_edit:{schema:'bugu.sme.constant-tempo-edit/v1'},
 author_layout:{schema:'bugu.sme.canvas-layout/v1',positions:[]},
 initial_state_edit:{schema:'bugu.sme.initial-state-edit/v1'},
 layer_sound_swap:{schema:'bugu.sme.layer-sound-swap/v1',different_states:true},
 layer_membership_edit:{schema:'bugu.sme.layer-membership-edit/v1',min_tracks:1,max_tracks:4,max_total_tracks:16,available_sound_ids:Array.from({length:14},(_,i)=>'unused-'+i)}
 });return f;
}
test('additive constant arrangement capability is exact, profile-only, and recovery-bound',()=>{
 for(const bpm of bpms){const f=editable(bpm);validateV3Draft(f.d,f.plan,f.planHash);assert.equal(supportsDraftAudition(f.d),true);
  assert.notEqual(v3RecoveryBinding(f.d).graphHash,v3RecoveryBinding(draft(bpm).d).graphHash);
  validateV3Reopened({...f.d,generation:1},f.d);
  assert.throws(()=>validateV3Reopened({...f.d,generation:1,constant_tempo_edit:undefined},f.d));
  for(const cap of [null,{},true,{schema:'other'},{schema:'bugu.sme.constant-tempo-edit/v1',enabled:true}])assert.throws(()=>validateV3Draft({...f.d,constant_tempo_edit:cap},f.plan,f.planHash));
  assert.throws(()=>validateV3Draft({...f.d,constant_tempo:undefined},f.plan,f.planHash));
  assert.throws(()=>validateV3Draft({...f.d,cue_timing:{}},f.plan,f.planHash));
  for(const key of ['stinger_overlay','fixed_sidechain'])assert.throws(()=>validateV3Draft({...f.d,[key]:{}},f.plan,f.planHash));
  for(const type of ['set-exit-cue','set-stinger-overlay','set-fixed-sidechain','swap','add-track','remove-track'])assert.throws(()=>v3CommandToAction({type},f.d),e=>e.code==='unsupported_command');
 }
});
test('all five tempos admit source-bound arrangement and track edits without mutating timing or source',()=>{
 for(const bpm of bpms){const {d}=editable(bpm),binding={expectedSourceSha256:d.draft_sha256,expectedPolicySha256:d.policy_sha256};
  const extra={id:'layer-extra',name:'Extra',sound_id:'unused-0',sound_name:'Extra',path:'audio/extra.wav',gain_db:-6};
  d.states[0].layers.push(extra);d.layer_membership_edit.available_sound_ids.shift();
  const commands=[
   {type:'set-node-position',stateId:'one',x:100,y:200},
   {type:'set-initial-state',expectedInitialStateId:'one',initialStateId:'two'},
   {type:'split-state',stateId:'one',layerId:'layer-extra',newStateId:'three',newEdgeId:'one-three'},
   {type:'swap-layer-sounds',stateAId:'one',segmentAId:'segment-one',layerAId:'layer-one',expectedSoundAId:'sound-one',stateBId:'two',segmentBId:'segment-two',layerBId:'layer-two',expectedSoundBId:'sound-two'},
   {type:'add-layer',stateId:'two',segmentId:'segment-two',layerId:'new-layer',soundId:'unused-1',expectedLayerCount:1},
   {type:'remove-layer',stateId:'one',segmentId:'segment-one',layerId:'layer-extra',expectedSoundId:'unused-0',expectedGainDb:-6,expectedLayerCount:2},
   {type:'remove-edge',edgeId:'edge-two',expectedFrom:'two',expectedTo:'one'},
   {type:'set-layer-gain',stateId:'one',segmentId:'segment-one',layerId:'layer-one',expectedGainDb:-6,gainDb:-9},
   {type:'undo'},{type:'redo'}
  ];
  for(const c of commands){const before=structuredClone(d),cmd=['undo','redo'].includes(c.type)?c:{...c,...binding};v3CommandToAction(cmd,d);assert.deepEqual(d,before);if(!['undo','redo'].includes(c.type))assert.throws(()=>v3CommandToAction({...cmd,expectedSourceSha256:h('f')},d),e=>e.code==='stale_graph');}
  const three=structuredClone(d);three.states.push({id:'three',name:'Three',segment_id:'segment-three',layers:[{...extra,id:'third-layer',sound_id:'unused-2'}]});three.edges=[{id:'edge-one',from:'one',to:'two'},{id:'leaf',from:'one',to:'three'}];
  for(const c of [{type:'merge-state',stateId:'three',expectedPredecessorId:'one',expectedEdgeId:'leaf'},{type:'add-edge',edgeId:'two-three',fromId:'two',toId:'three'},{type:'retarget',edgeId:'leaf',expectedFrom:'one',expectedTo:'three',newFrom:'two',newTo:'three'}])v3CommandToAction({...c,...binding},three);
 }
});
test('new marker does not replace individual native capabilities or retained-source bounds',()=>{
 const {d,plan,planHash}=editable(),binding={expectedSourceSha256:d.draft_sha256,expectedPolicySha256:d.policy_sha256};
 for(const [key,command] of [
  ['author_layout',{type:'set-node-position',stateId:'one',x:1,y:2}],
  ['initial_state_edit',{type:'set-initial-state',expectedInitialStateId:'one',initialStateId:'two'}],
  ['layer_sound_swap',{type:'swap-layer-sounds',stateAId:'one',segmentAId:'segment-one',layerAId:'layer-one',expectedSoundAId:'sound-one',stateBId:'two',segmentBId:'segment-two',layerBId:'layer-two',expectedSoundBId:'sound-two'}],
  ['layer_membership_edit',{type:'add-layer',stateId:'one',segmentId:'segment-one',layerId:'new-layer',soundId:'unused-0',expectedLayerCount:1}]
 ]){const missing=structuredClone(d);delete missing[key];assert.throws(()=>v3CommandToAction({...command,...binding},missing),e=>e.code==='unsupported_command');}
 const bad=structuredClone(d);bad.layer_membership_edit.available_sound_ids.pop();assert.throws(()=>validateV3Draft(bad,plan,planHash));
 assert.throws(()=>v3CommandToAction({type:'add-layer',...binding,stateId:'one',segmentId:'segment-one',layerId:'new-layer',soundId:'external-sound',expectedLayerCount:1},d),e=>e.code==='unavailable_sound');
 assert.throws(()=>v3CommandToAction({type:'remove-layer',...binding,stateId:'one',segmentId:'segment-one',layerId:'layer-one',expectedSoundId:'sound-one',expectedGainDb:-6,expectedLayerCount:1},d));
 assert.throws(()=>v3CommandToAction({type:'remove-edge',...binding,edgeId:'edge-one',expectedFrom:'one',expectedTo:'two'},d),e=>e.code==='unreachable_graph');
});

test('constant checkpoint capability is separate, exact, profile-only and recovery-bound',()=>{
 for(const bpm of bpms){
  const f=draft(bpm),cap={schema:'bugu.sme.constant-tempo-checkpoint/v1'},d={...f.d,constant_tempo_checkpoint:cap};
  validateV3Draft(d,f.plan,f.planHash);
  assert.notEqual(v3RecoveryBinding(d).graphHash,v3RecoveryBinding(f.d).graphHash);
  validateV3Reopened({...d,generation:1},d);
  assert.throws(()=>validateV3Reopened({...d,generation:1,constant_tempo_checkpoint:undefined},d));
  for(const marker of [null,{},true,{schema:'other'},{...cap,enabled:true}])assert.throws(()=>validateV3Draft({...d,constant_tempo_checkpoint:marker},f.plan,f.planHash));
  assert.throws(()=>validateV3Draft({...d,constant_tempo:undefined},f.plan,f.planHash));
 }
});

test('constant media capability is separate, exact, profile-only and recovery-bound',()=>{
 for(const bpm of bpms){
  const f=draft(bpm),cap={schema:'bugu.sme.constant-tempo-media-update/v1'},d={...f.d,constant_tempo_media_update:cap};
  validateV3Draft(d,f.plan,f.planHash);assert.notEqual(v3RecoveryBinding(d).graphHash,v3RecoveryBinding(f.d).graphHash);
  validateV3Reopened({...d,generation:1},d);assert.throws(()=>validateV3Reopened({...d,generation:1,constant_tempo_media_update:undefined},d));
  for(const marker of [null,{},true,{schema:'other'},{...cap,enabled:true}])assert.throws(()=>validateV3Draft({...d,constant_tempo_media_update:marker},f.plan,f.planHash));
  for(const patch of [{constant_tempo:undefined},{cue_timing:{}},{stinger_overlay:{}},{fixed_sidechain:{}}])assert.throws(()=>validateV3Draft({...d,...patch},f.plan,f.planHash));
 }
});

function stingerArrangement(bpm=128){const f=editable(bpm);delete f.d.constant_tempo_edit;Object.assign(f.d,{constant_tempo_stinger_edit:{schema:'bugu.sme.constant-tempo-stinger-edit/v1'},constant_tempo_stinger_arrangement:{schema:'bugu.sme.constant-tempo-stinger-arrangement/v1'},stinger_overlay:{definition:JSON.stringify({schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:'0000000000000001',source_path:'audio/stinger.wav',audio_sha256:h('f'),frames:1,sync:'next_bar'}),runtime_qualified:false,requires_explicit_overlay_bundle:true}});return f;}
test('Stinger arrangement marker is explicit, exact and requires complete bounded native projections',()=>{
 for(const bpm of bpms){const {d,plan,planHash}=stingerArrangement(bpm);validateV3Draft(d,plan,planHash);
  for(const value of [null,{},true,{schema:'other'},{schema:'bugu.sme.constant-tempo-stinger-arrangement/v1',extra:true}])assert.throws(()=>validateV3Draft({...d,constant_tempo_stinger_arrangement:value},plan,planHash));
  for(const key of ['constant_tempo_stinger_edit','stinger_overlay','constant_tempo','author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit']){const x=structuredClone(d);delete x[key];assert.throws(()=>validateV3Draft(x,plan,planHash),key);}
  for(const [key,value] of [['constant_tempo_edit',{schema:'bugu.sme.constant-tempo-edit/v1'}],['constant_tempo_checkpoint',{schema:'bugu.sme.constant-tempo-checkpoint/v1'}],['constant_tempo_media_update',{schema:'bugu.sme.constant-tempo-media-update/v1'}],['fixed_sidechain',{}],['cue_timing',{}]])assert.throws(()=>validateV3Draft({...d,[key]:value},plan,planHash));
 }
});
test('new Stinger arrangement admits source-bound graph commands but old narrow role stays narrow',()=>{
 const {d,plan,planHash}=stingerArrangement(),binding={expectedSourceSha256:d.draft_sha256,expectedPolicySha256:d.policy_sha256};
 const commands=[{type:'set-node-position',stateId:'one',x:100,y:200},{type:'set-initial-state',expectedInitialStateId:'one',initialStateId:'two'},{type:'swap-layer-sounds',stateAId:'one',segmentAId:'segment-one',layerAId:'layer-one',expectedSoundAId:'sound-one',stateBId:'two',segmentBId:'segment-two',layerBId:'layer-two',expectedSoundBId:'sound-two'},{type:'add-layer',stateId:'two',segmentId:'segment-two',layerId:'new-layer',soundId:'unused-1',expectedLayerCount:1},{type:'remove-edge',edgeId:'edge-two',expectedFrom:'two',expectedTo:'one'}];
 const old=structuredClone(d);for(const key of ['constant_tempo_stinger_arrangement','author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit'])delete old[key];validateV3Draft(old,plan,planHash);
 for(const c of commands){v3CommandToAction({...c,...binding},d);assert.throws(()=>v3CommandToAction({...c,...binding},old),e=>e.code==='unsupported_command');assert.throws(()=>v3CommandToAction({...c,...binding,expectedSourceSha256:h('e')},d),e=>e.code==='stale_graph');}
 for(const type of ['set-exit-cue','set-fixed-sidechain'])assert.throws(()=>v3CommandToAction({type},d),e=>e.code==='unsupported_command');
});
test('Stinger arrangement and retained-source capability facts are recovery and save bound',()=>{
 const {d}=stingerArrangement();validateV3Reopened({...d,generation:1},d);
 for(const key of ['constant_tempo_stinger_arrangement','author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit']){const x=structuredClone(d);delete x[key];assert.throws(()=>validateV3Reopened({...x,generation:1},d));assert.notEqual(v3RecoveryBinding(x).graphHash,v3RecoveryBinding(d).graphHash,key);}
 const changed=structuredClone(d);changed.layer_membership_edit.available_sound_ids.reverse();assert.notEqual(v3RecoveryBinding(changed).graphHash,v3RecoveryBinding(d).graphHash);assert.throws(()=>validateV3Reopened({...changed,generation:1},d));
});
