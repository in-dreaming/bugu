// Synthetic wire validation only, not native or PCM qualification.
import test from 'node:test';
import assert from 'node:assert/strict';
import {constantTempoFacts} from '../constant_tempo.ts';
import {sha256} from '../safety.ts';
import {DSP_HASH,validateConstantTempoSidechainBundle as bundle} from '../constant_tempo_sidechain_bundle.ts';
import {validateConstantTempoStingerBundle as oldStinger} from '../constant_tempo_stinger_bundle.ts';
import {validateSidechainBundle as oldFixed} from '../sidechain_bundle.ts';
const json=x=>Buffer.from(JSON.stringify(x)),id=n=>n.toString(16).padStart(16,'0'),h=n=>String(n).repeat(64);
function fixture(bpm=150,sync='immediate') {
 const tempo=constantTempoFacts(bpm),audio=Buffer.alloc(44+4096*2);audio.write('RIFF');audio.writeUInt32LE(audio.length-8,4);audio.write('WAVEfmt ',8);audio.writeUInt32LE(16,16);audio.writeUInt16LE(1,20);audio.writeUInt16LE(1,22);audio.writeUInt32LE(48000,24);audio.writeUInt32LE(96000,28);audio.writeUInt16LE(2,32);audio.writeUInt16LE(16,34);audio.write('data',36);audio.writeUInt32LE(audio.length-44,40);
 const definition=JSON.stringify({schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:id(90),source_path:'overlay.wav',audio_sha256:sha256(audio),frames:4096,sync});
 const sidechain=JSON.stringify({schema:'bugu.sme.fixed-sidechain-author/v1',profile:'v3_stinger_fixed_bus_sidechain_v1',music_gain_db:-3,sidechain_enabled:true});
 const project=Buffer.from(`[[author_metadata]]\nid = 'bugu.stinger-overlay.v1'\noptional = true\nvalue = '${definition}'\n[[author_metadata]]\nid = 'bugu.fixed-sidechain.v1'\noptional = true\nvalue = '${sidechain}'\n`);
 const policy=json({schema:'bugu.sme.scene-author/v3',profile:'bounded-directed-constant-tempo/v1',generator:'bugu.sme.graph-constant-tempo-preview/v1',bpm,default_route:'lowest-edge-id/v1'});
 const script=json({schema:'bugu.sme.scene-graph-script/v1',actions:[{action_id:1,action:'start',state_id:id(1),at_frame:0,deadline_frame:16384},{action_id:2,action:'stop',state_id:null,at_frame:51200,deadline_frame:102144}]});
 const provenance=json({schema:'bugu.sme.graph-preview-provenance/v1',source_sha256:sha256(project),policy_sha256:sha256(policy),generator:'bugu.sme.graph-constant-tempo-preview/v1',route_binding_sha256:h(2),script_sha256:sha256(script),route_state_ids:[id(1)],route_edge_ids:[],covered_edge_ids:[],graph_edge_count:0,covers_all_graph_edges:true});
 const scene={'bank.smebank':Buffer.from('synthetic bank'),'scene-policy.json':policy,'scene-script.json':script,'preview-provenance.json':provenance};
 const payload=(file,bytes)=>({file,bytes:bytes.length,sha256:sha256(bytes)});
 scene['manifest.json']=json({schema:'bugu.sme.scene-bundle/v3',profile:'bounded_directed_constant_tempo_v1',constant_tempo:tempo,quantum_frames:256,fade_frames:6000,bank:payload('bank.smebank',scene['bank.smebank']),policy:payload('scene-policy.json',policy),script:payload('scene-script.json',script),preview_provenance:payload('preview-provenance.json',provenance),project_sha256:sha256(project),content_sha256:h(3),platform_profile_sha256:h(4),initial_state_id:id(1),states:[{id:id(1),segment_id:id(2),track_count:4}],edges:[],sources:Array.from({length:16},(_,i)=>({sound_id:id(i+100),path:`audio/${i}.wav`,bytes:128,sha256:h(5)}))});
 const outer={'project.toml':project,'overlay.json':Buffer.from(definition),'overlay.wav':audio,'sidechain.json':Buffer.from(sidechain)};outer['envelope.json']=json({schema:'bugu.sme.scene-constant-tempo-stinger-sidechain-bundle/v1',profile:'offline_constant_tempo_v3_resident_stinger_sidechain_v1',bpm,dsp_contract_version:1,dsp_contract_sha256:DSP_HASH,sidechain:payload('sidechain.json',outer['sidechain.json']),project:payload('project.toml',project),overlay:payload('overlay.json',outer['overlay.json']),audio:payload('overlay.wav',audio),scene_manifest:payload('scene/manifest.json',scene['manifest.json']),trigger_at_frame:2048,max_real_voices:9,max_groups:3,max_stingers:1});
 const draft={dirty:false,base_project_sha256:sha256(project),constant_tempo_stinger_sidechain_edit:{schema:'bugu.sme.constant-tempo-stinger-sidechain-edit/v1'},fixed_sidechain:{definition:sidechain,source_only:true,runtime_qualified:false,requires_explicit_sidechain_bundle:true},constant_tempo:tempo,draft_sha256:sha256(project),policy_sha256:sha256(policy),script_sha256:sha256(script),provenance_sha256:sha256(provenance),route_binding_sha256:h(2),stinger_overlay:{definition,runtime_qualified:false,requires_explicit_overlay_bundle:true},states:[{id:'authored-state'}],edges:[],route:{state_ids:['authored-state'],edge_ids:[]}};
 const summary={schema:'bugu.sme.scene-constant-tempo-stinger-sidechain-author-result/v1',scope:'compiled_bundle_integrity_not_runtime_admission',runtime_qualified:false,sidechain_sha256:sha256(outer['sidechain.json']),dsp_contract_sha256:DSP_HASH,bpm,trigger_at_frame:2048,envelope_sha256:sha256(outer['envelope.json']),scene_manifest_sha256:sha256(scene['manifest.json']),audio_sha256:sha256(audio)};
 return {draft,outer,scene,summary,project,audio};
}
const validate=f=>bundle(f.summary,f.draft,f.outer,f.scene,2048,f.project,f.audio);
test('explicit new composition wire binds all five enumerated BPM without qualifying them',()=>{for(const bpm of [120,125,128,144,150])assert.equal(validate(fixture(bpm)).tempo.bpm,bpm);});
for(const [name,change] of Object.entries({
 missingRole:f=>delete f.draft.constant_tempo_stinger_sidechain_edit,
 legacyRole:f=>{delete f.draft.constant_tempo_stinger_sidechain_edit;f.draft.constant_tempo_stinger_edit={schema:'bugu.sme.constant-tempo-stinger-edit/v1'};},
 dirty:f=>f.draft.dirty=true,
 unknownOuter:f=>f.outer.extra=Buffer.from('x'),unknownInner:f=>f.scene.extra=Buffer.from('x'),
 changedAudio:f=>f.audio[44]^=1,
 changedDefinition:f=>f.draft.fixed_sidechain.definition+=' ',
 changedBpm:f=>f.draft.constant_tempo=constantTempoFacts(128),
 oldSummary:f=>f.summary.schema='bugu.sme.scene-sidechain-author-result/v1',
 claimedQualification:f=>f.summary.runtime_qualified=true,
 changedDsp:f=>f.summary.dsp_contract_sha256=h(8)
}))test('new composition refuses '+name,()=>{const f=fixture();change(f);assert.throws(()=>validate(f));});
for(const transform of [s=>s.replace('"bpm":150','"bpm":150.0'),s=>s.replace('"bpm":150','"bpm":15e1'),s=>s.replace('"bpm":150','"bpm":150,"bpm":150'),s=>s.replace(DSP_HASH,h(8))])test('raw envelope exact numeric/duplicate/DSP guard '+String(transform),()=>{const f=fixture();f.outer['envelope.json']=Buffer.from(transform(f.outer['envelope.json'].toString()));f.summary.envelope_sha256=sha256(f.outer['envelope.json']);assert.throws(()=>validate(f));});
test('new composition cannot enter either legacy bundle validator even at 120',()=>{const f=fixture(120);for(const fn of [oldStinger,oldFixed])assert.throws(()=>fn(f.summary,f.draft,f.outer,f.scene,2048,f.project,f.audio));});
