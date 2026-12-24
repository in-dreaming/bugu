import type {AuthoredTimingInput,AuthoredTimingDraft} from './authored_timing.ts';
import type {FixedMeter} from './fixed_meter.ts';
import type {ConstantTempo} from './constant_tempo.ts';
import type {RuntimeTimelineReview} from './runtime_timeline_contract.ts';
export type {RuntimeTimelineReview} from './runtime_timeline_contract.ts';
import type {BuildQualityReview} from './quality_contract.ts';
export type {BuildQualityReview} from './quality_contract.ts';
/** Browser protocol. Paths and executable arguments never cross this boundary. */
export const API_SCHEMA = 'bugu.sme.web-editor/v1';
export const LIMITS = Object.freeze({ exportBytes: 32 * 1024 * 1024, sessions: 8, operations: 128, bodyBytes: 64 * 1024, planActions: 16, generations: 8, logBytes: 8 * 1024 * 1024, wavBytes: 8 * 1024 * 1024, workBytes: 256 * 1024 * 1024, cliTimeoutMs: 300_000, runtimeTimeoutMs: 180_000, killGraceMs: 1_000 });
export interface ProjectChoice { id: string; name: string; derived: boolean; location?: string }
export interface RecipeChoice { id: string; name: string }
export type CreateProfile = 'recipe' | 'graph-v3' | 'graph-cue-v3' | 'graph-constant-tempo-v3' | 'graph-fixed-meter-v3';
export interface Layer { id: string; name: string; sound_id: string; sound_name: string; path: string; gain_db: number }
export interface Scene { id: string; name: string; layers: Layer[] }
/** Unmodified facts from the genuine Workspace/Document preview executable. */
export interface AvailableSound { id: string; name: string; path: string }
interface DraftFacts {
  base_project_sha256: string; draft_sha256: string; plan_sha256: string;
  document_revision: number; dirty: boolean; can_undo: boolean; can_redo: boolean;
  published: false; validation_status: 'not_run'; generation: number;
}
export type LegacyDraft = DraftFacts & { scenes: Scene[] } & ({ schema: 'bugu.sme.web-draft/v1'; available_sounds?: never } | { schema: 'bugu.sme.web-draft/v2'; available_sounds: AvailableSound[] });
export interface GraphState { id: string; name: string; segment_id: string; layers: Layer[] }
export interface GraphEdge { id: string; from: string; to: string }
export interface GraphRoute { state_ids: string[]; edge_ids: string[] }
export interface CanvasLayout { schema: 'bugu.sme.canvas-layout/v1'; positions: { state: string; x: number; y: number }[] }
export interface CueTiming { schema: 'bugu.sme.exit-cue-timing/v1'; sample_rate: 48000; ppq: 960; bpm: 120; frames_per_tick: 25; min_tick: 2880; max_tick: 4608; states: {state:string;segment:string;cue:string;tick:number;frame:number}[] }
export interface DraftV3 extends DraftFacts {
  authored_timing_edit?: {schema:'bugu.sme.authored-timing-edit/v1'};
  authored_timing?: AuthoredTimingDraft;
  fixed_meter?: FixedMeter;
  fixed_meter_edit?: {schema:'bugu.sme.fixed-meter-edit/v1'};
  constant_tempo?: ConstantTempo;
  constant_tempo_checkpoint?: {schema:'bugu.sme.constant-tempo-checkpoint/v1'};
  constant_tempo_media_update?: {schema:'bugu.sme.constant-tempo-media-update/v1'};
  constant_tempo_edit?: {schema:'bugu.sme.constant-tempo-edit/v1'};
  constant_tempo_stinger_arrangement?: {schema:'bugu.sme.constant-tempo-stinger-arrangement/v1'};
  constant_tempo_stinger_sidechain_edit?: {schema:'bugu.sme.constant-tempo-stinger-sidechain-edit/v1'};
  constant_tempo_stinger_edit?: {schema:'bugu.sme.constant-tempo-stinger-edit/v1'};
  layer_membership_edit?: {schema:'bugu.sme.layer-membership-edit/v1';min_tracks:1;max_tracks:4;max_total_tracks:16;available_sound_ids:string[]};
  layer_sound_swap?: {schema:'bugu.sme.layer-sound-swap/v1';different_states:true};
  initial_state_edit?: {schema:'bugu.sme.initial-state-edit/v1'};
  layer_gain_edit?: {schema:'bugu.sme.layer-gain-edit/v1';min_db:-60;max_db:0;step_db:1};
  fixed_sidechain?: {definition:string; source_only:true; runtime_qualified:false; requires_explicit_sidechain_bundle:true};
  stinger_overlay?: { definition: string; runtime_qualified: false; requires_explicit_overlay_bundle: true };
  cue_timing?: CueTiming;
  author_layout?: CanvasLayout;
  schema: 'bugu.sme.web-draft/v3'; saved_revision: number; source_dirty: boolean; history_dirty: boolean;
  policy_sha256: string; authority_sha256: string; script_sha256: string; provenance_sha256: string; route_binding_sha256: string;
  states: GraphState[]; edges: GraphEdge[]; initial_state: string; route: GraphRoute;
}
export type Draft = LegacyDraft | DraftV3;
export interface V3CommandBinding { expectedSourceSha256: string; expectedPolicySha256: string }
export type RetargetCommand = V3CommandBinding & { type: 'retarget'; edgeId: string; expectedFrom: string; expectedTo: string; newFrom: string; newTo: string };
export type SplitStateCommand = V3CommandBinding & { type: 'split-state'; stateId: string; layerId: string; newStateId: string; newEdgeId: string };
export type MergeStateCommand = V3CommandBinding & { type: 'merge-state'; stateId: string; expectedPredecessorId: string; expectedEdgeId: string };
export type AddEdgeCommand = V3CommandBinding & { type: 'add-edge'; edgeId: string; fromId: string; toId: string };
export type RemoveEdgeCommand = V3CommandBinding & { type: 'remove-edge'; edgeId: string; expectedFrom: string; expectedTo: string };
export type SetNodePositionCommand = V3CommandBinding & { type: 'set-node-position'; stateId: string; x: number; y: number };
export type SetExitCueCommand = V3CommandBinding & {type: 'set-exit-cue'; stateId:string; segmentId:string; cueId:string; expectedTick:number; tick:number};
export type SetStingerOverlayCommand = V3CommandBinding & {type:'set-stinger-overlay'; expectedDefinition:string; stingerId:string; sync:'immediate'|'next_beat'|'next_bar'};
export type SetFixedSidechainCommand = V3CommandBinding & {type:'set-fixed-sidechain'; expectedDefinition:string; musicGainDb:number; sidechainEnabled:boolean};
export type SetInitialStateCommand = V3CommandBinding & {type:'set-initial-state';expectedInitialStateId:string;initialStateId:string};
export type SetLayerGainCommand = V3CommandBinding & {type:'set-layer-gain';stateId:string;segmentId:string;layerId:string;expectedGainDb:number;gainDb:number};
export type SwapLayerSoundsCommand = V3CommandBinding & {type:'swap-layer-sounds';stateAId:string;segmentAId:string;layerAId:string;expectedSoundAId:string;stateBId:string;segmentBId:string;layerBId:string;expectedSoundBId:string};
export type AddLayerCommand = V3CommandBinding & {type:'add-layer';stateId:string;segmentId:string;layerId:string;soundId:string;expectedLayerCount:number};
export type RemoveLayerCommand = V3CommandBinding & {type:'remove-layer';stateId:string;segmentId:string;layerId:string;expectedSoundId:string;expectedGainDb:number;expectedLayerCount:number};
export type SetAuthoredTimingCommand = V3CommandBinding & {type:'set-authored-timing';timing:AuthoredTimingInput};
export type V3EditCommand = SetAuthoredTimingCommand | SetInitialStateCommand | AddLayerCommand | RemoveLayerCommand | SwapLayerSoundsCommand | SetLayerGainCommand | SetFixedSidechainCommand | SetStingerOverlayCommand | SetExitCueCommand | SetNodePositionCommand | RetargetCommand | SplitStateCommand | MergeStateCommand | AddEdgeCommand | RemoveEdgeCommand;
export type Command = V3EditCommand | { type: 'remove-track'; layerId: string; expectedSegmentId: string; expectedSoundId: string } | { type: 'add-track'; segmentId: string; layerId: string; soundId: string; expectedLayerCount: number } | { type: 'exchange'; layerAId: string; layerBId: string; expectedSegmentAId: string; expectedSegmentBId: string } | { type: 'swap'; layerAId: string; layerBId: string; expectedSoundAId: string; expectedSoundBId: string } | { type: 'gain'; layerId: string; expectedGainDb: number; gainDb: number } | { type: 'undo' | 'redo' };
export interface MutationRequest { requestId: string; expectedRevision: number }
/** Admission is recoverable; stream consumption is deliberately never replayable. */
export interface LiveAdmissionRequest extends MutationRequest { instanceId:string }
export interface LiveAdmissionResponse { operationId:string; instanceId:string }
export type LiveNativeError = 'PipeConfiguration'|'PcmTapIncomplete'|'OutputBackpressure'|'CloseTimeout'|'CleanupIncomplete'|'PrepareTimeout'|'LoadFailed'|'StopTimeout'|'LiveRuntimeFailure'|'CleanupUncertain'|'UnknownNativeError';
export type LiveNativeReason = 'stream_complete'|'cancelled_before_spawn'|'cancelled'|'browser_disconnected'|'server_shutdown'|'duration_limit'|'incomplete_receipt'|'native_failed'|'receipt_write_failed'|'stdin_failed'|'spawn_failed'|'browser_backpressure'|'pcm_rate_limit'|'pcm_limit'|'receipt_limit'|'invalid_receipt'|'event_limit'|'invalid_event_order'|'process_group_retained';
/** Native process ownership is not the executed Start event or audible playback. */
export interface LiveNativeResult {
  nativeStarted:boolean; nativeClosed:boolean; cleanupComplete:boolean; processReaped:boolean; receiptValid:boolean;
  playbackSucceeded:boolean; reason:LiveNativeReason; exitCode:number|null; exitSignal:string|null;
  bytes:number; nativeErrors:LiveNativeError[];
}
export interface LiveOperation {
  schema:'bugu.sme.initial-live-operation/v1'; requestId:string; instanceId:string; revision:number; artifactId:string;
  buildOperationId:string; bundleSha256:string;
  admittedAt:string; expiresAt:string; consumedAt:string|null; native:LiveNativeResult|null;
}
export interface GraphEdgeLiveCommand {requestId:string;sequence:1;status:'intent'|'sent'|'terminal'|'settled'|'cancelled-before-send'|'not-submitted'|'unknown';terminal?:string;frame?:number|null;settledFrame?:number}
export interface GraphEdgeLiveOperation extends Omit<LiveOperation,'schema'> {schema:'bugu.sme.graph-edge-live-operation/v1';edgeId:string;sourceStateId:string;targetStateId:string;edgeNativeId:string;sourceNativeId:string;targetNativeId:string;started:boolean;command:GraphEdgeLiveCommand|null}
/** Temporary offline route selection, never an authoring action or durable plan. */
export interface RouteAuditionRequest extends V3CommandBinding { stateIds: string[] }
/** Server-generated cumulative draft only. No source or author-authored plan input. */
export interface DraftAuditionRequest extends MutationRequest { expectedDraftSha256:string; expectedPlanSha256:string; route?:RouteAuditionRequest }
export interface DraftAuditionArtifact {
  schema:'bugu.sme.draft-audition/v1'; baseProjectSha256:string; authoritySha256:string;
  savedRevision:number; documentRevision:number; generation:number; draftPlanSha256:string;
  actionCount:number; dirty:boolean; sourceDirty:boolean; historyDirty:boolean;
}
export interface RouteAuditionArtifact {
  schema: 'bugu.sme.route-audition/v1'; mode: 'default' | 'custom'; stateIds: string[]; edgeIds: string[];
  sourceSha256: string; policySha256: string; scriptSha256: string; provenanceSha256: string;
  routeBindingSha256: string; planSha256: string; stopAtFrame: number;
}
export interface Diagnostic { code: string; message: string; details?: unknown }
export interface ConstantTempoStingerDraftArtifact {schema:'bugu.sme.constant-tempo-stinger-draft-audition/v1';baseProjectSha256:string;authoritySha256:string;savedRevision:number;documentRevision:number;generation:number;draftPlanSha256:string;actionCount:number;dirty:boolean;sourceDirty:boolean;historyDirty:boolean;renderedGeneration:number}
export interface Artifact { authoredTiming?:{schema:'bugu.sme.authored-scene-artifact/v1';projectSha256:string;policySha256:string;bankSha256:string;timingSha256:string;sourceProvenanceSha256:string;loopFrames:number;regionCount:number;overlaySha256:string|null;audioSha256:string|null;sidechainSha256:string|null}; constantTempoStingerSidechain?:{schema:'bugu.sme.constant-tempo-stinger-sidechain-artifact/v1';bpm:number;overlaySha256:string;audioSha256:string;sidechainDefinitionSha256:string}; constantTempoStinger?:{schema:'bugu.sme.constant-tempo-stinger-artifact/v1';bpm:number}; constantTempoStingerDraft?:ConstantTempoStingerDraftArtifact; draftAudition?: DraftAuditionArtifact; routeAudition?: RouteAuditionArtifact; sidechain?: {musicGainDb:number;sidechainEnabled:boolean;dspContractSha256:string;installedFrame:number;retiredFrame:number;retirementKind:'scheduled'|'render_shutdown';resourcesReleased:true}; overlay?: {eventId:string;sync:string;requestedFrame:number;effectiveFrame:number;boundaryFrame:number;drainedFrame:number;acknowledged:true}; id: string; url: string; sha256: string; bytes: number; revision: number; mediaType: 'audio/wav' }
export interface Validation { status: 'not_run' | 'passed' | 'failed' | 'cancelled'; revision: number; draftSha256: string; operationId?: string }
export interface SessionSnapshot {
  id: string; projectId: string; projectName: string; projectLocation: string | null; revision: number; draft: Draft;
  actionCount: number; maxActions: number; generation: number; locked: boolean; operationId: string | null;
  validation: Validation; artifact: Artifact | null; saved: boolean;
}
export type OperationKind = 'authored-init' | 'stinger-sidechain-attach' | 'stinger-checkpoint' | 'stinger-media-replace' | 'stinger-attach' | 'inspect-runtime' | 'inspect-build' | 'runtime-export' | 'media-update' | 'prepare-wav' | 'restore-preparation' | 'check-stems' | 'import' | 'export' | 'initial-live' | 'graph-edge-live' | 'open' | 'command' | 'validate' | 'save-as' | 'checkpoint' | 'build' | 'draft-audition' | 'create';
export interface Publication {
  status: 'unknown' | 'observed'; purpose: 'authored-init' | 'stinger-sidechain-attach' | 'stinger-checkpoint' | 'stinger-media-replace' | 'stinger-attach' | 'media-update' | 'save-as' | 'checkpoint' | 'private-validation' | 'create' | 'import';
  outputId: string; receiptId: string; outputRelativePath: string; receiptRelativePath: string; registered: boolean;
  beforeSha256?: string; afterSha256?: string; planSha256?: string;
  staging?: CreateStagePublication;
}
/** Independently identified private recipe publication, never registered. */
export interface CreateStagePublication {
  status: 'unknown' | 'observed'; outputId: string; outputRelativePath: string;
  intentRelativePath: string; receiptRelativePath: string;
}
export interface PortableExport {id:string;url:string;sha256:string;bytes:number;mediaType:'application/zip';filename:string;revision:number;sourceSha256:string;artifactId:string}
export interface RuntimeExport extends PortableExport {schema:'bugu.sme.runtime-export/v1'|'bugu.sme.constant-tempo-stinger-runtime-export/v1'|'bugu.sme.authored-runtime-export/v1';bundleSha256:string;routeBindingSha256:string}
export interface StemCheckResult {schema:'bugu.sme.web-stem-check/v1';status:'passed'|'failed';archiveSha256:string;recipeSha256:string;sourceCount:16;sourceBytes:number;issue?:{code:string;field?:string;sceneIndex?:number;stemIndex?:number;message:string}}
export interface OperationSnapshot {
  id: string; kind: OperationKind; status: 'running' | 'succeeded' | 'failed' | 'cancelled';
  phase: string; receiptStatus: 'pending' | 'persisted' | 'failed'; cancellable: boolean; cancelRequested: boolean; sessionId: string | null;
  startedAt: string; finishedAt: string | null; diagnostics: Diagnostic[];
  live?:LiveOperation;
  graphLive?:GraphEdgeLiveOperation;
  /** Current-server projection, never persisted as proof before release. */
  admission?:{activeOperationId:string|null;poisoned:boolean};
  wavPreparation?: WavPreparationResult;
  stemCheck?: StemCheckResult;
  stemUpload?: {schema:'bugu.sme.stem-upload-intent/v1'|'bugu.sme.stem-upload-intent/v2'; operationId:string; requestId:string; name:string; instanceId:string; archiveSha256:string; archiveBytes:number; manifestSha256:string; recipeSha256:string; inputTreeSha256:string};
  runtimeTimeline?: RuntimeTimelineReview; buildQuality?: BuildQualityReview; runtimeExport?: RuntimeExport; portableExport?: PortableExport; session?: SessionSnapshot; artifact?: Artifact; project?: ProjectChoice; publication?: Publication;
}
export interface Bootstrap {
  schema: typeof API_SCHEMA; projects: ProjectChoice[]; recipes: RecipeChoice[];
  capabilities: { authoredTimingInitV1?:boolean; authoredTimingEditV1?:boolean; authoredTimingBuildV1?:boolean; authoredTimingRuntimeExportV1?:boolean; graphEdgeLiveV1?:boolean; fixedMeterCreateV1?:boolean; fixedMeterPreflightV1?:boolean; fixedMeterEditV1?:boolean; fixedMeterBuildV1?:boolean; constantTempoStingerMediaCatalogV1?:boolean; constantTempoStingerSourceAuditionV1?:boolean; constantTempoStingerSidechainAttachV1?:boolean; constantTempoStingerSidechainEditV1?:boolean; constantTempoStingerSidechainBuildV1?:boolean; constantTempoStingerCheckpointV1?:boolean; constantTempoStingerMediaReplaceV1?:boolean; constantTempoStingerAttachV1?:boolean; constantTempoStingerEditV1?:boolean; constantTempoStingerBuildV1?:boolean; constantTempoStingerDraftAuditionV1?:boolean; constantTempoStingerRuntimeExportV1?:boolean; constantTempoStingerPortableV1?:boolean; runtimeTimelineV1?: boolean; buildQualityV1?: boolean; runtimeBundleExportV3?: boolean; sourceAuditionV1?: boolean; mediaCatalogV3?: boolean; mediaUpdateV3?: boolean; graphCheckpointV3?: boolean; draftAuditionV3?: boolean; wavPreparationV1?: boolean; stemProjectPreflightV1?: boolean; stemProjectCreateV3?: boolean; portableProjectImportV3?: boolean; portableProjectExportV3?: boolean; graphRouteBuildV3?: boolean; graphCreateV3?: boolean; fixedSidechainBuildV1?: boolean; stingerOverlayEditV1?: boolean; stingerOverlayBuildV1?: boolean; exitCueTimingV3?: boolean; sourceWaveform?: boolean; initialLive?: boolean; explicitGraphV3: boolean; graphBuildV3: boolean; fixedProfile: true; variableTracksV2: true; swapAcrossScenes: true; undoRedo: true; saveAs: true; buildSavedOnly: true; maxActions: number; maxGenerations: number; cancelValidateBuild: true; readonlyOriginals: true; trustedCooperatingWriters: true };
  limits: typeof LIMITS;
}
export interface ExecutablePin { path: string; sha256: string }
/** Trusted local launch configuration only. The HTTP API cannot modify this. */
export interface ServerConfig {
  port?: number; workRoot: string; recoverFrom?: string;
  executables: { authoredSceneProjectV1?:ExecutablePin; authoredScenePublisherV1?:ExecutablePin; authoredSceneRuntimeV1?:ExecutablePin; graphEdgeLiveV1?:ExecutablePin; constantTempoStingerSidechainProjectV1?:ExecutablePin; constantTempoStingerSidechainAttachV1?:ExecutablePin; constantTempoStingerSidechainPublisherV1?:ExecutablePin; constantTempoStingerSidechainRuntimeV1?:ExecutablePin; constantTempoStingerCheckpointV1?:ExecutablePin; constantTempoStingerMediaReplaceV1?:ExecutablePin; constantTempoStingerAttachV1?:ExecutablePin; constantTempoStingerProjectV1?:ExecutablePin; constantTempoStingerPublisherV1?:ExecutablePin; constantTempoStingerRuntimeV1?:ExecutablePin; mediaUpdateV3?: ExecutablePin; checkpointV3?: ExecutablePin; prepareWavV1?: ExecutablePin; stemCheckV1?: ExecutablePin; author: ExecutablePin; preview: ExecutablePin; runtime: ExecutablePin; projectV3?: ExecutablePin; runtimeV3?: ExecutablePin; stingerPublisherV1?: ExecutablePin; stingerRuntimeV1?: ExecutablePin; sidechainPublisherV1?: ExecutablePin; sidechainRuntimeV1?: ExecutablePin; initialLive?: ExecutablePin };
  projects: { id: string; name: string; path: string }[];
  recipes?: { id: string; name: string; path: string }[];
}
export interface LegacyPlanAction { operation: 'remove_track' | 'add_track' | 'exchange' | 'gain' | 'swap' | 'undo' | 'redo' | 'save'; document_id: 1; expected_revision: number; swap: { layer_a: string; layer_b: string; expected_sound_a: string; expected_sound_b: string } | null; exchange?: { layer_a: string; layer_b: string; expected_segment_a: string; expected_segment_b: string }; gain?: { layer: string; expected_gain_db: number; gain_db: number }; remove_track?: { layer: string; expected_segment: string; expected_sound: string }; add_track?: { segment: string; layer: string; sound: string; expected_layer_count: number } }
export interface LegacyPlan { schema: 'bugu.sme.scene-edit/v1' | 'bugu.sme.scene-edit/v2'; expected_project_sha256: string; actions: LegacyPlanAction[] }
export interface V3ActionBinding { expected_revision: number; expected_source_sha256: string }
export type V3PlanAction = V3ActionBinding & (
  {operation:'set_authored_timing';set_authored_timing:AuthoredTimingInput} |
  {operation:'add_layer';add_layer:{state:string;segment:string;layer:string;sound:string;expected_layer_count:number}} |
  {operation:'remove_layer';remove_layer:{state:string;segment:string;layer:string;expected_sound:string;expected_gain_db:number;expected_layer_count:number}} |
  { operation:'swap_layer_sounds'; swap_layer_sounds:{state_a:string;segment_a:string;layer_a:string;expected_sound_a:string;state_b:string;segment_b:string;layer_b:string;expected_sound_b:string} } |
  { operation:'set_initial_state'; set_initial_state:{expected_initial_state:string;initial_state:string} } |
  { operation:'set_layer_gain'; set_layer_gain:{state:string;segment:string;layer:string;expected_gain_db:number;gain_db:number} } |
  { operation: 'set_fixed_sidechain'; set_fixed_sidechain: {definition:string} } |
  { operation: 'set_stinger_overlay'; set_stinger_overlay: {definition:string} } |
  { operation: 'set_exit_cue'; set_exit_cue: {state:string;segment:string;cue:string;expected_tick:number;tick:number} } |
  { operation: 'set_node_position'; set_node_position: { state: string; x: number; y: number } } |
  { operation: 'retarget'; retarget: { edge: string; expected_from: string; expected_to: string; new_from: string; new_to: string } } |
  { operation: 'split_state'; split_state: { state: string; layer: string; new_state: string; new_edge: string } } |
  { operation: 'merge_state'; merge_state: { state: string; expected_predecessor: string; expected_edge: string } } |
  { operation: 'add_edge'; add_edge: { edge: string; from: string; to: string } } |
  { operation: 'remove_edge'; remove_edge: { edge: string; expected_from: string; expected_to: string } } |
  { operation: 'undo' | 'redo' }
);
export interface PlanV3 { schema: 'bugu.sme.scene-edit/v3'; expected_project_sha256: string; expected_policy_sha256: string; expected_provenance_sha256: string; expected_revision: number; actions: V3PlanAction[] }
export type PlanAction = LegacyPlanAction | V3PlanAction;
export type Plan = LegacyPlan | PlanV3;

/** Live state plus optional explicitly imported disk candidates. No credentials, source bytes or absolute paths. */
export interface RecoverySnapshot {
  scope: 'current-server';
  instanceId: string;
  diskRecovery?: DiskRecovery;
  sessions: { id: string; projectName: string; revision: number; dirty: boolean; locked: boolean }[];
  warnings: { operationId: string; kind: OperationKind; reasons: ('custody_unknown' | 'receipt_unconfirmed' | 'publication_unknown' | 'publication_retained')[]; outputRelativePath?: string; receiptRelativePath?: string }[];
  active: { id: string; kind: OperationKind; phase: string } | null;
}

export interface DiskRecovery {
  fingerprint?: string;
  preparations?: { id:string; filename:string; blocked:boolean; originalSha256:string; preparedSha256:string }[];
  status: 'available' | 'blocked';
  candidates: { id: string; name: string; revision: number; dirty: boolean; blocked: boolean }[];
  issues: { code: string; operationId?: string }[];
}

/** Separate single-original conversion provenance, never project authority. */
export type WavPreparationBpm=120|125|128|144|150;
interface WavPreparationRequestFields {
 filename:string; license:string; original_bytes:number; original_sha256:string; start_frame_48k:number;
 channel_policy:'mono_or_stereo_mean/v1'; quantization:'pcm16_symmetric32767_rne/v1'; acknowledged:true;
}
export type WavPreparationRequest=WavPreparationRequestFields & (
 {schema:'bugu.sme.wav-preparation-request/v1';profile:'mono48k-eight-second/v1'} |
 {schema:'bugu.sme.wav-preparation-request/constant-tempo-v1';profile:'mono48k-four-bar-constant-tempo/v1';bpm:WavPreparationBpm}
);
export interface WavPreparationDownload {url:string;sha256:string;bytes:number;mediaType:'audio/wav'|'application/json'|'application/zip';filename:string}
export interface WavPreparationResult {
 schema:'bugu.sme.web-wav-preparation/v1'; id:string; request:WavPreparationRequest;
 nativeManifest:Record<string,unknown>; restored:boolean; recoveryScope:'original-owner-only'; restoreHandles:'current-server-only';
 downloads:Record<'original'|'derived'|'manifest'|'package',WavPreparationDownload>;
}

/** Current-byte inventory, not a license grant or a preparation ancestry claim. */
export interface MediaCatalogSource {
  soundId:string; relativePath:string; fileBytes:number; fileSha256:string;
  assignments:{stateId:string;stateName:string;segmentId:string;layerId:string;layerName:string;gainDb:number}[];
  declaration:'not_recorded'|'existing_baseline'|'user_declared'; originalFilename?:string; license?:string;
}
export interface MediaCatalog {
  schema:'bugu.sme.media-catalog/v1'; projectId:string; sessionId:string; revision:number;
  draftSha256:string; planSha256:string; baseProjectSha256:string; authoritySha256:string;
  ledgerSha256:string|null; licenseScope:'user_declarations_not_independently_verified'; sources:MediaCatalogSource[];
}
