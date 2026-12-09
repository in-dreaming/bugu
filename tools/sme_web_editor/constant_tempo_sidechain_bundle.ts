import {validateSidechainLifecycle} from './sidechain_bundle.ts';
import {isConstantTempo} from './constant_tempo.ts';
import {integerJson,validateConstantTempoOverlayExecution} from './constant_tempo_stinger_bundle.ts';
/** Explicit fixed sidechain package and lifecycle guards; not a PCM oracle. */
import type {Artifact, DraftV3} from './contracts.ts';
import {assert, fields, hashString, record, sha256} from './safety.ts';
import {validateSidechainBaseline} from './author_metadata_source.ts';
import {parseFixedSidechainDefinition} from './fixed_sidechain_source.ts';
import {parseOverlayDefinition, triggerFrame, validateOverlayAudio} from './stinger_source.ts';
import {supportsConstantTempoStingerSidechainEdit, validateConstantTempoSidechainSceneBundle, validateConstantTempoSidechainSceneRuntime} from './graph_v3.ts';
import {OUTER_FILES, SCENE_FILES, exactInventory, receiptHash, validateOverlayExecution} from './stinger_bundle.ts';
import type {OverlayBundleFacts, SceneFiles} from './stinger_bundle.ts';

// Independently pinned wire contract. A producer-supplied digest is insufficient.
export const DSP_DESCRIPTOR = 'bugu.fixed-sidechain-dsp/v1;rate=48000;buses=Music,Stinger,Master;channels=2;edges=Music>Master:1,Stinger>Master:1;detector=Stinger.post_bus.peak;peak=1;rms=1;threshold=-18;ratio=4;knee=0;attack=0;hold=0;release=0;lookahead=0;makeup=0;signal_cap=12;automation_cap=0;combined_cap=12;meter=4800;peak_weights=L1_R1_max_not_sum;mono_to_stereo=L0.70710678_R0.70710678;music_gain=authored_integer_db;sidechain_enabled=authored_bool;final_mixer_clip=minus1_plus1';
export const DSP_HASH = sha256(DSP_DESCRIPTOR);
export const SIDECHAIN_OUTER_FILES = [...OUTER_FILES, 'sidechain.json'] as const;
export const SIDECHAIN_RENDER_FILES = ['output.wav', 'report.json', 'script.json', 'scene-policy.json', 'preview-provenance.json', 'bundle-manifest.json', ...SIDECHAIN_OUTER_FILES, 'artifacts.json'] as const;
export type SidechainOuterFiles = Record<typeof SIDECHAIN_OUTER_FILES[number], Buffer>;
export interface SidechainBundleFacts extends OverlayBundleFacts {
  tempo: NonNullable<DraftV3['constant_tempo']>;
  sidechainHash: string;
  config: ReturnType<typeof parseFixedSidechainDefinition>;
}
export function validateConstantTempoSidechainBundle(summary:Record<string,unknown>, draft:DraftV3, outer:SidechainOuterFiles, scene:SceneFiles, requested:unknown, project:Buffer, audio:Buffer):SidechainBundleFacts {
  assert(supportsConstantTempoStingerSidechainEdit(draft) && draft.fixed_sidechain && draft.stinger_overlay && !draft.cue_timing && !draft.dirty, 'unsupported_sidechain_build', 'A saved fixed V3 sidechain project is required.', 409);
  exactInventory(Object.keys(outer),SIDECHAIN_OUTER_FILES);exactInventory(Object.keys(scene),SCENE_FILES);integerJson(scene['manifest.json']);
  validateSidechainBaseline(project, draft);
  const trigger = triggerFrame(requested), config = parseFixedSidechainDefinition(draft.fixed_sidechain.definition), definition = parseOverlayDefinition(draft.stinger_overlay.definition);
  assert(outer['project.toml'].equals(project) && outer['sidechain.json'].equals(Buffer.from(draft.fixed_sidechain.definition)) && outer['overlay.json'].equals(Buffer.from(draft.stinger_overlay.definition)) && outer['overlay.wav'].equals(audio), 'sidechain_binding_mismatch', 'The package differs from the retained composition.', 422);
  validateOverlayAudio(definition, audio);
  const envelope = fields(integerJson(outer['envelope.json']), ['schema','profile','bpm','dsp_contract_version','dsp_contract_sha256','project','sidechain','overlay','audio','scene_manifest','trigger_at_frame','max_real_voices','max_groups','max_stingers']);
  assert(envelope.schema === 'bugu.sme.scene-constant-tempo-stinger-sidechain-bundle/v1' && envelope.profile === 'offline_constant_tempo_v3_resident_stinger_sidechain_v1' && isConstantTempo(draft.constant_tempo) && envelope.bpm===draft.constant_tempo.bpm && envelope.dsp_contract_version === 1 && hashString(envelope.dsp_contract_sha256) === DSP_HASH && envelope.trigger_at_frame === trigger && envelope.max_real_voices === 9 && envelope.max_groups === 3 && envelope.max_stingers === 1, 'invalid_sidechain_bundle', 'The fixed DSP or resource contract differs.', 422);
  for (const [key, file, bytes] of [['project','project.toml',project],['sidechain','sidechain.json',outer['sidechain.json']],['overlay','overlay.json',outer['overlay.json']],['audio','overlay.wav',audio],['scene_manifest','scene/manifest.json',scene['manifest.json']]] as const) {
    const p = fields(envelope[key], ['file','bytes','sha256']);
    assert(p.file === file && p.bytes === bytes.length && hashString(p.sha256) === sha256(bytes), 'sidechain_binding_mismatch', 'A sidechain payload identity differs.', 422);
  }
  fields(summary, ['schema','bpm','envelope_sha256','scene_manifest_sha256','audio_sha256','sidechain_sha256','dsp_contract_sha256','trigger_at_frame','runtime_qualified','scope']);
  assert(summary.schema === 'bugu.sme.scene-constant-tempo-stinger-sidechain-author-result/v1' && summary.bpm===draft.constant_tempo!.bpm && summary.scope === 'compiled_bundle_integrity_not_runtime_admission' && summary.runtime_qualified === false && summary.trigger_at_frame === trigger && receiptHash(summary.envelope_sha256) === sha256(outer['envelope.json']) && receiptHash(summary.scene_manifest_sha256) === sha256(scene['manifest.json']) && receiptHash(summary.audio_sha256) === sha256(audio) && receiptHash(summary.sidechain_sha256) === sha256(outer['sidechain.json']) && receiptHash(summary.dsp_contract_sha256) === DSP_HASH, 'invalid_sidechain_bundle', 'The publisher receipt is not bound to this composition.', 422);
  return {tempo:draft.constant_tempo!,scene:validateConstantTempoSidechainSceneBundle(draft,scene), envelopeHash:sha256(outer['envelope.json']), definitionHash:sha256(outer['overlay.json']), audioHash:sha256(audio), definition, trigger, sidechainHash:sha256(outer['sidechain.json']), config};
}
export function validateConstantTempoSidechainRuntime(raw:Record<string,unknown>, draft:DraftV3, facts:SidechainBundleFacts, wav:Buffer):{overlay:ReturnType<typeof validateOverlayExecution>;sidechain:NonNullable<Artifact['sidechain']>} {
  fields(raw, ['schema','profile','bpm','runtime_config','qualification','pcm_qualified','scene','overlay','sidechain']);
  assert(raw.schema === 'bugu.sme.scene-constant-tempo-stinger-sidechain-report/v1' && raw.qualification === 'runtime_execution_only' && raw.pcm_qualified === false, 'invalid_sidechain_runtime', 'Expected the explicit sidechain runtime report.', 422);
  assert(raw.profile==='offline_constant_tempo_v3_resident_stinger_sidechain_v1'&&raw.bpm===facts.tempo.bpm,'invalid_sidechain_runtime','Runtime profile or BPM changed.',422);
  const config=fields(raw.runtime_config,['kind','quantum_frames','min_plan_lead_frames','late_race_budget_frames']);assert(config.kind==='offline'&&config.quantum_frames===256&&config.min_plan_lead_frames===64&&config.late_race_budget_frames===64,'invalid_sidechain_runtime','Scheduler configuration changed.',422);
  const scene = record(raw.scene);
  validateConstantTempoSidechainSceneRuntime(scene, draft, facts.scene, wav);
  return {overlay:validateConstantTempoOverlayExecution(raw.overlay,scene,facts), sidechain:validateSidechainLifecycle(raw.sidechain,scene,facts)};
}
export function validateConstantTempoSidechainArtifacts(files:Record<string,Buffer>, outer:SidechainOuterFiles, scene:SceneFiles):void {
  exactInventory(Object.keys(files), SIDECHAIN_RENDER_FILES);
  for (const name of SIDECHAIN_OUTER_FILES) assert(files[name].equals(outer[name]), 'sidechain_binding_mismatch', 'A retained outer input changed during rendering.', 422);
  for (const [copy, input] of [['script.json','scene-script.json'],['scene-policy.json','scene-policy.json'],['preview-provenance.json','preview-provenance.json'],['bundle-manifest.json','manifest.json']] as const) assert(files[copy].equals(scene[input]), 'sidechain_binding_mismatch', 'A retained scene input changed during rendering.', 422);
  const a = fields(integerJson(files['artifacts.json']), ['schema','result','files','listed_bytes','output_budget_bytes','self_hash_excluded']);
  assert(a.schema === 'bugu.sme.scene-constant-tempo-stinger-sidechain-artifacts/v1' && a.result === 'passed' && a.output_budget_bytes === 8*1024*1024 && a.self_hash_excluded === true && Array.isArray(a.files) && a.files.length === SIDECHAIN_RENDER_FILES.length-1, 'invalid_sidechain_artifacts', 'Invalid sidechain artifact inventory.', 422);
  const seen = new Set<string>(); let total = 0;
  for (const entry of a.files) {
    const p = fields(entry, ['name','bytes','sha256']);
    assert(typeof p.name === 'string' && p.name !== 'artifacts.json' && Object.hasOwn(files,p.name) && !seen.has(p.name), 'invalid_sidechain_artifacts', 'Unknown or repeated sidechain artifact.', 422);
    const bytes = files[p.name];
    assert(p.bytes === bytes.length && receiptHash(p.sha256) === sha256(bytes), 'invalid_sidechain_artifacts', 'A sidechain artifact hash differs.', 422);
    total += bytes.length; seen.add(p.name);
  }
  assert(a.listed_bytes === total && total + files['artifacts.json'].length <= 8*1024*1024, 'invalid_sidechain_artifacts', 'The sidechain output exceeded its bound.', 422);
}
