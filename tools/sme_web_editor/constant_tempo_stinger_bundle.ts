import {rejectFixedSidechainBuild} from './fixed_sidechain_source.ts';
/** Versioned constant-tempo receipts only. Does not qualify native execution or PCM. */
import {manifestJson} from './stem_upload.ts';
import {isConstantTempo,sameConstantTempo} from './constant_tempo.ts';
import type {ConstantTempo} from './constant_tempo.ts';
import {readAuthorMetadata,SIDECHAIN_METADATA} from './author_metadata_source.ts';
import type {DraftV3} from './contracts.ts';
import {assert,fields,hashString,record,sha256} from './safety.ts';
import {supportsConstantTempoStingerEdit,validateConstantTempoOverlaySceneBundle,validateConstantTempoOverlaySceneRuntime} from './graph_v3.ts';
import type {V3BundleFacts} from './graph_v3.ts';
import {parseOverlayDefinition,overlayId,triggerFrame,validateOverlayAudio} from './stinger_source.ts';
export const SCENE_FILES=['bank.smebank','scene-policy.json','scene-script.json','preview-provenance.json','manifest.json'] as const;
export const OUTER_FILES=['envelope.json','project.toml','overlay.json','overlay.wav'] as const;
export const RENDER_FILES=['output.wav','report.json','script.json','scene-policy.json','preview-provenance.json','bundle-manifest.json',...OUTER_FILES,'artifacts.json'] as const;
export type SceneFiles=Record<typeof SCENE_FILES[number],Buffer>;
export type OuterFiles=Record<typeof OUTER_FILES[number],Buffer>;
export function receiptHash(value:unknown):string {return hashString(Array.isArray(value)&&value.length===64&&value.every(n=>Number.isInteger(n)&&n>=0&&n<=127)?String.fromCharCode(...value as number[]):value);}
export function exactInventory(actual:string[],expected:readonly string[]):void {assert(JSON.stringify([...actual].sort())===JSON.stringify([...expected].sort()),'invalid_overlay_inventory','Unexpected explicit Stinger artifact inventory.',422);}
/** Native envelopes and inventories contain integer numeric lexemes only. */
export function integerJson(bytes:Buffer):unknown {
 const parsed=manifestJson(bytes),tokens=bytes.toString('utf8').replace(/"(?:[^"\\]|\\.)*"/g,'""').match(/-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?/g)??[];
 assert(tokens.every(token=>/^(?:0|[1-9]\d*)$/.test(token)&&Number.isSafeInteger(Number(token))),'invalid_overlay_bundle','Receipt requires exact nonnegative integer numeric fields.',422);
 return parsed;
}
export interface ConstantTempoStingerBundleFacts {scene:V3BundleFacts;tempo:ConstantTempo;envelopeHash:string;definitionHash:string;audioHash:string;definition:ReturnType<typeof parseOverlayDefinition>;trigger:number}
export function validateConstantTempoStingerBundle(summary:Record<string,unknown>,draft:DraftV3,outer:OuterFiles,scene:SceneFiles,requested:unknown,project:Buffer,audio:Buffer):ConstantTempoStingerBundleFacts {
 rejectFixedSidechainBuild(draft);
 assert(supportsConstantTempoStingerEdit(draft)&&draft.stinger_overlay&&isConstantTempo(draft.constant_tempo)&&!draft.dirty,'unsupported_overlay','Saved explicit constant-tempo V3 Stinger project required.',409);
 exactInventory(Object.keys(outer),OUTER_FILES);exactInventory(Object.keys(scene),SCENE_FILES);
 integerJson(scene['manifest.json']);
 const metadata=readAuthorMetadata(project);
 assert(!metadata.has(SIDECHAIN_METADATA)&&metadata.get('bugu.stinger-overlay.v1')===draft.stinger_overlay.definition,'overlay_binding_mismatch','Authored overlay metadata differs or declares unsupported sidechain.',422);
 const trigger=triggerFrame(requested),definition=parseOverlayDefinition(draft.stinger_overlay.definition);
 assert(outer['project.toml'].equals(project)&&sha256(project)===draft.draft_sha256&&outer['overlay.json'].toString('utf8')===draft.stinger_overlay.definition&&outer['overlay.wav'].equals(audio),'overlay_binding_mismatch','Outer package differs from the captured project or retained WAV.',422);
 validateOverlayAudio(definition,audio);assert(sha256(audio)===definition.audio_sha256,'overlay_binding_mismatch','Retained WAV hash changed.',422);
 const m=fields(integerJson(outer['envelope.json']),['schema','profile','bpm','project','overlay','audio','scene_manifest','trigger_at_frame','max_real_voices','max_groups','max_stingers']);
 assert(m.schema==='bugu.sme.scene-constant-tempo-stinger-bundle/v1'&&m.profile==='offline_constant_tempo_v3_resident_stinger_v1'&&m.bpm===draft.constant_tempo.bpm&&m.trigger_at_frame===trigger&&m.max_real_voices===9&&m.max_groups===3&&m.max_stingers===1,'invalid_overlay_bundle','Invalid explicit Stinger envelope or resource contract.',422);
 for(const [key,file,bytes] of [['project','project.toml',outer['project.toml']],['overlay','overlay.json',outer['overlay.json']],['audio','overlay.wav',audio],['scene_manifest','scene/manifest.json',scene['manifest.json']]] as const){const p=fields(m[key],['file','bytes','sha256']);assert(p.file===file&&p.bytes===bytes.length&&hashString(p.sha256)===sha256(bytes),'overlay_binding_mismatch','Outer payload identity differs.',422);}
 fields(summary,['schema','envelope_sha256','scene_manifest_sha256','audio_sha256','trigger_at_frame','bpm','scope']);
 assert(summary.schema==='bugu.sme.scene-constant-tempo-stinger-author-result/v1'&&summary.scope==='compiled_bundle_integrity_not_runtime_admission'&&summary.bpm===draft.constant_tempo.bpm&&summary.trigger_at_frame===trigger&&receiptHash(summary.envelope_sha256)===sha256(outer['envelope.json'])&&receiptHash(summary.scene_manifest_sha256)===sha256(scene['manifest.json'])&&receiptHash(summary.audio_sha256)===sha256(audio),'invalid_overlay_bundle','Publisher receipt is not bound to the envelope.',422);
 return {scene:validateConstantTempoOverlaySceneBundle(draft,scene),tempo:{...draft.constant_tempo},envelopeHash:sha256(outer['envelope.json']),definitionHash:sha256(outer['overlay.json']),audioHash:sha256(audio),definition,trigger};
}
export interface OverlayExecution {eventId:string;sync:string;requestedFrame:number;effectiveFrame:number;boundaryFrame:number;drainedFrame:number;acknowledged:true}
export function validateConstantTempoStingerRuntime(raw:Record<string,unknown>,draft:DraftV3,b:ConstantTempoStingerBundleFacts,wav:Buffer):OverlayExecution {
 rejectFixedSidechainBuild(draft);
 assert(isConstantTempo(b.tempo)&&sameConstantTempo(draft.constant_tempo,b.tempo),'invalid_overlay_runtime','Runtime timing differs from the captured bundle.',422);
 fields(raw,['schema','scene','overlay']);assert(raw.schema==='bugu.sme.scene-constant-tempo-stinger-report/v1','invalid_overlay_runtime','Expected explicit mixed runtime report.',422);
 const scene=record(raw.scene);
 validateConstantTempoOverlaySceneRuntime(scene,draft,b.scene,wav);
 return validateConstantTempoOverlayExecution(raw.overlay,scene,b);
}
/** Timing observations for this version only, after the explicit scene validation. */
export function validateConstantTempoOverlayExecution(input:unknown,scene:Record<string,unknown>,b:ConstantTempoStingerBundleFacts):OverlayExecution {
 const o=fields(input,['envelope_sha256','definition_sha256','audio_sha256','event_id','sync','requested_frame','submitted_frame','ticket_serial','binding_serial','asset_generation','transport_epoch','device_epoch','accepted_frame','accepted_control_tick','accepted_input_order','phase_context','phase_transport_epoch','phase_asset_generation','effective_frame','phase_plan_id','phase_id','phase_plan_epoch','terminal_reason','boundary_frame','last_sample_frame','preparation_failure','drained_observed_frame','acknowledged','real_voice_budget','group_budget','stinger_budget']);
 const n=(v:unknown)=>{assert(Number.isSafeInteger(v)&&Number(v)>=0&&Number(v)<=Number(scene.rendered_frames),'invalid_overlay_runtime','Invalid overlay observation frame.',422);return Number(v);};
 const stages=scene.stages as Record<string,unknown>[],requests=scene.requests as Record<string,unknown>[];
 const origin=n(stages[0].entry_frame),accepted=n(o.accepted_frame),minimum=accepted+128,period=b.definition.sync==='next_beat'?b.tempo.bar_frames/4:b.tempo.bar_frames;
 const expected=b.definition.sync==='immediate'?minimum:origin+Math.ceil((minimum-origin)/period)*period;
 const start=n(o.effective_frame),end=n(o.boundary_frame),drain=n(o.drained_observed_frame);
 assert(receiptHash(o.envelope_sha256)===b.envelopeHash&&receiptHash(o.definition_sha256)===b.definitionHash&&receiptHash(o.audio_sha256)===b.audioHash&&overlayId(o.event_id)===b.definition.stinger_id&&o.sync===b.definition.sync,'invalid_overlay_runtime','Overlay receipt identity differs from the source.',422);
 assert(o.requested_frame===b.trigger&&o.submitted_frame===b.trigger&&accepted===b.trigger&&accepted>=origin&&start===expected&&end===start+b.definition.frames&&o.last_sample_frame===end-1&&o.terminal_reason==='natural'&&o.preparation_failure===null&&drain>=end&&o.acknowledged===true,'invalid_overlay_runtime','Overlay did not execute and naturally drain at its requested synchronization.',422);
 assert(start>n(stages[0].compare_start_frame)&&end<n(requests.at(-1)!.submitted_frame),'invalid_overlay_runtime','Overlay must complete within the scene before Stop.',422);
 for(const k of ['accepted_control_tick','accepted_input_order','device_epoch'])assert(Number.isSafeInteger(o[k])&&Number(o[k])>0,'invalid_overlay_runtime','Missing overlay acceptance observation.',422);
 assert(o.ticket_serial===1&&o.binding_serial===1&&o.real_voice_budget===9&&o.group_budget===3&&o.stinger_budget===1,'invalid_overlay_runtime','Invalid overlay ticket or resource budget.',422);
 for(const k of ['asset_generation','transport_epoch','phase_context','phase_transport_epoch','phase_asset_generation','phase_plan_id','phase_id','phase_plan_epoch'])overlayId(o[k]);
 assert(o.asset_generation===o.phase_asset_generation&&o.asset_generation===requests[0].asset_generation&&o.transport_epoch===o.phase_transport_epoch&&o.transport_epoch===requests[0].phase_transport_epoch&&o.phase_context===requests[0].phase_context&&requests.every(r=>r.phase_plan_id!==o.phase_plan_id),'invalid_overlay_runtime','Overlay phase ownership differs from scene transport.',422);
 for(const t of scene.transitions as Record<string,unknown>[])assert(b.trigger<n(t.onset_frame)||b.trigger>=n(t.settled_frame),'invalid_overlay_runtime','Overlay was requested during an unsupported active fade.',422);
 return {eventId:b.definition.stinger_id,sync:b.definition.sync,requestedFrame:b.trigger,effectiveFrame:start,boundaryFrame:end,drainedFrame:drain,acknowledged:true};
}
export function validateConstantTempoStingerArtifacts(files:Record<string,Buffer>,outer:OuterFiles,scene:SceneFiles):void {
 exactInventory(Object.keys(files),RENDER_FILES);
 for(const name of OUTER_FILES)assert(files[name].equals(outer[name]),'overlay_binding_mismatch','Rendered outer input copy changed.',422);
 for(const [copy,source] of [['script.json','scene-script.json'],['scene-policy.json','scene-policy.json'],['preview-provenance.json','preview-provenance.json'],['bundle-manifest.json','manifest.json']] as const)assert(files[copy].equals(scene[source]),'overlay_binding_mismatch','Rendered scene input copy changed.',422);
 const a=fields(integerJson(files['artifacts.json']),['schema','result','files','listed_bytes','output_budget_bytes','self_hash_excluded']);
 assert(a.schema==='bugu.sme.scene-constant-tempo-stinger-artifacts/v1'&&a.result==='passed'&&a.output_budget_bytes===8*1024*1024&&a.self_hash_excluded===true&&Array.isArray(a.files)&&a.files.length===10,'invalid_overlay_artifacts','Invalid mixed artifact inventory.',422);
 const seen=new Set<string>();let total=0;for(const item of a.files){const p=fields(item,['name','bytes','sha256']);assert(typeof p.name==='string'&&p.name!=='artifacts.json'&&Object.hasOwn(files,p.name)&&!seen.has(p.name),'invalid_overlay_artifacts','Duplicate or unknown artifact.',422);const bytes=files[p.name];assert(p.bytes===bytes.length&&receiptHash(p.sha256)===sha256(bytes),'invalid_overlay_artifacts','Artifact hash or size mismatch.',422);total+=bytes.length;seen.add(p.name);}
 assert(a.listed_bytes===total&&total+files['artifacts.json'].length<=8*1024*1024,'invalid_overlay_artifacts','Mixed output budget exceeded.',422);
}
