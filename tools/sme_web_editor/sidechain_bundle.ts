/** Explicit fixed sidechain package and lifecycle guards; not a PCM oracle. */
import type {Artifact, DraftV3} from './contracts.ts';
import {assert, fields, hashString, record, sha256} from './safety.ts';
import {validateSidechainBaseline} from './author_metadata_source.ts';
import {parseFixedSidechainDefinition} from './fixed_sidechain_source.ts';
import {parseOverlayDefinition, triggerFrame, validateOverlayAudio} from './stinger_source.ts';
import {validateSidechainSceneBundle, validateSidechainSceneRuntime} from './graph_v3.ts';
import {OUTER_FILES, SCENE_FILES, exactInventory, receiptHash, validateOverlayExecution} from './stinger_bundle.ts';
import type {OverlayBundleFacts, SceneFiles} from './stinger_bundle.ts';

// Independently pinned wire contract. A producer-supplied digest is insufficient.
export const DSP_DESCRIPTOR = 'bugu.fixed-sidechain-dsp/v1;rate=48000;buses=Music,Stinger,Master;channels=2;edges=Music>Master:1,Stinger>Master:1;detector=Stinger.post_bus.peak;peak=1;rms=1;threshold=-18;ratio=4;knee=0;attack=0;hold=0;release=0;lookahead=0;makeup=0;signal_cap=12;automation_cap=0;combined_cap=12;meter=4800;peak_weights=L1_R1_max_not_sum;mono_to_stereo=L0.70710678_R0.70710678;music_gain=authored_integer_db;sidechain_enabled=authored_bool;final_mixer_clip=minus1_plus1';
export const DSP_HASH = sha256(DSP_DESCRIPTOR);
export const SIDECHAIN_OUTER_FILES = [...OUTER_FILES, 'sidechain.json'] as const;
export const SIDECHAIN_RENDER_FILES = ['output.wav', 'report.json', 'script.json', 'scene-policy.json', 'preview-provenance.json', 'bundle-manifest.json', ...SIDECHAIN_OUTER_FILES, 'artifacts.json'] as const;
export type SidechainOuterFiles = Record<typeof SIDECHAIN_OUTER_FILES[number], Buffer>;
export interface SidechainBundleFacts extends OverlayBundleFacts {
  sidechainHash: string;
  config: ReturnType<typeof parseFixedSidechainDefinition>;
}
export function validateSidechainBundle(summary:Record<string,unknown>, draft:DraftV3, outer:SidechainOuterFiles, scene:SceneFiles, requested:unknown, project:Buffer, audio:Buffer):SidechainBundleFacts {
  assert(draft.fixed_sidechain && draft.stinger_overlay && !draft.cue_timing && !draft.dirty, 'unsupported_sidechain_build', 'A saved fixed V3 sidechain project is required.', 409);
  validateSidechainBaseline(project, draft);
  const trigger = triggerFrame(requested), config = parseFixedSidechainDefinition(draft.fixed_sidechain.definition), definition = parseOverlayDefinition(draft.stinger_overlay.definition);
  assert(outer['project.toml'].equals(project) && outer['sidechain.json'].equals(Buffer.from(draft.fixed_sidechain.definition)) && outer['overlay.json'].equals(Buffer.from(draft.stinger_overlay.definition)) && outer['overlay.wav'].equals(audio), 'sidechain_binding_mismatch', 'The package differs from the retained composition.', 422);
  validateOverlayAudio(definition, audio);
  const envelope = fields(JSON.parse(outer['envelope.json'].toString('utf8')), ['schema','profile','dsp_contract_version','dsp_contract_sha256','project','sidechain','overlay','audio','scene_manifest','trigger_at_frame','max_real_voices','max_groups','max_stingers']);
  assert(envelope.schema === 'bugu.sme.scene-sidechain-bundle/v1' && envelope.profile === 'offline_fixed_v3_resident_stinger_sidechain_v1' && envelope.dsp_contract_version === 1 && hashString(envelope.dsp_contract_sha256) === DSP_HASH && envelope.trigger_at_frame === trigger && envelope.max_real_voices === 9 && envelope.max_groups === 3 && envelope.max_stingers === 1, 'invalid_sidechain_bundle', 'The fixed DSP or resource contract differs.', 422);
  for (const [key, file, bytes] of [['project','project.toml',project],['sidechain','sidechain.json',outer['sidechain.json']],['overlay','overlay.json',outer['overlay.json']],['audio','overlay.wav',audio],['scene_manifest','scene/manifest.json',scene['manifest.json']]] as const) {
    const p = fields(envelope[key], ['file','bytes','sha256']);
    assert(p.file === file && p.bytes === bytes.length && hashString(p.sha256) === sha256(bytes), 'sidechain_binding_mismatch', 'A sidechain payload identity differs.', 422);
  }
  fields(summary, ['schema','envelope_sha256','scene_manifest_sha256','audio_sha256','sidechain_sha256','dsp_contract_sha256','trigger_at_frame','runtime_qualified','scope']);
  assert(summary.schema === 'bugu.sme.scene-sidechain-author-result/v1' && summary.scope === 'compiled_bundle_integrity_not_runtime_admission' && summary.runtime_qualified === false && summary.trigger_at_frame === trigger && receiptHash(summary.envelope_sha256) === sha256(outer['envelope.json']) && receiptHash(summary.scene_manifest_sha256) === sha256(scene['manifest.json']) && receiptHash(summary.audio_sha256) === sha256(audio) && receiptHash(summary.sidechain_sha256) === sha256(outer['sidechain.json']) && receiptHash(summary.dsp_contract_sha256) === DSP_HASH, 'invalid_sidechain_bundle', 'The publisher receipt is not bound to this composition.', 422);
  return {scene:validateSidechainSceneBundle(draft,scene), envelopeHash:sha256(outer['envelope.json']), definitionHash:sha256(outer['overlay.json']), audioHash:sha256(audio), definition, trigger, sidechainHash:sha256(outer['sidechain.json']), config};
}
const STATUS_FIELDS = ['installed','install_phase','retire_phase','retirement_frame','retirement_kind','failure','reserved_bytes','graphs','routes','batches','graph_dsp_charged_bytes','graph_allocation_bytes','bus_metadata_bytes'];
const PHASE_FIELDS = ['effective_frame','outcome','phase_context','phase_transport_epoch','phase_asset_generation','phase_plan_id','phase_plan_epoch','phase_id'];
function nonnegative(value:unknown):number {
  assert(Number.isSafeInteger(value) && Number(value) >= 0, 'invalid_sidechain_runtime', 'Invalid bounded sidechain observation.', 422);
  return Number(value);
}
function identity(value:unknown):string {
  assert(typeof value === 'string' && /^[0-9a-f]{16}$/.test(value) && value !== '0000000000000000', 'invalid_sidechain_runtime', 'Invalid exact scene identity.', 422);
  return value;
}
function phase(value:unknown, first:Record<string,unknown>):Record<string,unknown> {
  const p = fields(value, PHASE_FIELDS);
  nonnegative(p.effective_frame);
  for (const key of PHASE_FIELDS.filter(k => k !== 'outcome' && k !== 'effective_frame')) identity(p[key]);
  assert(p.outcome === 'executed' && p.phase_context === identity(first.bank_context) && p.phase_transport_epoch === identity(first.phase_transport_epoch) && p.phase_asset_generation === identity(first.phase_asset_generation), 'invalid_sidechain_runtime', 'The graph phase did not execute in the scene owner.', 422);
  return p;
}
export function validateSidechainLifecycle(value:unknown, scene:Record<string,unknown>, facts:Pick<SidechainBundleFacts,'sidechainHash'|'config'>):NonNullable<Artifact['sidechain']> {
  const s = fields(value, ['definition_sha256','dsp_contract_version','dsp_contract_sha256','music_gain_db','sidechain_enabled','installed','retired','pending_plans_at_close','overlay_slot_at_close','pcm_qualified']);
  assert(receiptHash(s.definition_sha256) === facts.sidechainHash && s.dsp_contract_version === 1 && receiptHash(s.dsp_contract_sha256) === DSP_HASH && s.music_gain_db === facts.config.music_gain_db && s.sidechain_enabled === facts.config.sidechain_enabled && s.pcm_qualified === false && s.pending_plans_at_close === 0 && s.overlay_slot_at_close === false, 'invalid_sidechain_runtime', 'Sidechain identity, qualification scope or close state differs.', 422);
  const installed = fields(s.installed, STATUS_FIELDS), retired = fields(s.retired, STATUS_FIELDS);
  for (const status of [installed, retired]) {
    for (const key of ['reserved_bytes','graphs','routes','batches','graph_dsp_charged_bytes','graph_allocation_bytes','bus_metadata_bytes']) nonnegative(status[key]);
    assert(status.failure === null && status.batches === 0, 'invalid_sidechain_runtime', 'The graph retained a failure or pending batch.', 422);
  }
  assert(Array.isArray(scene.requests) && scene.requests.length > 1 && Array.isArray(scene.stages) && scene.stages.length > 0, 'invalid_sidechain_runtime', 'Missing scene phase observations.', 422);
  const first = record(scene.requests[0]), start = record(scene.stages[0]);
  const install = phase(installed.install_phase, first);
  assert(installed.installed === true && installed.graphs === 1 && installed.routes === 1 && Number(installed.reserved_bytes) > 0 && Number(installed.graph_allocation_bytes) > 0 && Number(installed.graph_dsp_charged_bytes) > 0 && Number(installed.reserved_bytes) >= Number(installed.graph_allocation_bytes) + Number(installed.bus_metadata_bytes) && installed.retire_phase === null && installed.retirement_kind === null && installed.retirement_frame === null && Number(install.effective_frame) < nonnegative(start.entry_frame), 'invalid_sidechain_runtime', 'The fixed graph was not installed before Start.', 422);
  const retainedInstall = phase(retired.install_phase, first);
  assert(retired.installed === false && ['reserved_bytes','graphs','routes','batches','graph_dsp_charged_bytes','graph_allocation_bytes','bus_metadata_bytes'].every(k => retired[k] === 0) && PHASE_FIELDS.every(k => retainedInstall[k] === install[k]), 'invalid_sidechain_runtime', 'The graph or route was retained at close.', 422);
  const retirement = nonnegative(retired.retirement_frame), end = nonnegative(record(scene.requests.at(-1)).submitted_frame);
  assert(retirement >= end && retirement <= nonnegative(scene.rendered_frames), 'invalid_sidechain_runtime', 'Graph retirement is outside the observed close interval.', 422);
  if (retired.retirement_kind === 'scheduled') {
    const p = phase(retired.retire_phase, first);
    assert(p.effective_frame === retirement, 'invalid_sidechain_runtime', 'Retirement did not match its real phase receipt.', 422);
  } else assert(retired.retirement_kind === 'render_shutdown' && retired.retire_phase === null, 'invalid_sidechain_runtime', 'Render shutdown must not fabricate a scheduled retirement.', 422);
  return {musicGainDb:facts.config.music_gain_db, sidechainEnabled:facts.config.sidechain_enabled, dspContractSha256:DSP_HASH, installedFrame:Number(install.effective_frame), retiredFrame:retirement, retirementKind:retired.retirement_kind as 'scheduled'|'render_shutdown', resourcesReleased:true};
}
export function validateSidechainRuntime(raw:Record<string,unknown>, draft:DraftV3, facts:SidechainBundleFacts, wav:Buffer):{overlay:ReturnType<typeof validateOverlayExecution>;sidechain:NonNullable<Artifact['sidechain']>} {
  fields(raw, ['schema','qualification','pcm_qualified','scene','overlay','sidechain']);
  assert(raw.schema === 'bugu.sme.scene-sidechain-report/v1' && raw.qualification === 'runtime_execution_only' && raw.pcm_qualified === false, 'invalid_sidechain_runtime', 'Expected the explicit sidechain runtime report.', 422);
  const scene = record(raw.scene);
  validateSidechainSceneRuntime(scene, draft, facts.scene, wav);
  return {overlay:validateOverlayExecution(raw.overlay,scene,facts), sidechain:validateSidechainLifecycle(raw.sidechain,scene,facts)};
}
export function validateSidechainArtifacts(files:Record<string,Buffer>, outer:SidechainOuterFiles, scene:SceneFiles):void {
  exactInventory(Object.keys(files), SIDECHAIN_RENDER_FILES);
  for (const name of SIDECHAIN_OUTER_FILES) assert(files[name].equals(outer[name]), 'sidechain_binding_mismatch', 'A retained outer input changed during rendering.', 422);
  for (const [copy, input] of [['script.json','scene-script.json'],['scene-policy.json','scene-policy.json'],['preview-provenance.json','preview-provenance.json'],['bundle-manifest.json','manifest.json']] as const) assert(files[copy].equals(scene[input]), 'sidechain_binding_mismatch', 'A retained scene input changed during rendering.', 422);
  const a = fields(JSON.parse(files['artifacts.json'].toString('utf8')), ['schema','result','files','listed_bytes','output_budget_bytes','self_hash_excluded']);
  assert(a.schema === 'bugu.sme.scene-sidechain-artifacts/v1' && a.result === 'passed' && a.output_budget_bytes === 8*1024*1024 && a.self_hash_excluded === true && Array.isArray(a.files) && a.files.length === SIDECHAIN_RENDER_FILES.length-1, 'invalid_sidechain_artifacts', 'Invalid sidechain artifact inventory.', 422);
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
