#!/usr/bin/env node
import {AuthoredTimingError} from './authored_timing.ts';
import {WEB_ASSETS} from './web_assets.mjs';
import {authoredBundleFiles,authoredRenderFiles,validateAuthoredBundle,validateAuthoredRender} from './authored_scene_bundle.ts';
import {parseAuthoredScenePolicy,authoredPolicyPath} from './authored_scene_http.ts';
import {STINGER_SIDECHAIN_ATTACH_SCHEMA,parseStingerSidechainAttachRequest,assertStingerSidechainAttachSource,nativeStingerSidechainAttachRequest,validateStingerSidechainAttachReceipt,validateStingerSidechainAttachCheckPublication,validateStingerSidechainAttachReopened,validateStingerSidechainAttachMedia,validateSidechainAttachedSource} from './stinger_sidechain_attach.ts';
import {supportsAuthoredTimingEdit,supportsConstantTempoStingerSidechainEdit} from './graph_v3.ts';
import {validateConstantTempoSidechainBundle,validateConstantTempoSidechainRuntime,validateConstantTempoSidechainArtifacts} from './constant_tempo_sidechain_bundle.ts';
import {STINGER_CHECKPOINT_SCHEMA,parseStingerCheckpointRequest,assertStingerCheckpointSource,nativeStingerCheckpointRequest,validateStingerCheckpointReceipt,validateStingerCheckpointCheckPublication,validateStingerCheckpointReopened,validateStingerCheckpointMedia} from './stinger_checkpoint.ts';
import {validateReplacementSourceTree,validateReplacedSource,REPLACE_SCHEMA,stingerMediaReplaceHead,readStingerMediaReplaceBody,assertReplaceSource,nativeReplaceRequest,validateStingerMediaReplaceReceipt,validateStingerMediaReplaceReopened,validateReplaceCheckPublication} from './stinger_media_replace.ts';
import {GraphEdgeControl,streamGraphEdgeLive,graphMusicId,graphLiveLabel,graphLiveBuildSeal} from './graph_edge_live.ts';
import {ATTACH_PATH,ATTACH_SCHEMA,validateAttachedSource,stingerAttachHead,readStingerAttachBody,assertAttachSource,nativeAttachRequest,validateStingerAttachReceipt,validateStingerAttachReopened,validateAttachCheckPublication} from './stinger_attach.ts';
import {packageConstantTempoStingerProject,assertConstantTempoStingerExportBinding,assertCurrentConstantTempoStingerExport,CONSTANT_TEMPO_STINGER_PORTABLE_SCHEMA} from './constant_tempo_stinger_portable_export.ts';
import {inspectPortableProjectSchema,parseConstantTempoStingerProject,extractConstantTempoStingerProject,validateConstantTempoStingerImportedDraft} from './constant_tempo_stinger_portable_import.ts';
import {readVerifiedConstantTempoStingerRuntimeBundle,packageConstantTempoStingerRuntimeBundle,assertConstantTempoStingerRuntimeExportBinding,assertCurrentConstantTempoStingerRuntimeExport} from './constant_tempo_stinger_runtime_handoff.ts';
import {supportsConstantTempoStingerEdit,parseV3PolicyFacts} from './graph_v3.ts';
import {validateConstantTempoStingerBundle,validateConstantTempoStingerRuntime,validateConstantTempoStingerArtifacts} from './constant_tempo_stinger_bundle.ts';
import {constantTempoStingerDraftProof,parseConstantTempoStingerDraftRequest,assertCurrentConstantTempoStingerDraft} from './constant_tempo_stinger_draft.ts';
import type {ConstantTempoStingerRuntimeEvidence} from './constant_tempo_stinger_runtime_handoff.ts';
import {assertConstantTempoCommand} from './graph_v3.ts';
import type {ConstantTempoBpm} from './constant_tempo.ts';
import {readRuntimeTimeline} from './runtime_timeline.ts';
import {RUNTIME_TIMELINE_LIMITS} from './runtime_timeline_contract.ts';
import {projectBuildQuality} from './build_quality.ts';
import {readMediaCatalog,supportsMediaCatalog} from './media_catalog.ts';
import {readSourceAudition} from './source_audition.ts';
import {AUTHORED_RUNTIME_SCHEMA,assertAuthoredRuntimeExportBinding,assertCurrentAuthoredRuntimeExport,readVerifiedAuthoredRuntimeBundle,packageAuthoredRuntimeBundle,type AuthoredRuntimeEvidence} from './authored_runtime_export.ts';
import {RUNTIME_EXPORT_LIMITS,assertRuntimeExportBinding,assertCurrentRuntimeExport,readVerifiedRuntimeBundle,packageRuntimeBundle} from './runtime_export.ts';
import type {RuntimeBundleEvidence} from './runtime_export.ts';
import type {RuntimeExport} from './contracts.ts';
import {validateCurrentMediaLedger} from './media_source_ledger.ts';
import {supportsMediaUpdate,MEDIA_UPDATE_SCHEMA,MEDIA_UPDATE_LIMITS,mediaUpdateHead,readMediaUpdate,nativeMediaRequest,validateMediaReceipt,validateMediaReopened,validateMediaLedgerTransfer,validateMediaCheckReceipt,validateMediaCheckPublication,MEDIA_CHECK_RECORD_SCHEMA,type MediaCheckRecord} from './media_update.ts';
import {CHECKPOINT_SCHEMA,checkpointHistoryActions,validateCheckpointReceipt,validateCheckpointReopened} from './project_checkpoint.ts';
import {parseFixedSidechainDefinition,rejectFixedSidechainBuild} from './fixed_sidechain_source.ts';
import {readAuthorMetadata,validateSidechainBaseline,SIDECHAIN_METADATA} from './author_metadata_source.ts';
import {parseOverlayDefinition,triggerFrame,validateOverlayAudio} from './stinger_source.ts';
import {SCENE_FILES,OUTER_FILES,RENDER_FILES,exactInventory,validateStingerBundle,validateStingerRuntime,validateStingerArtifacts} from './stinger_bundle.ts';
import type {SceneFiles,OuterFiles} from './stinger_bundle.ts';
import {SIDECHAIN_OUTER_FILES,SIDECHAIN_RENDER_FILES,validateSidechainBundle,validateSidechainRuntime,validateSidechainArtifacts} from './sidechain_bundle.ts';
import type {SidechainOuterFiles} from './sidechain_bundle.ts';
/** Loopback-only, dependency-free adapter over real Bugu Workspace and CLI owners.
 * Registered roots are read-only by contract with cooperating local writers.
 * Hash rechecks and no-symlink traversal are integrity guards, not filesystem CAS
 * or a sandbox against a hostile process running as the same OS user.
 */
import http from 'node:http';
import {isDeepStrictEqual} from 'node:util';
import {parsePortableProject,extractPortableProject} from './portable_import.ts';
import {WAV_PREPARATION_LIMITS,preparationNativeFailure,parseWavPreparationUpload,captureWavPreparation,readPreparationFiles,validatePreparationNativeResult,preparationPackageReceipt,preparationPackage,verifyPreparationEvidence,preparationView,type PreparationIntent,type PreparationReceipt,type PreparationEvidence} from './wav_preparation.ts';
import {wavPreparationUpload,readWavPreparationBody} from './wav_preparation_transport.ts';
import {importRequest,readImportBody} from './import_transport.ts';
import {parseStemUpload,captureStemUpload} from './stem_upload.ts';
import type {ParsedStemUpload} from './stem_upload.ts';
import {validateStemPreflightReceipt,passedStemCheck,rejectedStemCheck,STEM_CHECK_RECEIPT} from './stem_preflight.ts';
import {stemUploadRequest,readStemUploadBody} from './stem_upload_transport.ts';
import {packagePortableProject,assertExportBinding,assertCurrentExport,EXPORT_LIMITS} from './portable_export.ts';
import type {PlanV3,PortableExport} from './contracts.ts';
import { streamLive,unresolvedLiveCustody,requireLiveOutcome } from './live.ts';
import {LiveAdmission} from './live_admission.ts';
import {readSourceEnvelope,WAVEFORM_LIMITS} from './waveform.ts';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { randomBytes, randomUUID } from 'node:crypto';
import { API_SCHEMA, LIMITS } from './contracts.ts';
import type { Artifact, Bootstrap, Command, Draft, DraftV3, OperationKind, OperationSnapshot, Plan, PlanAction, LegacyPlanAction, ProjectChoice, ServerConfig, SessionSnapshot, Validation } from './contracts.ts';
import { ApiError, absolute, assert, captureTree, displayName, fields, hashString, identity, positive, readBounded, record, safeExisting, scanTree, sha256, within, writeFresh, writeReceipt } from './safety.ts';
import {OperationReceipt,requestOperationCancellation,requireOperationNotCancelled} from './operation_receipt.ts';
import { AdmissionGate, assertCurrentArtifact, isCancellableOperationKind } from './operation_guard.ts';
import { recoverySnapshot } from './recovery.ts';
import {parseRouteAuditionRequest, auditionPlan, validateAuditionDraft, routeAuditionArtifact} from './route_audition.ts';
import {parseDraftAuditionRequest,draftAuditionPlan,validateDraftAuditionPreview,draftAuditionArtifact,assertCurrentDraftArtifact} from './draft_audition.ts';
import { RESTART_SCHEMA, loadCatalog, verifyCatalog } from './restart.ts';
import type { Catalog, DurableSession } from './restart.ts';
import type { DiskRecovery } from './contracts.ts';
import { parseStartupConfig } from './config.ts';
import { validateRequest, readRequestBody } from './http_guard.ts';
import { runChild, verifyExecutable } from './runner.ts';
import { V3_PLAN, V3_DRAFT, initialV3Plan, assertV3PolicyTiming, parseSupportedV3Policy, parseV3Command, parseV3Plan, v3CommandToAction, validateV3Draft, v3RecoveryBinding, validateV3Bundle, validateV3Runtime, isV3PublishedReceipt, validateV3SaveReceipt, validateV3Reopened } from './graph_v3.ts';
import type { RunControl } from './runner.ts';
import { parseCreateRequest, graphCreatePolicy, nativeInitPlanHash, validateRecipeStageReceipt, validateGraphInitReceipt, validateFreshGraphDraft, createStagePublication, createStageRecord, CREATE_STAGE_INTENT, CREATE_STAGE_RECEIPT, GRAPH_CREATE_POLICY, GRAPH_CREATE_RESERVATION } from './graph_creation.ts';

type Project = ProjectChoice & { path: string; seal: string; baseHash: string; planSchema: Plan['schema']; policyHash?: string; authorityHash?: string; savedRevision?: number };
type Recipe = { id: string; name: string; path: string; root: string; seal: string };
type Session = { id: string; project: Project; revision: number; actions: PlanAction[]; draft: Draft; validation: Validation; artifact: Artifact|null; operationId: string|null };
type Operation = { heldSnapshot?:SessionSnapshot; checkTimelineRead?:()=>Promise<void>; checkQualityRead?:()=>Promise<void>; mediaCheckPending?:boolean; graphControl?:GraphEdgeControl; live?:LiveAdmission; receipt?:OperationReceipt; view: OperationSnapshot; dir: string; control: RunControl; session?: Session; commit?: () => void; rollbackCheckpoint?: () => void; beforeCommit?: () => Promise<void>; finalizing?: boolean };
type StoredArtifact = { view: Artifact; path: string; sessionId: string; operationId: string; bundleSha256?: string; runtimeBundle?:RuntimeBundleEvidence; authoredRuntimeBundle?:AuthoredRuntimeEvidence; constantTempoStingerRuntimeBundle?:ConstantTempoStingerRuntimeEvidence; checkSavedCustody?: () => Promise<void>; checkDraftCustody?: () => Promise<void> };
const INPUT_BYTES=20*1024*1024;
const RESERVATION:Record<OperationKind,number>={'authored-init':56*1024*1024,'stinger-sidechain-attach':56*1024*1024,'stinger-checkpoint':56*1024*1024,'stinger-media-replace':56*1024*1024,'stinger-attach':56*1024*1024,'inspect-runtime':2*1024*1024,'inspect-build':26*1024*1024,'runtime-export':24*1024*1024,'media-update':MEDIA_UPDATE_LIMITS.reservation,'prepare-wav':WAV_PREPARATION_LIMITS.reservation,'restore-preparation':WAV_PREPARATION_LIMITS.reservation,'check-stems':40*1024*1024,import:64*1024*1024,export:34*1024*1024,'graph-edge-live':1024*1024,'initial-live':1024*1024,open:1024*1024,command:1024*1024,validate:56*1024*1024,checkpoint:56*1024*1024,'save-as':56*1024*1024,build:56*1024*1024,'draft-audition':56*1024*1024,create:56*1024*1024};
const STATIC_ROOT=path.join(path.dirname(fileURLToPath(import.meta.url)),'web');
export const STATIC_FILES:Record<string,{name:string;type:string}>=Object.fromEntries([...WEB_ASSETS.map(name=>['/'+name,{name,type:name.endsWith('.html')?'text/html; charset=utf-8':name.endsWith('.css')?'text/css; charset=utf-8':'text/javascript; charset=utf-8'}]),['/',{name:'index.html',type:'text/html; charset=utf-8'}]]);
function jsonParse(text:string):Record<string,unknown> { try{return record(JSON.parse(text));}catch(e){if(e instanceof ApiError)throw e;throw new ApiError(422,'invalid_tool_json','The executable did not return a valid JSON object.');} }
function receiptHash(value:unknown):string { return hashString(Array.isArray(value)&&value.length===64&&value.every(n=>Number.isInteger(n)&&n>=0&&n<=127)?String.fromCharCode(...value as number[]):value); }
function authored(value:unknown):string { assert(typeof value==='string'&&Buffer.byteLength(value)>0&&Buffer.byteLength(value)<=255&&!/[\x00-\x1f\x7f]/.test(value),'invalid_identity','Invalid authored identity.');return value; }
export function planFor(session:Pick<Session,'project'|'actions'|'draft'>):Plan {
  if(session.draft.schema===V3_DRAFT){const d=session.draft;assert(session.project.planSchema===V3_PLAN,'invalid_plan','V3 draft requires explicit project identity.');return parseV3Plan({...initialV3Plan(session.project.baseHash,d.policy_sha256,d.authority_sha256,d.saved_revision),actions:session.actions});}
  assert(session.project.planSchema!==V3_PLAN,'invalid_plan','V3 project requires native V3 draft.');
  return {schema:session.project.planSchema,expected_project_sha256:session.project.baseHash,actions:[...session.actions as LegacyPlanAction[],{operation:'save',document_id:1,expected_revision:session.draft.document_revision,swap:null}]};
}
export function initialPlan(project:Pick<Project,'baseHash'|'planSchema'|'policyHash'|'authorityHash'|'savedRevision'>):Plan {
  if(project.planSchema===V3_PLAN)return initialV3Plan(project.baseHash,hashString(project.policyHash),hashString(project.authorityHash),project.savedRevision??1);
  return {schema:project.planSchema,expected_project_sha256:project.baseHash,actions:[{operation:'save',document_id:1,expected_revision:1,swap:null}]};
}
function snapshot(s:Session):SessionSnapshot { return {id:s.id,projectId:s.project.id,projectName:s.project.name,projectLocation:s.project.location||null,revision:s.revision,draft:s.draft,actionCount:s.actions.length,maxActions:LIMITS.planActions-1,generation:s.draft.generation,locked:s.operationId!==null,operationId:s.operationId,validation:s.validation,artifact:s.artifact,saved:!s.draft.dirty}; }
/** Select only the explicit metadata capability; the native owner interprets source. */
export async function projectPlanSchema(root:string):Promise<Plan['schema']> {
  const marker=path.join(root,'author-spec.json');
  let hasMarker=true;try { await fs.lstat(marker); } catch(error) { if((error as NodeJS.ErrnoException).code!=='ENOENT')throw error;hasMarker=false; }
  if(hasMarker){const text=(await readBounded(marker,16*1024)).toString('utf8');if(jsonParse(text).schema==='bugu.sme.authored-scene-policy/v1')parseAuthoredScenePolicy(text);else parseSupportedV3Policy(text);return V3_PLAN;}
  const file=path.join(root,'scene-author-v1.json');
  try { await fs.lstat(file); } catch(error) { if((error as NodeJS.ErrnoException).code==='ENOENT')return 'bugu.sme.scene-edit/v1';throw error; }
  const metadata=jsonParse((await readBounded(file,64*1024)).toString('utf8'));
  return metadata.schema==='bugu.sme.scene-author/v2'?'bugu.sme.scene-edit/v2':'bugu.sme.scene-edit/v1';
}
function authoredBoundary<T>(status:400|422,read:()=>T):T {try{return read();}catch(e){if(e instanceof AuthoredTimingError)throw new ApiError(status,status===422?'invalid_authored_native_draft':e.code,e.message);throw e;}}
export function parseCommand(value:unknown):Command {return authoredBoundary(400,()=>parseCommandInner(value));}
function parseCommandInner(value:unknown):Command {
  const raw=record(value);
  if(raw.type==='set-authored-timing'||raw.type==='set-initial-state'||raw.type==='add-layer'||raw.type==='remove-layer'||raw.type==='swap-layer-sounds'||raw.type==='set-layer-gain'||raw.type==='set-fixed-sidechain'||raw.type==='set-stinger-overlay'||raw.type==='set-exit-cue'||raw.type==='set-node-position'||raw.type==='retarget'||raw.type==='split-state'||raw.type==='merge-state'||raw.type==='add-edge'||raw.type==='remove-edge')return parseV3Command(raw);
  if(raw.type==='undo'||raw.type==='redo'){fields(raw,['type']);return {type:raw.type};}
  if(raw.type==='remove-track') {
    fields(raw,['type','layerId','expectedSegmentId','expectedSoundId']);
    return {type:'remove-track',layerId:authored(raw.layerId),expectedSegmentId:authored(raw.expectedSegmentId),expectedSoundId:authored(raw.expectedSoundId)};
  }
  if(raw.type==='add-track') {
    fields(raw,['type','segmentId','layerId','soundId','expectedLayerCount']);
    assert(Number.isInteger(raw.expectedLayerCount)&&Number(raw.expectedLayerCount)>=1&&Number(raw.expectedLayerCount)<4,'invalid_layer_count','Choose a scene with one to three tracks.');
    return {type:'add-track',segmentId:authored(raw.segmentId),layerId:authored(raw.layerId),soundId:authored(raw.soundId),expectedLayerCount:raw.expectedLayerCount as number};
  }
  if(raw.type==='exchange') {
    fields(raw,['type','layerAId','layerBId','expectedSegmentAId','expectedSegmentBId']);
    const command:Command={type:'exchange',layerAId:authored(raw.layerAId),layerBId:authored(raw.layerBId),expectedSegmentAId:authored(raw.expectedSegmentAId),expectedSegmentBId:authored(raw.expectedSegmentBId)};
    assert(command.layerAId!==command.layerBId&&command.expectedSegmentAId!==command.expectedSegmentBId,'invalid_exchange','Choose two different tracks in different scenes.');
    return command;
  }
  if(raw.type==='gain') {
    fields(raw,['type','layerId','expectedGainDb','gainDb']);
    assert(typeof raw.expectedGainDb==='number'&&Number.isFinite(raw.expectedGainDb)&&typeof raw.gainDb==='number'&&Number.isInteger(raw.gainDb)&&raw.gainDb>=-60&&raw.gainDb<=0,'invalid_gain','Gain must be an integer from -60 to 0 dB.');
    assert(raw.expectedGainDb!==raw.gainDb,'unchanged_gain','Choose a different gain value.');
    return {type:'gain',layerId:authored(raw.layerId),expectedGainDb:raw.expectedGainDb,gainDb:raw.gainDb};
  }
  fields(raw,['type','layerAId','layerBId','expectedSoundAId','expectedSoundBId']);assert(raw.type==='swap','invalid_command','Unsupported command.');
  return {type:'swap',layerAId:authored(raw.layerAId),layerBId:authored(raw.layerBId),expectedSoundAId:authored(raw.expectedSoundAId),expectedSoundBId:authored(raw.expectedSoundBId)};
}
export function commandToPlanAction(command:Command,revision:number):LegacyPlanAction {
  assert(command.type!=='set-authored-timing'&&command.type!=='set-initial-state'&&command.type!=='add-layer'&&command.type!=='remove-layer'&&command.type!=='swap-layer-sounds'&&command.type!=='set-layer-gain'&&command.type!=='set-fixed-sidechain'&&command.type!=='set-stinger-overlay'&&command.type!=='set-exit-cue'&&command.type!=='set-node-position'&&command.type!=='retarget'&&command.type!=='split-state'&&command.type!=='merge-state'&&command.type!=='add-edge'&&command.type!=='remove-edge','unsupported_command','Graph editing requires explicit V3 capability.',409);
  return {operation:command.type==='remove-track'?'remove_track':command.type==='add-track'?'add_track':command.type,document_id:1,expected_revision:revision,
    swap:command.type==='swap'?{layer_a:command.layerAId,layer_b:command.layerBId,expected_sound_a:command.expectedSoundAId,expected_sound_b:command.expectedSoundBId}:null,
    ...(command.type==='exchange'?{exchange:{layer_a:command.layerAId,layer_b:command.layerBId,expected_segment_a:command.expectedSegmentAId,expected_segment_b:command.expectedSegmentBId}}:{}),
    ...(command.type==='remove-track'?{remove_track:{layer:command.layerId,expected_segment:command.expectedSegmentId,expected_sound:command.expectedSoundId}}:{}),
    ...(command.type==='add-track'?{add_track:{segment:command.segmentId,layer:command.layerId,sound:command.soundId,expected_layer_count:command.expectedLayerCount}}:{}),
    ...(command.type==='gain'?{gain:{layer:command.layerId,expected_gain_db:command.expectedGainDb,gain_db:command.gainDb}}:{})};
}
export function validateDraft(raw:Record<string,unknown>,plan:Plan,planHash:string):Draft {
  if(plan.schema===V3_PLAN)return authoredBoundary(422,()=>validateV3Draft(raw,parseV3Plan(plan),planHash));
  const variable=plan.schema==='bugu.sme.scene-edit/v2';
  assert(plan.schema==='bugu.sme.scene-edit/v1'||variable,'invalid_preview','Unsupported plan schema.',422);
  fields(raw,['schema','base_project_sha256','draft_sha256','plan_sha256','document_revision','dirty','can_undo','can_redo','published','validation_status','scenes','generation',...(variable?['available_sounds']:[])]);
  assert(raw.schema===(variable?'bugu.sme.web-draft/v2':'bugu.sme.web-draft/v1')&&raw.published===false&&raw.validation_status==='not_run','invalid_preview','Invalid preview authority.',422);
  assert(hashString(raw.base_project_sha256)===plan.expected_project_sha256&&hashString(raw.plan_sha256)===planHash,'preview_mismatch','Preview does not match the frozen plan.',422);hashString(raw.draft_sha256);
  assert(positive(raw.document_revision)===plan.actions.at(-1)!.expected_revision,'preview_mismatch','Preview revision does not match the frozen plan.',422);
  assert(typeof raw.dirty==='boolean'&&typeof raw.can_undo==='boolean'&&typeof raw.can_redo==='boolean'&&Number.isSafeInteger(raw.generation)&&Number(raw.generation)>=0&&Number(raw.generation)<=LIMITS.generations,'invalid_preview','Invalid preview state.',422);
  assert(Array.isArray(raw.scenes)&&raw.scenes.length===4,'invalid_preview','Expected the fixed four-scene profile.',422);
  const sceneIds=new Set<string>();const layerIds=new Set<string>();const sounds=new Set<string>();
  for(const value of raw.scenes as unknown[]) { const scene=fields(value,['id','name','layers']);const sid=authored(scene.id);authored(scene.name);assert(!sceneIds.has(sid),'invalid_preview','Duplicate scene identity.',422);sceneIds.add(sid);assert(Array.isArray(scene.layers)&&(variable?scene.layers.length>=1&&scene.layers.length<=4:scene.layers.length===4),'invalid_preview','Expected four layers per scene.',422);
    for(const lv of scene.layers as unknown[]){const layer=fields(lv,['id','name','sound_id','sound_name','path','gain_db']);assert(typeof layer.gain_db==='number'&&Number.isFinite(layer.gain_db),'invalid_preview','Invalid layer gain.',422);const lid=authored(layer.id);const sound=authored(layer.sound_id);authored(layer.name);authored(layer.sound_name);assert(!layerIds.has(lid)&&!sounds.has(sound),'invalid_preview','Duplicate layer or sound identity.',422);layerIds.add(lid);sounds.add(sound);assert(typeof layer.path==='string'&&!path.isAbsolute(layer.path)&&!layer.path.includes('\\')&&!layer.path.split('/').some(x=>x==='..'||x==='.'||x==='')&&!/[\x00-\x1f\x7f]/.test(layer.path),'invalid_preview','Unsafe media path in preview.',422);}
  }
  if(variable){
    assert(Array.isArray(raw.available_sounds)&&raw.available_sounds.length<=12,'invalid_preview','Invalid retained sound library.',422);
    for(const value of raw.available_sounds){const sound=fields(value,['id','name','path']);const id=authored(sound.id);authored(sound.name);assert(!sounds.has(id),'invalid_preview','Duplicate retained sound identity.',422);sounds.add(id);assert(typeof sound.path==='string'&&!path.isAbsolute(sound.path)&&!sound.path.includes('\\')&&!sound.path.split('/').some(x=>x==='..'||x==='.'||x==='')&&!/[\x00-\x1f\x7f]/.test(sound.path),'invalid_preview','Unsafe media path in preview.',422);}
    assert(sounds.size===16,'invalid_preview','Expected exactly sixteen retained sounds.',422);
  }
  return raw as unknown as Draft;
}

export async function startServer(input:ServerConfig):Promise<{server:http.Server; origin:string; token:string; close:()=>Promise<void>}> {
  input=parseStartupConfig(input);
  const instanceId=randomUUID();
  assert(process.platform==='linux','unsupported_platform','This adapter currently requires Linux process-group semantics.');
  const cfg=fields(input,['workRoot','executables','projects'],['port','recipes','recoverFrom']);
  const port=cfg.port===undefined?0:cfg.port as number;assert(typeof port==='number'&&Number.isInteger(port)&&port>=0&&port<=65535,'invalid_port','Invalid local port.');
  const workRoot=absolute(cfg.workRoot);await safeExisting(path.dirname(workRoot),'directory');
  const executables=fields(cfg.executables,['author','preview','runtime'],['authoredSceneProjectV1','authoredScenePublisherV1','authoredSceneRuntimeV1','graphEdgeLiveV1','constantTempoStingerSidechainProjectV1','constantTempoStingerSidechainAttachV1','constantTempoStingerSidechainPublisherV1','constantTempoStingerSidechainRuntimeV1','constantTempoStingerCheckpointV1','constantTempoStingerMediaReplaceV1','constantTempoStingerAttachV1','constantTempoStingerProjectV1','constantTempoStingerPublisherV1','constantTempoStingerRuntimeV1','mediaUpdateV3','checkpointV3','prepareWavV1','stemCheckV1','projectV3','runtimeV3','initialLive','stingerPublisherV1','stingerRuntimeV1','sidechainPublisherV1','sidechainRuntimeV1']);
  for(const value of Object.values(executables)){const pin=fields(value,['path','sha256']);absolute(pin.path);hashString(pin.sha256);await verifyExecutable(pin as unknown as ServerConfig['executables']['author']);}
  assert(Array.isArray(cfg.projects)&&cfg.projects.length<=LIMITS.sessions,'project_limit','Register at most eight projects.');
  assert(cfg.recipes===undefined||Array.isArray(cfg.recipes)&&cfg.recipes.length<=8,'recipe_limit','Register at most eight recipes.');
  function constantTempoStingerPins(){return Boolean(config.executables.constantTempoStingerProjectV1&&config.executables.constantTempoStingerPublisherV1&&config.executables.constantTempoStingerRuntimeV1);}
  function constantTempoStingerTools(){assert(constantTempoStingerPins(),'overlay_tool_unavailable','All three versioned Stinger pins required.',409);return {constantTempoStingerProjectV1:config.executables.constantTempoStingerProjectV1!,constantTempoStingerPublisherV1:config.executables.constantTempoStingerPublisherV1!,constantTempoStingerRuntimeV1:config.executables.constantTempoStingerRuntimeV1!};}
  function isTempoStinger(d:Draft):boolean{return d.schema===V3_DRAFT&&supportsConstantTempoStingerEdit(d);}
  function portableBinding(s:SessionSnapshot,a:Artifact,op:OperationSnapshot|undefined,b:Record<string,unknown>):asserts s is SessionSnapshot&{draft:DraftV3}{return isTempoStinger(s.draft)?assertConstantTempoStingerExportBinding(s,a,op,b):assertExportBinding(s,a,op,b);}
  function runtimeBinding(s:SessionSnapshot,a:Artifact,op:OperationSnapshot|undefined,b:Record<string,unknown>):asserts s is SessionSnapshot&{draft:DraftV3}{return s.draft.schema===V3_DRAFT&&supportsAuthoredTimingEdit(s.draft)?assertAuthoredRuntimeExportBinding(s,a,op,b):isTempoStinger(s.draft)?assertConstantTempoStingerRuntimeExportBinding(s,a,op,b):assertRuntimeExportBinding(s,a,op,b);}
  async function projectAuthorRole(root:string):Promise<'authoredSceneProjectV1'|'projectV3'|'constantTempoStingerProjectV1'|'constantTempoStingerSidechainProjectV1'> {
    const source=await readBounded(path.join(root,'project.toml'),64*1024),metadata=readAuthorMetadata(source);
    const policyText=(await readBounded(path.join(root,'author-spec.json'),16*1024)).toString('utf8');
    if(jsonParse(policyText).schema==='bugu.sme.authored-scene-policy/v1'){parseAuthoredScenePolicy(policyText);assert(input.executables.authoredSceneProjectV1,'v3_tool_unavailable','Register the unified authored scene author pin.',409);return 'authoredSceneProjectV1';}
    const policy=parseV3PolicyFacts(policyText);
    const combined=policy.mode==='constant'&&metadata.has('bugu.stinger-overlay.v1');
    const role=combined&&metadata.has('bugu.fixed-sidechain.v1')?'constantTempoStingerSidechainProjectV1':combined?'constantTempoStingerProjectV1':'projectV3';
    assert(input.executables[role],'v3_tool_unavailable','Register the independently pinned author entry for this exact project capability.',409);
    return role;
  }
  function checkAuthorRole(role:string,draft:DraftV3){assert((role==='authoredSceneProjectV1')===supportsAuthoredTimingEdit(draft),'preview_mismatch','Native authored timing role mismatch.',422);assert((role==='constantTempoStingerSidechainProjectV1')===supportsConstantTempoStingerSidechainEdit(draft),'preview_mismatch','Native combined author role mismatch.',422);assert((role==='constantTempoStingerProjectV1')===supportsConstantTempoStingerEdit(draft),'preview_mismatch','Native author omitted or substituted its explicit versioned capability.',422);}
  async function projectIdentity(root:string){
    const planSchema=await projectPlanSchema(root);
    if(planSchema!==V3_PLAN)return {planSchema};
    await projectAuthorRole(root);
    return {planSchema,policyHash:sha256(await readBounded(path.join(root,'author-spec.json'),16*1024)),authorityHash:sha256(await readBounded(path.join(root,'source-provenance-v3.json'),256*1024))};
  }
  const projects=new Map<string,Project>();const recipes=new Map<string,Recipe>();const protectedPaths:string[]=[];
  for(const value of cfg.projects as unknown[]){const row=fields(value,['id','name','path']);const id=identity(row.id);assert(!projects.has(id),'duplicate_id','Duplicate project ID.');const root=await safeExisting(absolute(row.path),'directory');const seal=await scanTree(root,INPUT_BYTES);const baseHash=sha256(await readBounded(path.join(root,'project.toml'),64*1024));projects.set(id,{id,name:displayName(row.name),path:root,seal:seal.hash,baseHash,...await projectIdentity(root),derived:false});protectedPaths.push(root);}
  for(const value of (cfg.recipes||[]) as unknown[]){const row=fields(value,['id','name','path']);const id=identity(row.id);assert(!recipes.has(id),'duplicate_id','Duplicate recipe ID.');const file=await safeExisting(absolute(row.path),'file');await readBounded(file,64*1024);const root=path.dirname(file);const seal=await scanTree(root,INPUT_BYTES);recipes.set(id,{id,name:displayName(row.name),path:file,root,seal:seal.hash});protectedPaths.push(root);}
  await safeExisting(STATIC_ROOT,'directory');
  for(const file of Object.values(STATIC_FILES))await readBounded(path.join(STATIC_ROOT,file.name),1024*1024);
  protectedPaths.push(STATIC_ROOT,...Object.values(input.executables).map(x=>x.path));
  for(const p of protectedPaths)assert(!within(p,workRoot)&&!within(workRoot,p),'output_input_conflict','The fresh working directory must be disjoint from all registered inputs and executables.');
  let restart:Catalog|null=null; let diskRecovery:DiskRecovery|undefined;
  if(input.recoverFrom){
    assert(!within(input.recoverFrom,workRoot)&&!within(workRoot,input.recoverFrom),'output_input_conflict','Recovery input and fresh output must be disjoint.');
    try{restart=await loadCatalog(input.recoverFrom);diskRecovery=restart.view;}catch(error){diskRecovery={status:'blocked',candidates:[],issues:[{code:error instanceof ApiError?error.code:'prior_metadata_unreadable'}]};}
  }
  await fs.mkdir(workRoot,{mode:0o700});await fs.mkdir(path.join(workRoot,'operations'),{mode:0o700});await fs.mkdir(path.join(workRoot,'sessions'),{mode:0o700});
  await writeFresh(path.join(workRoot,'owner.json'),JSON.stringify({schema:API_SCHEMA,recoverySchema:RESTART_SCHEMA,instanceId,pid:process.pid,createdAt:new Date().toISOString(),...(input.executables.prepareWavV1?{prepareWavToolSha256:input.executables.prepareWavV1.sha256}:{}),...(input.executables.stemCheckV1?{stemCheckToolSha256:input.executables.stemCheckV1.sha256}:{}),contract:'cooperating-writers-not-filesystem-CAS',limits:LIMITS})+'\n');
  if(diskRecovery?.issues.length)await writeFresh(path.join(workRoot,'imported-recovery.json'),JSON.stringify({schema:RESTART_SCHEMA,issues:diskRecovery.issues})+'\n');
  const sessions=new Map<string,Session>();const operations=new Map<string,Operation>();const gate=new AdmissionGate();const artifacts=new Map<string,StoredArtifact>();const exports=new Map<string,{view:PortableExport;path:string;sessionId:string;operationId:string}>();
  const runtimeExports=new Map<string,{view:RuntimeExport;path:string;sessionId:string;operationId:string;artifact:StoredArtifact}>();
  const preparations=new Map<string,{view:import('./contracts.ts').WavPreparationResult;evidence:PreparationEvidence;operationId:string;catalog?:Catalog;restoreReceiptSha256?:string;restoreVerifySha256?:string}>();
  const token=randomBytes(32).toString('hex');let origin='';let host='';let closing=false;let uploadReading=false;let preparationDownloadReading=false;let draftDownloadReading=false;
  const config=input;
  let waveformAbort:AbortController|null=null;
  async function unchanged(project:Project){assert((await scanTree(project.path,INPUT_BYTES)).hash===project.seal,'source_changed','Registered project files changed. Start a new server after reviewing the source.',409);}
  async function runtimeBuildUnchanged(a:StoredArtifact,check=()=>{}){
    const build=operations.get(a.operationId);check();
    assert(build&&!build.finalizing&&build.view.kind==='build'&&build.view.status==='succeeded'&&build.view.receiptStatus==='persisted'&&!build.control.custodyUnknown&&isDeepStrictEqual(build.view.artifact,a.view)&&(a.runtimeBundle||a.constantTempoStingerRuntimeBundle||a.authoredRuntimeBundle),'runtime_build_unavailable','A persisted saved Build with verified runtime bundle custody is required.',409);
    assert((await readBounded(path.join(build.dir,'operation.json'),256*1024)).equals(Buffer.from(JSON.stringify(build.view,null,2)+'\n')),'runtime_bundle_changed','Persisted Build operation changed.',409);check();
    if(a.authoredRuntimeBundle){await a.checkSavedCustody!();await readVerifiedAuthoredRuntimeBundle(a.authoredRuntimeBundle,a.view,check);}else if(a.constantTempoStingerRuntimeBundle)await readVerifiedConstantTempoStingerRuntimeBundle(a.constantTempoStingerRuntimeBundle,a.view,check);else await readVerifiedRuntimeBundle(a.runtimeBundle!,a.view,check);
  }
  function readableSnapshot(s:Session):SessionSnapshot{const op=gate.active?operations.get(gate.active):undefined;return (op?.view.kind==='stinger-attach'||(op?.view.kind==='stinger-media-replace'||(op?.view.kind==='stinger-checkpoint'||op?.view.kind==='stinger-sidechain-attach')))&&op.finalizing&&op.heldSnapshot&&op.session===s?{...op.heldSnapshot,locked:true,operationId:op.view.id}:snapshot(s);}
  async function recipeUnchanged(recipe:Recipe){assert((await scanTree(recipe.root,INPUT_BYTES)).hash===recipe.seal,'source_changed','Registered recipe inputs changed.',409);}
  async function persistOperation(op:Operation){if(op.receipt)await op.receipt.write(op.view);else await writeReceipt(path.join(op.dir,'operation.json'),op.view);}
  async function publication(op:Operation,purpose:'authored-init'|'stinger-sidechain-attach'|'stinger-checkpoint'|'stinger-media-replace'|'stinger-attach'|'media-update'|'checkpoint'|'save-as'|'private-validation'|'create'|'import',outputRelativePath:string,observed?:Record<string,unknown>,staging?:import('./contracts.ts').CreateStagePublication){
    const previous=op.view.publication;op.view.publication={status:observed?'observed':'unknown',purpose,outputId:previous?.outputId||randomUUID(),receiptId:op.view.id,outputRelativePath:path.relative(workRoot,path.join(op.dir,outputRelativePath)),receiptRelativePath:path.relative(workRoot,path.join(op.dir,'publication.json')),registered:false,...((staging||previous?.staging)?{staging:staging||previous!.staging}:{})};
    for(const [source,target] of [['before_project_sha256','beforeSha256'],['after_project_sha256','afterSha256'],['project_sha256','afterSha256'],['plan_sha256','planSha256']] as const)if((observed?.lineage?record(observed.lineage):observed)?.[source]!==undefined){try{op.view.publication[target]=receiptHash((observed?.lineage?record(observed.lineage):observed)![source]);}catch{/* Preserve observed publication even if its hash is malformed. */}}
    await writeReceipt(path.join(op.dir,'publication.json'),{...op.view.publication,receipt:observed||null});await persistOperation(op);
  }
  async function persistSession(session:Session){
    const view=snapshot(session);await writeReceipt(path.join(workRoot,'sessions',`${session.id}.json`),view);
    const {id,name,path:projectPath,seal,baseHash,planSchema,derived}=session.project;
    const state:DurableSession={schema:RESTART_SCHEMA,instanceId,sessionId:session.id,project:{id,name,path:projectPath,seal,baseHash,planSchema,derived},revision:session.revision,snapshotHash:sha256(JSON.stringify(view,null,2)+'\n'),draftHash:session.draft.draft_sha256,dirty:session.draft.dirty,generation:session.draft.generation,operationId:session.operationId,plan:planFor(session),...(session.draft.schema===V3_DRAFT?{v3:v3RecoveryBinding(session.draft)}:{})};
    await writeReceipt(path.join(workRoot,'sessions',`${session.id}.restart.json`),state);
  }
  async function phase(op:Operation,name:string){op.view.phase=name;await persistOperation(op);if(op.control.cancelRequested)throw new ApiError(409,'cancelled','Operation cancelled.');}
  async function invoke(op:Operation,kind:keyof ServerConfig['executables'],args:string[],label:string){try{const pin=config.executables[kind];assert(pin,'v3_tool_unavailable','The required pinned V3 tool is not configured.',409);return await runChild(pin,args,op.dir,label,(kind==='runtime'||kind==='runtimeV3'||kind==='stingerRuntimeV1'||kind==='constantTempoStingerRuntimeV1'||kind==='authoredSceneRuntimeV1')?LIMITS.runtimeTimeoutMs:LIMITS.cliTimeoutMs,op.control,workRoot);}catch(e){if(kind==='prepareWavV1'){let rejection:ApiError|null=null;try{rejection=preparationNativeFailure(e,args[0],await readBounded(path.join(op.dir,`${label}.stdout.log`),WAV_PREPARATION_LIMITS.jsonBytes),await readBounded(path.join(op.dir,`${label}.stderr.log`),WAV_PREPARATION_LIMITS.jsonBytes));}catch{/* The original process/custody error stays authoritative. */}if(rejection)throw rejection;}if(kind==='author'&&e instanceof ApiError){try{const report=jsonParse((await readBounded(path.join(op.dir,`${label}-diagnostics.json`),64*1024)).toString('utf8'));if(Array.isArray(report.diagnostics))e.details={...(e.details!==null&&typeof e.details==='object'?e.details:{}),diagnostics:report.diagnostics};}catch{/* The original process error remains authoritative. */}}throw e;}}
  async function checkCuePolicy(project:Project,draft:DraftV3){await validateCurrentMediaLedger(project.path,draft);const bytes=await readBounded(path.join(project.path,'author-spec.json'),16*1024);assert(sha256(bytes)===draft.policy_sha256,'preview_mismatch','Author policy bytes changed.',422);const authoredRole=supportsAuthoredTimingEdit(draft);if(authoredRole)parseAuthoredScenePolicy(bytes.toString('utf8'));const timed=authoredRole?false:assertV3PolicyTiming(bytes.toString('utf8'),draft).mode==='cue';assert(timed===(draft.cue_timing!==undefined),'preview_mismatch','Explicit author policy and exit Cue capability disagree.',422);if(draft.fixed_sidechain){parseFixedSidechainDefinition(draft.fixed_sidechain.definition);assert(draft.stinger_overlay&&!timed,'unsupported_sidechain','Fixed sidechain requires an existing non-Cue Stinger.',409);}if(draft.stinger_overlay){assert(!timed,'unsupported_overlay','Cue profiles do not support this Stinger overlay.',409);const d=parseOverlayDefinition(draft.stinger_overlay.definition);const audio=await readBounded(path.join(project.path,d.source_path),96044);validateOverlayAudio(d,audio);assert(sha256(audio)===d.audio_sha256,'overlay_binding_mismatch','Retained Stinger WAV differs from the source definition.',422);await unchanged(project);}}
  async function preview(op:Operation,project:Project,plan:Plan,label='preview'):Promise<Draft>{
    await unchanged(project);
    if(plan.schema===V3_PLAN){
      const source=await readBounded(path.join(project.path,'project.toml'),64*1024);
      assert(sha256(source)===project.baseHash,'source_changed','Registered source identity changed.',409);
      const metadata=readAuthorMetadata(source);
      // A hash-pinned old executable may silently omit newly authored metadata.
      // Re-prove awareness on a no-actions read, even for restored/saved sessions.
      // Then replay normally: Undo may legitimately remove the declaration.
      if(metadata.has(SIDECHAIN_METADATA)||(plan.actions.length===0&&project.savedRevision===undefined)){
        const authorRole=await projectAuthorRole(project.path);const result=await invoke(op,authorRole,['--operation','read','--project',project.path],`${label}-baseline-read`);
        assert(Buffer.byteLength(result.stdout)<=256*1024,'preview_limit','V3 read response is too large.',422);
        const raw=jsonParse(result.stdout);const revision=positive(raw.saved_revision);
        assert(project.savedRevision===undefined||project.savedRevision===revision,'preview_mismatch','Native baseline saved revision changed.',422);
        const empty=initialV3Plan(project.baseHash,hashString(project.policyHash),hashString(project.authorityHash),revision);
        const checked=authoredBoundary(422,()=>validateV3Draft(raw,empty,hashString(raw.plan_sha256)));checkAuthorRole(authorRole,checked);validateSidechainBaseline(source,checked);await checkCuePolicy(project,checked);await unchanged(project);
        project.savedRevision=revision;if(plan.actions.length===0)plan=empty;
      }
    }
    const text=JSON.stringify(plan)+'\n';assert(Buffer.byteLength(text)<=16*1024,'plan_limit','Edit plan exceeds the core byte limit.',409);const file=path.join(op.dir,`${label}-plan.json`);await writeFresh(file,text);
    const result=await invoke(op,plan.schema===V3_PLAN?await projectAuthorRole(project.path):'preview',plan.schema===V3_PLAN?['--operation','preview','--project',project.path,'--plan',file]:['--project',project.path,'--plan',file],label);assert(Buffer.byteLength(result.stdout)<=256*1024,'preview_limit','Preview response is too large.',422);await unchanged(project);const checked=validateDraft(jsonParse(result.stdout),plan,sha256(text));if(checked.schema===V3_DRAFT){checkAuthorRole(await projectAuthorRole(project.path),checked);await checkCuePolicy(project,checked);if(plan.schema===V3_PLAN){
      if(plan.actions.length===0)validateSidechainBaseline(await readBounded(path.join(project.path,'project.toml'),64*1024),checked);
      // A direct set after the latest history traversal has an exact known result.
      // Unknown persisted Undo/Redo history is not reconstructed by this adapter.
      for(let i=plan.actions.length-1;i>=0;i--){const action=plan.actions[i];if(action.operation==='undo'||action.operation==='redo')break;if(action.operation==='set_fixed_sidechain'){assert(checked.fixed_sidechain?.definition===action.set_fixed_sidechain.definition,'preview_mismatch','Native replay omitted or changed the sidechain edit.',422);break;}}
    }}return checked;
  }
  async function registerProject(dir:string,name:string):Promise<Project>{await safeExisting(dir,'directory');assert(within(workRoot,dir),'output_scope','Output escaped the owned working directory.');const seal=await scanTree(dir,INPUT_BYTES);const baseHash=sha256(await readBounded(path.join(dir,'project.toml'),64*1024));return {id:randomUUID(),name,path:dir,seal:seal.hash,baseHash,...await projectIdentity(dir),derived:true,location:path.relative(workRoot,dir)};}
  async function edit(op:Operation,s:Session,plan:Plan,label:string):Promise<Project>{
    await phase(op,label==='validation'?'validating':'saving');const planText=JSON.stringify(plan)+'\n';const planFile=path.join(op.dir,`${label}-plan.json`);await writeFresh(planFile,planText);const destination=path.join(op.dir,label==='validation'?'private-validation-candidate':'saved-project');await unchanged(s.project);await captureTree(s.project.path,path.join(op.dir,'input-project'),INPUT_BYTES);
    if(plan.schema===V3_PLAN){
      assert(s.draft.schema===V3_DRAFT,'invalid_plan','V3 save requires a V3 draft.');
      if(supportsAuthoredTimingEdit(s.draft))assert((await scanTree(path.join(op.dir,'input-project'),INPUT_BYTES)).hash===s.project.seal,'authored_save_custody_changed','Saved source changed during capture.',409);
      await publication(op,label==='validation'?'private-validation':'save-as',path.basename(destination));
      const result=await invoke(op,await projectAuthorRole(s.project.path),['--operation','save','--project',path.join(op.dir,'input-project'),'--plan',planFile,'--output-dir',destination],label);
      const receipt=jsonParse(result.stdout);
      if(isV3PublishedReceipt(receipt))await publication(op,label==='validation'?'private-validation':'save-as',path.basename(destination),receipt);
      await unchanged(s.project);
      validateV3SaveReceipt(receipt,s.draft,s.project.baseHash,sha256(planText));
      const project=await registerProject(destination,s.project.name);assert(project.planSchema===V3_PLAN&&project.baseHash===s.draft.draft_sha256&&project.policyHash===s.draft.policy_sha256,'edit_receipt_mismatch','V3 saved source or immutable policy changed.',422);project.savedRevision=s.draft.document_revision;
      const reopened=await preview(op,project,initialPlan(project),`${label}-verified`);
      assert(reopened.schema===V3_DRAFT,'saved_preview_mismatch','The V3 saved project did not reopen as V3.',422);
      validateV3Reopened(reopened,s.draft);
      return project;
    }
    await publication(op,label==='validation'?'private-validation':'save-as',path.basename(destination));const result=await invoke(op,'author',['--diagnostics-json',`${label}-diagnostics.json`,'edit-project','input-project','--commands',path.basename(planFile),'--into',path.basename(destination)],label);const receipt=jsonParse(result.stdout);if(receipt.schema==='bugu.sme.edit-project-result/v1'&&receipt.project_published===true)await publication(op,label==='validation'?'private-validation':'save-as',path.basename(destination),receipt);await unchanged(s.project);
    assert(receipt.schema==='bugu.sme.edit-project-result/v1'&&receipt.original_modified===false&&receipt.draft_saved===true&&receipt.project_published===true&&receipt.before_project_sha256===s.project.baseHash&&receipt.after_project_sha256===s.draft.draft_sha256&&receipt.plan_sha256===sha256(planText)&&receipt.final_revision===s.draft.document_revision,'edit_receipt_mismatch','The save receipt does not match this draft.',422);
    const project=await registerProject(destination,s.project.name);assert(project.planSchema===s.project.planSchema,'edit_receipt_mismatch','Saved project changed its explicit capability version.',422);assert(project.baseHash===s.draft.draft_sha256,'edit_receipt_mismatch','Saved project hash does not match this draft.',422);return project;
  }
  async function checkCapturedStems(op:Operation,upload:ParsedStemUpload,checkInput:()=>Promise<void>):Promise<Record<string,unknown>>{
    const pin=config.executables.stemCheckV1;assert(pin,'stem_check_unavailable','Register the pinned read-only stem check tool.',409);
    await phase(op,'checking-stems');await checkInput();
    let nativeReceipt:Record<string,unknown>,result:import('./contracts.ts').StemCheckResult;
    try{
      const checked=await invoke(op,'stemCheckV1',['--diagnostics-json','stem-check-diagnostics.json','check-scene','input-recipe/recipe.json'],'stem-check');
      nativeReceipt=validateStemPreflightReceipt(jsonParse(checked.stdout),upload);result=passedStemCheck(upload);
    }catch(error){
      await checkInput();
      if(!(error instanceof ApiError)||error.code!=='process_failed'||op.control.custodyUnknown)throw error;
      nativeReceipt=jsonParse((await readBounded(path.join(op.dir,'stem-check-diagnostics.json'),64*1024)).toString('utf8'));
      result=rejectedStemCheck(nativeReceipt,upload);
    }
    await checkInput();await verifyExecutable(pin);
    // A read-only command cannot claim or acquire publication ownership.
    for(const name of ['publication.json',CREATE_STAGE_INTENT,CREATE_STAGE_RECEIPT,'recipe-stage','graph-init-input','created-project']){
      let exists=true;try{await fs.lstat(path.join(op.dir,name));}catch(error){if((error as NodeJS.ErrnoException).code==='ENOENT')exists=false;else throw error;}
      assert(!exists,'invalid_stem_preflight','Native check unexpectedly created publication evidence.',422);
    }
    await writeFresh(path.join(op.dir,STEM_CHECK_RECEIPT),JSON.stringify({schema:'bugu.sme.stem-check-receipt/v1',operationId:op.view.id,archiveSha256:upload.sha256,recipeSha256:result.recipeSha256,toolSha256:pin.sha256,result,nativeReceipt})+'\n');
    op.view.stemCheck=result;await persistOperation(op);
    if(result.status==='failed')throw new ApiError(422,'stem_preflight_rejected',result.issue!.message,{stemCheck:result});
    return nativeReceipt;
  }
  async function createCapturedRecipe(op:Operation,recipeFilename:string,name:string,profile:import('./contracts.ts').CreateProfile,checkInput:()=>Promise<void>,expectedSourceBytes?:number,checked?:Record<string,unknown>,bpm?:ConstantTempoBpm){
          await checkInput();await phase(op,profile==='recipe'?'creating':'creating-recipe-stage');const dest=path.join(op.dir,'created-project');
          let project:Project,draft:Draft;
          if(profile==='recipe'){
            // Preserve the legacy native path, receipt and preview behavior.
            await publication(op,'create','created-project');const result=await invoke(op,'author',['--diagnostics-json','create-diagnostics.json','create-scene',`input-recipe/${recipeFilename}`,'--into','created-project'],'create');const receipt=jsonParse(result.stdout);assert(receipt.schema==='bugu.sme.create-scene-result/v1','create_receipt_mismatch','Unexpected project creation receipt.',422);await publication(op,'create','created-project',receipt);await checkInput();project=await registerProject(dest,name);assert(receiptHash(receipt.project_sha256)===project.baseHash,'create_receipt_mismatch','Created project does not match its receipt.',422);draft=await preview(op,project,initialPlan(project));
          }else{
            // Predeclare the FINAL intent before either native publication.
            // Its identity/path never represents the private first publication.
            const stage=createStagePublication(op.view.id,randomUUID());
            await publication(op,'create','created-project',undefined,stage);
            await writeFresh(path.join(op.dir,CREATE_STAGE_INTENT),JSON.stringify(createStageRecord(op.view.id,stage,null))+'\n');
            const staged=path.join(op.dir,'recipe-stage');
            const created=await invoke(op,'author',['--diagnostics-json','create-diagnostics.json','create-scene',`input-recipe/${recipeFilename}`,'--into','recipe-stage'],'create');
            const stageReceipt=jsonParse(created.stdout),stageRecord=createStageRecord(op.view.id,stage,stageReceipt);
            // Raw native logs and the separate immutable observed receipt survive
            // every later validation, policy, initialization and preview failure.
            await writeFresh(path.join(op.dir,CREATE_STAGE_RECEIPT),JSON.stringify(stageRecord)+'\n');
            stage.status=stageRecord.status as 'unknown'|'observed';await publication(op,'create','created-project');
            await checkInput();const stageSeal=await scanTree(staged,INPUT_BYTES);
            const sourceHash=sha256(await readBounded(path.join(staged,'project.toml'),64*1024));
            validateRecipeStageReceipt(stageReceipt,{recipe:sha256(await readBounded(path.join(op.dir,'input-recipe',recipeFilename),64*1024)),project:sourceHash,spec:sha256(await readBounded(path.join(staged,profile==='graph-fixed-meter-v3'?'fixed-meter-author.json':profile==='graph-constant-tempo-v3'?'constant-tempo-author.json':'scene-author-v1.json'),64*1024)),script:sha256(await readBounded(path.join(staged,'scene-script.json'),64*1024)),...(expectedSourceBytes===undefined?{}:{sourceBytes:expectedSourceBytes}),...(bpm===undefined?{}:{bpm}),...(profile==='graph-fixed-meter-v3'?{fixedMeter:true}:{})});
            if(checked)for(const key of ['recipe_sha256','project_sha256','spec_sha256','script_sha256'])assert(receiptHash(stageReceipt[key])===checked[key],'create_receipt_mismatch','Native creation differs from the exact checked input.',422);
            const initInput=path.join(op.dir,'graph-init-input');await captureTree(staged,initInput,INPUT_BYTES);
            const policyText=graphCreatePolicy(profile,bpm),policyHash=sha256(policyText);await writeFresh(path.join(initInput,GRAPH_CREATE_POLICY),policyText);
            const initSeal=await scanTree(initInput,INPUT_BYTES);
            await phase(op,'initializing-graph');
            const initialized=await invoke(op,'projectV3',['--operation','init','--project',initInput,'--policy',GRAPH_CREATE_POLICY,'--output-dir',dest],'graph-init');
            const initReceipt=jsonParse(initialized.stdout);
            if(isV3PublishedReceipt(initReceipt))await publication(op,'create','created-project',initReceipt);
            await checkInput();
            assert((await scanTree(staged,INPUT_BYTES)).hash===stageSeal.hash&&(await scanTree(initInput,INPUT_BYTES)).hash===initSeal.hash,'source_changed','Native initialization changed its protected recipe-stage or input.',409);
            project=await registerProject(dest,name);
            assert(project.planSchema===V3_PLAN&&project.baseHash===sourceHash&&project.policyHash===policyHash,'create_receipt_mismatch','Created graph changed its source or immutable selected profile.',422);
            validateGraphInitReceipt(initReceipt,sourceHash,policyHash,hashString(project.authorityHash));
            project.savedRevision=1;await phase(op,'verifying-created-graph');
            const empty=initialV3Plan(sourceHash,policyHash,hashString(project.authorityHash),1);
            const read=await invoke(op,'projectV3',['--operation','read','--project',dest],'created-read');
            assert(Buffer.byteLength(read.stdout)<=256*1024,'preview_limit','V3 read response is too large.',422);
            const baseline=validateV3Draft(jsonParse(read.stdout),empty,nativeInitPlanHash(sourceHash,policyHash,hashString(project.authorityHash)));
            validateFreshGraphDraft(baseline,profile,sourceHash,policyHash,bpm);await checkCuePolicy(project,baseline);await unchanged(project);
            draft=await preview(op,project,empty,'created-preview');assert(draft.schema===V3_DRAFT,'created_preview_mismatch','Created graph preview changed schema.',422);
            validateFreshGraphDraft(draft,profile,sourceHash,policyHash,bpm);
            assert(JSON.stringify(v3RecoveryBinding(baseline))===JSON.stringify(v3RecoveryBinding(draft)),'created_preview_mismatch','Created graph read and preview disagree.',422);
            await checkInput();assert((await scanTree(staged,INPUT_BYTES)).hash===stageSeal.hash&&(await scanTree(initInput,INPUT_BYTES)).hash===initSeal.hash,'source_changed','Protected creation inputs changed during verification.',409);
          }
          const session:Session={id:randomUUID(),project,revision:1,actions:[],draft,validation:{status:'not_run',revision:1,draftSha256:draft.draft_sha256},artifact:null,operationId:op.view.id};
          op.commit=()=>{if(op.view.publication)op.view.publication.registered=true;projects.set(project.id,project);sessions.set(session.id,session);op.session=session;op.view.sessionId=session.id;op.view.project={id:project.id,name:project.name,derived:true,location:project.location};};
  }
  async function finishLive(op:Operation){
    // HTTP EOF and native closure are not operation completion. Hold the shared
    // owner and the read-side overlay through every final receipt write.
    op.finalizing=true;op.live!.dispose();op.view.finishedAt=new Date().toISOString();op.view.cancellable=false;
    let persistenceFailed=false;
    const failure=()=>{persistenceFailed=true;op.view.receiptStatus='failed';op.view.status='failed';op.view.phase='custody-unknown';if(!op.view.diagnostics.some(d=>d.code==='receipt_persistence_failed'))op.view.diagnostics.push({code:'receipt_persistence_failed',message:'Final Live receipt could not be persisted. Preserve the owned evidence; admission remains locked.'});};
    const cancellation=()=>{if(op.control.cancelRequested&&op.view.status==='succeeded'){op.view.status='cancelled';op.view.phase='cancelled';}};
    cancellation();
    try{await scanTree(workRoot,LIMITS.workBytes,false);}catch{op.view.status='failed';op.view.diagnostics.push({code:'final_work_limit',message:'Final owned-output accounting failed. Preserve all Live evidence.'});failure();}
    if(op.control.custodyUnknown)op.view.phase='custody-unknown';
    // Persist the released session view without exposing that unlock in memory
    // before the exact terminal operation and gate release are confirmed.
    if(op.session){op.view.session=snapshot({...op.session,operationId:op.control.custodyUnknown?op.view.id:null});try{await persistSession({...op.session,operationId:op.control.custodyUnknown?op.view.id:null});}catch{failure();}}
    cancellation();op.view.receiptStatus=persistenceFailed?'failed':'persisted';
    const cancelledBeforeWrite=op.control.cancelRequested;
    try{await persistOperation(op);}catch{failure();}
    // A single monotonic cancellation may arrive during the final write. Rebind
    // that outcome once, rather than allowing it to be overwritten or replayed.
    if(!cancelledBeforeWrite&&op.control.cancelRequested){cancellation();try{await persistOperation(op);}catch{failure();}}
    const blocked=Boolean(op.control.custodyUnknown||persistenceFailed);
    if(blocked){op.view.status='failed';op.view.phase='custody-unknown';op.view.receiptStatus=persistenceFailed?'failed':op.view.receiptStatus;if(op.session)op.view.session=snapshot(op.session);}
    else if(op.session)op.session.operationId=null;
    op.view.cancellable=false;gate.release(op.view.id,blocked);op.finalizing=false;
    // Preparation failures can precede the first stream byte. Never leave the
    // consumed HTTP request hanging after its operation receipt is available.
    const response=op.live!.response;
    if(response&&!response.writableEnded&&!response.destroyed)response.destroy();
  }
  async function complete(op:Operation,work:()=>Promise<void>){
    const checkCancellation=(message:string)=>{if(op.control.cancelRequested)throw new ApiError(409,'cancelled',op.live?'Live cancellation was recorded after native completion.':message);};
    try{await work();checkCancellation('Operation cancelled.');await scanTree(workRoot,LIMITS.workBytes,false);checkCancellation('Operation cancelled before artifact registration.');await op.beforeCommit?.();checkCancellation('Operation cancelled before work started.');op.commit?.();op.view.status='succeeded';op.view.phase='complete';}
    catch(e){op.finalizing=true;const err=e instanceof ApiError?e:new ApiError(500,'operation_failed','Operation failed; original inputs and partial outputs were retained.');op.view.status=err.code==='cancelled'?'cancelled':'failed';op.view.phase=op.view.status;op.view.diagnostics.push({code:err.code,message:err.message,...(err.details===undefined?{}:{details:err.details})});
      if(op.view.publication?.status==='observed')op.view.diagnostics.push({code:'publication_retained',message:op.view.publication.purpose==='private-validation'?'A private validation branch was published and retained, but is not registered or served.':'The CLI published a branch, but subsequent checks did not finish. Its publication receipt and output are retained; this was not rolled back.'});
      if(op.view.publication?.staging){const stage=op.view.publication.staging;op.view.diagnostics.push({code:stage.status==='observed'?'create_stage_retained':'create_stage_unknown',message:stage.status==='observed'?'The private recipe stage was published and retained. Graph creation did not complete; it was not registered or rolled back.':'The private recipe stage publication could not be confirmed. Preserve its intent, raw logs and any output; do not retry this operation in another server instance.',details:{outputRelativePath:stage.outputRelativePath,receiptRelativePath:stage.status==='observed'?stage.receiptRelativePath:stage.intentRelativePath}});}
      if(op.session&&op.view.kind==='validate')op.session.validation={status:err.code==='cancelled'?'cancelled':'failed',revision:op.session.revision,draftSha256:op.session.draft.draft_sha256,operationId:op.view.id};
      await writeReceipt(path.join(op.dir,'quarantine.json'),{schema:API_SCHEMA,operationId:op.view.id,reason:err.code,serveArtifacts:false}).catch(()=>{});
    }finally{
      if(op.live){await finishLive(op);return;}
      op.finalizing=true;op.view.cancellable=false;op.view.finishedAt=new Date().toISOString();if(op.control.custodyUnknown||op.mediaCheckPending){op.view.phase='custody-unknown';op.view.status='failed';}
      let persistenceFailed=false;
      const persistenceError=()=>{persistenceFailed=true;op.view.receiptStatus='failed';if(!op.view.diagnostics.some(d=>d.code==='receipt_persistence_failed'))op.view.diagnostics.push({code:'receipt_persistence_failed',message:'The result is available in this server session, but a final disk receipt could not be confirmed. Keep this session open and inspect the owned output before restarting.'});};
      if(op.session){if(!op.control.custodyUnknown)op.session.operationId=null;op.view.session=snapshot(op.session);try{await persistSession(op.session);}catch{persistenceError();}}
      op.view.receiptStatus=persistenceFailed?'failed':'persisted';
      try{await persistOperation(op);}catch{persistenceError();}
      try{await scanTree(workRoot,LIMITS.workBytes,false);}catch{
        op.view.status='failed';op.view.phase=(op.control.custodyUnknown||op.mediaCheckPending)?'custody-unknown':'failed';op.view.diagnostics.push({code:'final_work_limit',message:'Final owned-output accounting failed after the operation. Outputs remain retained, but no new audio is served.'});
        if(op.session&&op.view.artifact?.id===op.session.artifact?.id){op.session.artifact=null;op.view.session=snapshot(op.session);}delete op.view.artifact;delete op.view.portableExport;delete op.view.runtimeExport;delete op.view.buildQuality;delete op.view.runtimeTimeline;
        try{await persistOperation(op);}catch{persistenceError();}
      }
      if((op.view.kind==='import'||op.view.stemUpload)&&(persistenceFailed||op.view.status!=='succeeded')&&op.session){projects.delete(op.session.project.id);sessions.delete(op.session.id);if(op.view.publication)op.view.publication.registered=false;op.view.status='failed';delete op.view.project;delete op.view.session;try{await persistOperation(op);}catch{persistenceError();}}
      // A media-update success is restart-eligible only after every terminal
      // receipt and final accounting check completed. This last seal prevents
      // an earlier success snapshot surviving a failed rollback from admitting it.
      if((op.view.kind==='media-update'||(op.view.kind==='stinger-attach'||(op.view.kind==='stinger-media-replace'||(op.view.kind==='stinger-checkpoint'||op.view.kind==='stinger-sidechain-attach'))))&&op.view.status==='succeeded'&&!persistenceFailed&&!op.control.custodyUnknown){
        try{
          const usage=await scanTree(workRoot,LIMITS.workBytes,false);assert(usage.bytes+1024<=LIMITS.workBytes,'work_limit','No space remains for the media registration seal.',409);
          const terminal=await readBounded(path.join(op.dir,'operation.json'),128*1024);
          await writeReceipt(path.join(op.dir,(op.view.kind==='stinger-attach'||(op.view.kind==='stinger-media-replace'||(op.view.kind==='stinger-checkpoint'||op.view.kind==='stinger-sidechain-attach')))?`${op.view.kind}-registration.json`:'media-update-registration.json'),{schema:(op.view.kind==='stinger-attach'||(op.view.kind==='stinger-media-replace'||(op.view.kind==='stinger-checkpoint'||op.view.kind==='stinger-sidechain-attach')))?`bugu.sme.web-${op.view.kind}-registration/v1`:'bugu.sme.web-media-registration/v1',operationId:op.view.id,instanceId,terminalReceiptSha256:sha256(terminal)});
        }catch{persistenceError();}
      }
      if(op.view.kind==='authored-init'&&op.view.status==='succeeded'&&!persistenceFailed&&!op.control.custodyUnknown){
        try{const terminal=await readBounded(path.join(op.dir,'operation.json'),128*1024);await writeReceipt(path.join(op.dir,'authored-init-registration.json'),{schema:'bugu.sme.web-authored-init-registration/v1',operationId:op.view.id,instanceId,terminalReceiptSha256:sha256(terminal)});}catch{persistenceError();}
      }
      if(((op.view.kind==='stinger-attach'||(op.view.kind==='stinger-media-replace'||(op.view.kind==='stinger-checkpoint'||op.view.kind==='stinger-sidechain-attach')))||op.view.kind==='authored-init'||op.view.kind==='checkpoint'||op.view.kind==='media-update')&&(persistenceFailed||op.view.status!=='succeeded'||op.control.custodyUnknown)){
        op.rollbackCheckpoint?.();if(op.view.publication)op.view.publication.registered=false;delete op.view.project;op.view.status='failed';op.view.phase=(op.control.custodyUnknown||op.mediaCheckPending)?'custody-unknown':'failed';
        if(op.session){op.view.session=snapshot(op.session);try{await persistSession(op.session);}catch{persistenceError();}}
        try{await persistOperation(op);}catch{persistenceError();}
      }
      if(persistenceFailed&&op.view.kind==='export'){op.view.status='failed';delete op.view.portableExport;}
      if(op.view.kind==='inspect-runtime'&&(persistenceFailed||op.view.status!=='succeeded'||op.control.custodyUnknown)){delete op.view.runtimeTimeline;delete op.checkTimelineRead;if(persistenceFailed||op.control.custodyUnknown)op.view.status='failed';try{await persistOperation(op);}catch{persistenceError();op.view.status='failed';}}
      if(op.view.kind==='inspect-build'&&(persistenceFailed||op.view.status!=='succeeded'||op.control.custodyUnknown)){delete op.view.buildQuality;delete op.checkQualityRead;if(persistenceFailed||op.control.custodyUnknown)op.view.status='failed';try{await persistOperation(op);}catch{persistenceError();op.view.status='failed';}}
      if(op.view.kind==='runtime-export'&&(persistenceFailed||op.view.status!=='succeeded'||op.control.custodyUnknown)){if(op.view.runtimeExport)runtimeExports.delete(op.view.runtimeExport.id);delete op.view.runtimeExport;if(persistenceFailed||op.control.custodyUnknown)op.view.status='failed';try{await persistOperation(op);}catch{persistenceError();op.view.status='failed';}}
      if((op.view.kind==='prepare-wav'||op.view.kind==='restore-preparation')&&(persistenceFailed||op.view.status!=='succeeded'||op.control.custodyUnknown)){
        if(op.view.wavPreparation)preparations.delete(op.view.wavPreparation.id);delete op.view.wavPreparation;op.view.status='failed';op.view.phase=(op.control.custodyUnknown||op.mediaCheckPending)?'custody-unknown':'failed';
        try{await persistOperation(op);}catch{persistenceError();}
      }
      if(op.view.kind==='draft-audition'&&(persistenceFailed||op.view.status!=='succeeded'||op.control.custodyUnknown)){
        const artifactId=op.view.artifact?.id;if(artifactId)artifacts.delete(artifactId);
        if(op.session&&artifactId===op.session.artifact?.id)op.session.artifact=null;
        delete op.view.artifact;if(op.view.status==='succeeded')op.view.status='failed';
        op.view.phase=op.control.custodyUnknown?'custody-unknown':op.view.status;
        if(op.session){op.view.session=snapshot(op.session);try{await persistSession(op.session);}catch{persistenceError();}}
        try{await persistOperation(op);}catch{persistenceError();}
      }
      // An unconfirmed draft receipt cannot admit a fresh audition over an
      // uncertain result. Preserve all evidence; restart recovery stays blocked.
      gate.release(op.view.id,op.control.custodyUnknown||op.mediaCheckPending||((op.view.kind==='draft-audition'||((op.view.kind==='stinger-attach'||(op.view.kind==='stinger-media-replace'||(op.view.kind==='stinger-checkpoint'||op.view.kind==='stinger-sidechain-attach')))||op.view.kind==='authored-init'||op.view.kind==='checkpoint'||op.view.kind==='media-update'))&&persistenceFailed)||(((op.view.kind==='stinger-attach'||(op.view.kind==='stinger-media-replace'||(op.view.kind==='stinger-checkpoint'||op.view.kind==='stinger-sidechain-attach')))||op.view.kind==='authored-init'||op.view.kind==='checkpoint'||op.view.kind==='media-update')&&op.view.publication!==undefined&&op.view.status!=='succeeded'));op.finalizing=false;
    }
  }
  async function submit(kind:OperationKind,body:Record<string,unknown>,route:string,s:Session|undefined,work:(op:Operation)=>Promise<void>,reservation=RESERVATION[kind],initialize?:(op:Operation)=>void):Promise<string>{
    const requestId=identity(body.requestId);const fingerprint=sha256(JSON.stringify({route,body}));const previous=gate.existing(requestId,fingerprint);if(previous)return previous;
    assert(!preparationDownloadReading&&!draftDownloadReading,'download_busy','Wait until the active audio download has closed.',409);
    assert(!uploadReading,'upload_busy','Another portable upload is being read.',409);
    assert(!closing,'server_closing','The server is shutting down.',503);
    const id=randomUUID(),dir=path.join(workRoot,'operations',id);
    gate.reserve({requestId,fingerprint,operationId:id,...(s?{expectedRevision:body.expectedRevision,actualRevision:s.revision}:{})});waveformAbort?.abort();
    // Install receipt in this synchronous turn. No await separates admission and visibility.
    const op:Operation={view:{id,kind,status:'running',phase:'admitting',receiptStatus:'pending',cancellable:isCancellableOperationKind(kind),cancelRequested:false,sessionId:s?.id||null,startedAt:new Date().toISOString(),finishedAt:null,diagnostics:[]},dir,control:{cancelRequested:false,logBytes:0},session:s};
    initialize?.(op);
    // Initialize before returning 202; cancellation can already see this owner,
    // but every receipt write waits for its real directory and is serialized.
    op.receipt=new OperationReceipt(fs.mkdir(dir,{mode:0o700}),path.join(dir,'operation.json'));
    operations.set(id,op);if(s)s.operationId=id;
    void complete(op,async()=>{await op.receipt!.ready;const usage=await scanTree(workRoot,LIMITS.workBytes,false);assert(usage.bytes+reservation<=LIMITS.workBytes,'work_limit','Not enough space remains in this bounded working directory. Preserve it and restart with a fresh one.',409);await persistOperation(op);if(s)await persistSession(s);requireOperationNotCancelled(op.control);await work(op);});return id;
  }

  function operationView(op:Operation):OperationSnapshot{const projected=op.live?{...op.view,admission:{activeOperationId:gate.active,poisoned:gate.poisoned}}:op.view;if(op.finalizing){const {wavPreparation,buildQuality,runtimeTimeline,...view}=projected;if((op.view.kind==='stinger-attach'||(op.view.kind==='stinger-media-replace'||(op.view.kind==='stinger-checkpoint'||op.view.kind==='stinger-sidechain-attach')))&&op.heldSnapshot){delete view.project;view.session={...op.heldSnapshot,locked:true,operationId:op.view.id};}return {...view,status:'running',phase:'saving-receipt',cancellable:Boolean(op.live)};}return projected;}
  function getSession(id:string):Session { const s=sessions.get(id);assert(s,'not_found','Unknown session.',404);return s; }
  async function renderConstantTempoStinger(op:Operation,s:Session,project:Project,draft:DraftV3,trigger:number,check:()=>Promise<void>){
    assert(constantTempoStingerPins()&&supportsConstantTempoStingerEdit(draft)&&!draft.dirty,'overlay_tool_unavailable','Explicit versioned saved source and three pins required.',409);
    await check();await checkCuePolicy(project,draft);await phase(op,'building');
    const captured=path.join(op.dir,'input-project'),bundle=path.join(op.dir,'bundle'),render=path.join(op.dir,'render');await captureTree(project.path,captured,INPUT_BYTES);
    const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash,definition=parseOverlayDefinition(draft.stinger_overlay!.definition),projectBytes=await readBounded(path.join(captured,'project.toml'),128*1024),audio=await readBounded(path.join(captured,definition.source_path),96044);
    const savedPlan=initialV3Plan(project.baseHash,hashString(project.policyHash),hashString(project.authorityHash),draft.saved_revision),planText=JSON.stringify(savedPlan)+'\n',planPath=path.join(op.dir,'saved-build-plan.json');await writeFresh(planPath,planText);
    const checkInputs=async()=>{await check();await unchanged(project);assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&sha256(await readBounded(planPath,16*1024))===sha256(planText),'overlay_binding_mismatch','Captured versioned build input changed.',409);};
    const built=await invoke(op,'constantTempoStingerPublisherV1',['--project',captured,'--policy','author-spec.json','--trigger-at-frame',String(trigger),'--output-dir',bundle],'build-constant-tempo-stinger-v1');await checkInputs();
    exactInventory(await fs.readdir(bundle),[...OUTER_FILES,'scene']);exactInventory(await fs.readdir(path.join(bundle,'scene')),SCENE_FILES);
    const outer={} as OuterFiles,scene={} as SceneFiles;for(const name of OUTER_FILES)outer[name]=await readBounded(path.join(bundle,name),128*1024);for(const name of SCENE_FILES)scene[name]=await readBounded(path.join(bundle,'scene',name),name==='bank.smebank'?16*1024*1024:64*1024);
    const facts=validateConstantTempoStingerBundle(jsonParse(built.stdout),draft,outer,scene,trigger,projectBytes,audio),bundleSeal=(await scanTree(bundle,INPUT_BYTES)).hash;
    await phase(op,'rendering');await invoke(op,'constantTempoStingerRuntimeV1',['--bundle',bundle,'--output-dir',render],'runtime-constant-tempo-stinger-v1');await checkInputs();await phase(op,'checking-artifacts');
    assert((await scanTree(bundle,INPUT_BYTES)).hash===bundleSeal,'overlay_binding_mismatch','Published versioned bundle changed during rendering.',422);exactInventory(await fs.readdir(render),RENDER_FILES);
    const rendered:Record<string,Buffer>={};for(const name of RENDER_FILES)rendered[name]=await readBounded(path.join(render,name),name==='output.wav'?LIMITS.wavBytes:name==='report.json'?1024*1024:128*1024);
    validateConstantTempoStingerArtifacts(rendered,outer,scene);const wav=rendered['output.wav'],overlay=validateConstantTempoStingerRuntime(jsonParse(rendered['report.json'].toString('utf8')),draft,facts,wav),renderSeal=(await scanTree(render,8*1024*1024)).hash;
    const artifact:Artifact={id:randomUUID(),url:'',sha256:sha256(wav),bytes:wav.length,revision:s.revision,mediaType:'audio/wav',overlay,constantTempoStinger:{schema:'bugu.sme.constant-tempo-stinger-artifact/v1',bpm:draft.constant_tempo!.bpm}};artifact.url=`/api/artifacts/${artifact.id}`;
    const evidence:ConstantTempoStingerRuntimeEvidence={outputPath:render,outputSha256:renderSeal,triggerAtFrame:trigger,constantTempoStingerProjectV1Sha256:config.executables.constantTempoStingerProjectV1!.sha256,constantTempoStingerPublisherV1Sha256:config.executables.constantTempoStingerPublisherV1!.sha256,constantTempoStingerRuntimeV1Sha256:config.executables.constantTempoStingerRuntimeV1!.sha256,projectV3Sha256:config.executables.constantTempoStingerProjectV1!.sha256,runtimeV3Sha256:config.executables.constantTempoStingerRuntimeV1!.sha256,bundlePath:bundle,bundleSha256:bundleSeal,draft:structuredClone(draft),inputPath:captured,inputSha256:capturedSeal,planPath,planSha256:sha256(planText),receiptPath:path.join(op.dir,'build-constant-tempo-stinger-v1.stdout.log'),receiptSha256:sha256(built.stdout),reportPath:path.join(render,'report.json'),reportSha256:sha256(rendered['report.json']),wavPath:path.join(render,'output.wav')};
    const checkCustody=async()=>{await checkInputs();assert((await scanTree(bundle,INPUT_BYTES)).hash===bundleSeal&&(await scanTree(render,8*1024*1024)).hash===renderSeal,'overlay_binding_mismatch','Versioned render custody changed.',409);};
    return {artifact,evidence,checkCustody};
  }
  function bootstrap():Bootstrap{return {schema:API_SCHEMA,projects:[...projects.values()].filter(p=>![...operations.values()].some(op=>op.finalizing&&(op.view.kind==='authored-init'||op.view.kind==='stinger-attach'||(op.view.kind==='stinger-media-replace'||(op.view.kind==='stinger-checkpoint'||op.view.kind==='stinger-sidechain-attach')))&&op.view.project?.id===p.id)).map(({id,name,derived,location})=>({id,name,derived,...(location?{location}:{})})),recipes:[...recipes.values()].map(({id,name})=>({id,name})),capabilities:{authoredTimingInitV1:Boolean(config.executables.authoredSceneProjectV1),authoredTimingEditV1:Boolean(config.executables.authoredSceneProjectV1),authoredTimingRuntimeExportV1:Boolean(config.executables.authoredSceneProjectV1&&config.executables.authoredScenePublisherV1&&config.executables.authoredSceneRuntimeV1),authoredTimingBuildV1:Boolean(config.executables.authoredSceneProjectV1&&config.executables.authoredScenePublisherV1&&config.executables.authoredSceneRuntimeV1),constantTempoStingerSidechainEditV1:Boolean(config.executables.constantTempoStingerSidechainProjectV1),constantTempoStingerSidechainAttachV1:Boolean(config.executables.constantTempoStingerSidechainProjectV1&&config.executables.constantTempoStingerSidechainAttachV1&&config.executables.constantTempoStingerProjectV1),constantTempoStingerSidechainBuildV1:Boolean(config.executables.constantTempoStingerSidechainProjectV1&&config.executables.constantTempoStingerSidechainPublisherV1&&config.executables.constantTempoStingerSidechainRuntimeV1),constantTempoStingerCheckpointV1:Boolean(config.executables.constantTempoStingerCheckpointV1&&config.executables.constantTempoStingerProjectV1),constantTempoStingerMediaReplaceV1:Boolean(config.executables.constantTempoStingerMediaReplaceV1&&config.executables.constantTempoStingerProjectV1),graphEdgeLiveV1:Boolean(config.executables.graphEdgeLiveV1),fixedMeterEditV1:Boolean(config.executables.projectV3),fixedMeterBuildV1:Boolean(config.executables.projectV3&&config.executables.runtimeV3),fixedMeterCreateV1:Boolean(config.executables.projectV3&&config.executables.stemCheckV1),fixedMeterPreflightV1:Boolean(config.executables.stemCheckV1),constantTempoStingerMediaCatalogV1:Boolean(config.executables.constantTempoStingerProjectV1),constantTempoStingerSourceAuditionV1:Boolean(config.executables.constantTempoStingerProjectV1),constantTempoStingerAttachV1:Boolean(config.executables.constantTempoStingerAttachV1&&config.executables.projectV3&&config.executables.constantTempoStingerProjectV1),constantTempoStingerEditV1:Boolean(config.executables.constantTempoStingerProjectV1),constantTempoStingerBuildV1:constantTempoStingerPins(),constantTempoStingerDraftAuditionV1:constantTempoStingerPins(),constantTempoStingerRuntimeExportV1:constantTempoStingerPins(),constantTempoStingerPortableV1:constantTempoStingerPins(),runtimeTimelineV1:Boolean(config.executables.projectV3&&config.executables.runtimeV3),buildQualityV1:Boolean(config.executables.author&&config.executables.projectV3&&config.executables.runtimeV3),runtimeBundleExportV3:Boolean(config.executables.projectV3&&config.executables.runtimeV3),sourceAuditionV1:Boolean(config.executables.projectV3),mediaCatalogV3:Boolean(config.executables.projectV3),mediaUpdateV3:Boolean(config.executables.mediaUpdateV3&&config.executables.projectV3),graphCheckpointV3:Boolean(config.executables.checkpointV3&&config.executables.projectV3),draftAuditionV3:Boolean(config.executables.projectV3&&config.executables.runtimeV3),wavPreparationV1:Boolean(config.executables.prepareWavV1),stemProjectPreflightV1:Boolean(config.executables.stemCheckV1),stemProjectCreateV3:Boolean(config.executables.projectV3&&config.executables.stemCheckV1),portableProjectImportV3:Boolean(config.executables.projectV3&&config.executables.runtimeV3),portableProjectExportV3:Boolean(config.executables.projectV3&&config.executables.runtimeV3),graphRouteBuildV3:Boolean(config.executables.projectV3&&config.executables.runtimeV3),graphCreateV3:Boolean(config.executables.projectV3),fixedSidechainBuildV1:Boolean(config.executables.projectV3&&config.executables.sidechainPublisherV1&&config.executables.sidechainRuntimeV1),stingerOverlayEditV1:Boolean(config.executables.projectV3),stingerOverlayBuildV1:Boolean(config.executables.projectV3&&config.executables.stingerPublisherV1&&config.executables.stingerRuntimeV1),exitCueTimingV3:true,sourceWaveform:true,initialLive:Boolean(config.executables.initialLive),explicitGraphV3:Boolean(config.executables.projectV3),graphBuildV3:Boolean(config.executables.projectV3&&config.executables.runtimeV3),fixedProfile:true,variableTracksV2:true,swapAcrossScenes:true,undoRedo:true,saveAs:true,buildSavedOnly:true,maxActions:LIMITS.planActions-1,maxGenerations:LIMITS.generations,cancelValidateBuild:true,readonlyOriginals:true,trustedCooperatingWriters:true},limits:LIMITS};}
  function headers(res:http.ServerResponse){res.setHeader('Cache-Control','no-store');res.setHeader('X-Content-Type-Options','nosniff');res.setHeader('Referrer-Policy','no-referrer');res.setHeader('X-Frame-Options','DENY');res.setHeader('Cross-Origin-Resource-Policy','same-origin');res.setHeader('Content-Security-Policy',"default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; media-src 'self' blob:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'");}
  function send(res:http.ServerResponse,status:number,value:unknown){const data=JSON.stringify(value);res.writeHead(status,{'Content-Type':'application/json; charset=utf-8','Content-Length':Buffer.byteLength(data)});res.end(data);}
  const server=http.createServer({maxHeaderSize:8192,requestTimeout:10_000,headersTimeout:5_000,keepAliveTimeout:5_000},(req,res)=>{
    headers(res);void (async()=>{
      const {url,api}=validateRequest(req,{host,origin,token});
      if(!api){assert(req.method==='GET','method_not_allowed','Static assets are read-only.',405);const file=STATIC_FILES[url];assert(file,'not_found','Unknown asset.',404);const data=await readBounded(path.join(STATIC_ROOT,file.name),1024*1024);res.writeHead(200,{'Content-Type':file.type,'Content-Length':data.length});res.end(data);return;}
      if(req.method==='GET'&&url==='/api/bootstrap'){send(res,200,bootstrap());return;}
      if(req.method==='GET'&&url==='/api/recovery'){send(res,200,{...recoverySnapshot([...sessions.values()].map(readableSnapshot),[...operations.values()].map(operationView),instanceId),...(diskRecovery?{diskRecovery}:{})});return;}
      let match:RegExpMatchArray|null;
      if(req.method==='GET'&&(match=url.match(/^\/api\/projects\/([A-Za-z0-9_-]+)\/authored-init-source$/))){
        let count=0;for(let i=0;i<req.rawHeaders.length;i+=2)if(req.rawHeaders[i].toLowerCase()==='x-bugu-authored-policy-path')count++;assert(count===1,'invalid_authored_policy_path','Supply one explicit policy selection.');
        const header=req.headers['x-bugu-authored-policy-path'];assert(typeof header==='string'&&header.length<=1024,'invalid_authored_policy_path','Invalid policy selection.');let selected:string;try{selected=decodeURIComponent(header);}catch{throw new ApiError(400,'invalid_authored_policy_path','Invalid encoded policy selection.');}const policyPath=authoredPolicyPath(selected);assert(encodeURIComponent(policyPath)===header,'invalid_authored_policy_path','Noncanonical encoded policy selection.');
        const project=projects.get(identity(match[1]));assert(project,'not_found','Unknown registered project.',404);assert(config.executables.authoredSceneProjectV1,'authored_tool_unavailable','Register the authored author pin.',409);
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading&&!waveformAbort,'authored_source_busy','Wait until active work closes.',409);draftDownloadReading=true;
        try{await unchanged(project);for(const n of ['author-spec.json','source-provenance-v3.json','.sme-v3-history']){let absent=false;try{await fs.lstat(path.join(project.path,n));}catch(e){if((e as NodeJS.ErrnoException).code==='ENOENT')absent=true;else throw e;}assert(absent,'authored_init_existing_authority','Select registered raw source without author history.',409);}const policy=await readBounded(path.join(project.path,policyPath),16*1024);parseAuthoredScenePolicy(policy.toString('utf8'));const source=await readBounded(path.join(project.path,'project.toml'),128*1024);await unchanged(project);assert(sha256(source)===project.baseHash,'source_changed','Registered source changed.',409);send(res,200,{schema:'bugu.sme.authored-init-source/v1',instanceId,projectId:project.id,policyPath,projectSha256:sha256(source),policySha256:sha256(policy)});}finally{draftDownloadReading=false;}return;
      }
      if(req.method==='GET'&&(match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})$/))){send(res,200,readableSnapshot(getSession(match[1])));return;}
      if(req.method==='GET'&&(match=url.match(/^\/api\/operations\/([a-f0-9-]{36})$/))){const op=operations.get(match[1]);assert(op,'not_found','Unknown operation.',404);
        if(op.view.runtimeTimeline&&!op.finalizing){
          let held=false;
          try{assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading&&!waveformAbort,'runtime_timeline_busy','Wait until active work and heavyweight reads close.',409);draftDownloadReading=true;held=true;assert(op.checkTimelineRead,'runtime_timeline_unavailable','Runtime inspection custody is unavailable.',409);await op.checkTimelineRead();}
          catch{const {runtimeTimeline,...view}=operationView(op);send(res,200,{...view,diagnostics:[...view.diagnostics,{code:'runtime_timeline_unavailable',message:'The historical inspection is retained, but its timeline is not currently verified. Inspect the current saved Build again.'}]});return;}
          finally{if(held)draftDownloadReading=false;}
        }
        if(op.view.buildQuality&&!op.finalizing){
          let held=false;
          try{assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading&&!waveformAbort,'quality_busy','Wait until active work and heavyweight reads close.',409);draftDownloadReading=true;held=true;assert(op.checkQualityRead,'quality_unavailable','Inspection custody is unavailable.',409);await op.checkQualityRead();}
          catch(e){const {buildQuality,...view}=operationView(op);send(res,200,{...view,diagnostics:[...view.diagnostics,{code:'build_quality_unavailable',message:'The historical inspection is retained, but its report is not currently verified. Inspect the current saved Build again.'}]});return;}
          finally{if(held)draftDownloadReading=false;}
        }
        send(res,200,operationView(op));return;}
      if(req.method==='GET'&&(match=url.match(/^\/api\/operations\/([a-f0-9-]{36})\/graph-live-stream$/))){
        const op=operations.get(match[1]);assert(op?.live&&op.view.graphLive&&op.view.kind==='graph-edge-live','not_found','Unknown graph-edge Live admission.',404);
        assert(op.live.consumedAt===null,'live_already_consumed','The stream is single-consumption.',409);
        assert(!closing&&!op.finalizing&&op.view.status==='running'&&!op.control.cancelRequested&&gate.active===op.view.id&&!gate.poisoned&&op.view.graphLive.instanceId===instanceId,'live_admission_closed','This graph Live admission is no longer consumable.',409);
        op.live.claim(res);op.view.graphLive.consumedAt=op.live.consumedAt;return;
      }
      if(req.method==='GET'&&(match=url.match(/^\/api\/operations\/([a-f0-9-]{36})\/graph-edge-live-command$/))){const op=operations.get(match[1]);assert(op?.view.graphLive,'not_found','Unknown graph Live operation.',404);send(res,200,op.view.graphLive.command);return;}
      if(req.method==='GET'&&(match=url.match(/^\/api\/operations\/([a-f0-9-]{36})\/live-stream$/))){
        // Browsers omit Origin on a same-origin GET. validateRequest already
        // enforces Host/token, checks Origin when present and rejects cross-site.
        const op=operations.get(match[1]);assert(op?.live&&op.view.live,'not_found','Unknown Live admission.',404);
        assert(op.live.consumedAt===null,'live_already_consumed','This Live stream was already consumed. Recheck its operation receipt; do not replay it.',409);
        assert(!closing&&!op.finalizing&&op.view.status==='running'&&!op.control.cancelRequested&&gate.active===op.view.id&&!gate.poisoned&&op.view.live.instanceId===instanceId,'live_admission_closed','This Live admission is no longer consumable.',409);
        op.live.claim(res);op.view.live.consumedAt=op.live.consumedAt;return;
      }

      if(req.method==='GET'&&(match=url.match(/^\/api\/audio\/preparations\/([a-f0-9-]{36})\/(original|derived|manifest|package)$/))){
        const entry=preparations.get(match[1]),kind=match[2] as 'original'|'derived'|'manifest'|'package';assert(entry,'not_found','Unknown completed WAV preparation.',404);
        assert(!closing&&!preparationDownloadReading&&!draftDownloadReading&&!uploadReading&&!waveformAbort&&!gate.active&&!gate.poisoned,'download_busy','Wait until the active operation, upload or preparation download has closed.',409);preparationDownloadReading=true;
        try{
        const op=operations.get(entry.operationId);const check=async()=>{
          assert(!res.destroyed,'download_closed','Preparation download connection closed.',409);
          assert(op&&!op.finalizing&&!gate.active&&!gate.poisoned&&op.view.status==='succeeded'&&op.view.receiptStatus==='persisted'&&!op.control.custodyUnknown&&isDeepStrictEqual(op.view.wavPreparation,entry.view),'preparation_unavailable','Preparation downloads require a persisted successful operation and clear custody.',409);
          assert((await readBounded(path.join(op.dir,'operation.json'),128*1024)).equals(Buffer.from(JSON.stringify(op.view,null,2)+'\n')),'preparation_changed','Persisted preparation operation changed.',409);
          if(entry.catalog)await verifyCatalog(entry.catalog);
          if(entry.restoreReceiptSha256)assert(sha256(await readBounded(path.join(op.dir,'preparation-restore-receipt.json'),16*1024))===entry.restoreReceiptSha256&&sha256(await readBounded(path.join(op.dir,'restore-verify-result.json'),16*1024))===entry.restoreVerifySha256,'preparation_changed','Restore receipt or native verification evidence changed.',409);
          await verifyPreparationEvidence(entry.evidence.root,entry.evidence);
        };
        await check();const item=entry.view.downloads[kind],relative={original:'inputs/original.wav',derived:'prepared/prepared.wav',manifest:'prepared/manifest.json',package:'preparation.zip'}[kind];
        const data=await readBounded(path.join(entry.evidence.root,relative),kind==='package'?WAV_PREPARATION_LIMITS.zipBytes:kind==='original'?WAV_PREPARATION_LIMITS.originalBytes:kind==='derived'?WAV_PREPARATION_LIMITS.preparedBytes:WAV_PREPARATION_LIMITS.jsonBytes);
        assert(data.length===item.bytes&&sha256(data)===item.sha256,'preparation_changed','Preparation download changed.',409);await check();
        res.writeHead(200,{'Content-Type':item.mediaType,'Content-Length':data.length,'Content-Disposition':`attachment; filename="${item.filename}"`,'ETag':`"${item.sha256}"`});await new Promise<void>(resolve=>{if(res.destroyed){resolve();return;}const done=()=>{clearTimeout(timer);res.off('close',done);res.off('error',done);resolve();};const timer=setTimeout(()=>{res.destroy();done();},30_000);res.once('close',done);res.once('error',done);res.end(data,done);});return;
        }finally{preparationDownloadReading=false;}
      }
      if(req.method==='GET'&&(match=url.match(/^\/api\/runtime-exports\/([a-f0-9-]{36})$/))){
        const e=runtimeExports.get(match[1]);assert(e,'not_found','Unknown runtime export.',404);
        assert(!closing&&!preparationDownloadReading&&!draftDownloadReading&&!uploadReading&&!waveformAbort&&!gate.active&&!gate.poisoned,'download_busy','Wait until the active operation or heavyweight read has closed.',409);draftDownloadReading=true;
        try{
          const s=getSession(e.sessionId),op=operations.get(e.operationId),a=e.artifact;
          const check=()=>assert(!res.destroyed&&!closing&&!gate.active&&!gate.poisoned,'download_closed','Runtime package download was interrupted.',409);
          const verify=async()=>{check();assert(op&&!op.finalizing,'stale_export','Runtime export finalization is incomplete.',409);if(e.view.schema===AUTHORED_RUNTIME_SCHEMA)assertCurrentAuthoredRuntimeExport(e.view,snapshot(s),op.view);else if(e.view.schema==='bugu.sme.constant-tempo-stinger-runtime-export/v1')assertCurrentConstantTempoStingerRuntimeExport(e.view,snapshot(s),op.view);else assertCurrentRuntimeExport(e.view,snapshot(s),op.view);runtimeBinding(snapshot(s),a.view,operations.get(a.operationId)?.view,{expectedRevision:e.view.revision,artifactId:e.view.artifactId,expectedSourceSha256:e.view.sourceSha256,expectedPolicySha256:s.draft.schema===V3_DRAFT?s.draft.policy_sha256:''});
            assert((await readBounded(path.join(op.dir,'operation.json'),256*1024)).equals(Buffer.from(JSON.stringify(op.view,null,2)+'\n')),'export_changed','Persisted runtime export receipt changed.',409);await unchanged(s.project);await runtimeBuildUnchanged(a,check);check();};
          await verify();const data=await readBounded(e.path,RUNTIME_EXPORT_LIMITS.zipBytes);assert(data.length===e.view.bytes&&sha256(data)===e.view.sha256,'export_changed','Runtime ZIP integrity check failed.',409);await verify();
          res.writeHead(200,{'Content-Type':'application/zip','Content-Length':data.length,'Content-Disposition':`attachment; filename="${e.view.filename}"`,'ETag':`"${e.view.sha256}"`});
          await new Promise<void>(resolve=>{if(res.destroyed){resolve();return;}const done=()=>{clearTimeout(timer);res.off('close',done);res.off('error',done);resolve();};const timer=setTimeout(()=>{res.destroy();done();},30_000);res.once('close',done);res.once('error',done);res.end(data,done);});return;
        }finally{draftDownloadReading=false;}
      }
      if(req.method==='GET'&&(match=url.match(/^\/api\/exports\/([a-f0-9-]{36})$/))){
        assert(!draftDownloadReading,'download_busy','Wait for the current draft audio download to close.',409);
        const e=exports.get(match[1]);assert(e,'not_found','Unknown portable export.',404);const session=getSession(e.sessionId),op=operations.get(e.operationId);
        const verify=()=>{assert(op&&!op.finalizing&&!gate.active&&!gate.poisoned,'operation_busy','Wait for the final receipt before downloading.',409);if(isTempoStinger(session.draft))assertCurrentConstantTempoStingerExport(e.view,snapshot(session),op.view);else assertCurrentExport(e.view,snapshot(session),op.view);};
        verify();await unchanged(session.project);const audio=artifacts.get(e.view.artifactId);assert(audio,'stale_export','Matching audio is unavailable.',409);if(isTempoStinger(session.draft))await runtimeBuildUnchanged(audio,verify);const wav=await readBounded(audio.path,LIMITS.wavBytes);assert(wav.length===audio.view.bytes&&sha256(wav)===audio.view.sha256,'artifact_changed','Matching audio changed after export.',409);const data=await readBounded(e.path,EXPORT_LIMITS.zipBytes);assert(data.length===e.view.bytes&&sha256(data)===e.view.sha256,'export_changed','Portable ZIP integrity check failed.',409);await unchanged(session.project);if(isTempoStinger(session.draft))await runtimeBuildUnchanged(audio,verify);verify();
        res.writeHead(200,{'Content-Type':'application/zip','Content-Length':data.length,'Content-Disposition':`attachment; filename="${e.view.filename}"`,'ETag':`"${e.view.sha256}"`});res.end(data);return;
      }
      if(req.method==='GET'&&(match=url.match(/^\/api\/artifacts\/([a-f0-9-]{36})$/))){
        const a=artifacts.get(match[1]);assert(a,'not_found','Unknown completed artifact.',404);const s=getSession(a.sessionId),op=operations.get(a.operationId);
        const draftDownload=a.view.draftAudition!==undefined||op?.view.kind==='draft-audition',protectedDownload=draftDownload||a.view.constantTempoStinger!==undefined||a.view.authoredTiming!==undefined;
        assert(!draftDownloadReading,'download_busy','Wait for the current draft audio download to close.',409);
        if(protectedDownload){assert(!closing&&!preparationDownloadReading&&!uploadReading&&!waveformAbort&&!gate.active&&!gate.poisoned,'download_busy','Wait until the active operation or heavyweight read has closed.',409);draftDownloadReading=true;}
        try{
        const checkConnection=()=>{if(protectedDownload)assert(!res.destroyed,'download_closed','Draft audio download connection closed.',409);};
        const verify=async()=>{
          checkConnection();
          if(a.view.authoredTiming){assert(op&&!op.finalizing&&!gate.poisoned&&op.view.status==='succeeded'&&op.view.receiptStatus==='persisted'&&a.checkSavedCustody&&a.view.revision===s.revision&&s.artifact?.id===a.view.id,'stale_artifact','Saved authored Build custody is unconfirmed.',409);assert(op.view.kind==='build'&&op.view.sessionId===s.id&&isDeepStrictEqual(op.view.artifact,a.view)&&isDeepStrictEqual(s.artifact,a.view),'stale_artifact','Saved authored artifact registration changed.',409);assert((await readBounded(path.join(op.dir,'operation.json'),256*1024)).equals(Buffer.from(JSON.stringify(op.view,null,2)+'\n')),'stale_artifact','Saved authored terminal receipt changed.',409);await unchanged(s.project);await a.checkSavedCustody();}
          if(draftDownload){
            assert(op&&!op.finalizing&&!gate.poisoned&&a.checkDraftCustody,'stale_artifact','Draft audition finalization or custody is unconfirmed.',409);
            const plan=planFor(s);assert(plan.schema===V3_PLAN,'stale_artifact','Draft audio requires its current V3 plan.',409);
            if(a.view.constantTempoStingerDraft)assertCurrentConstantTempoStingerDraft(a.view,snapshot(s),op.view,plan);else assertCurrentDraftArtifact(a.view,snapshot(s),op.view,plan);
            const receipt=await readBounded(path.join(op.dir,'operation.json'),256*1024);
            checkConnection();assert(receipt.equals(Buffer.from(JSON.stringify(op.view,null,2)+'\n')),'stale_artifact','The persisted draft audition receipt changed or is incomplete.',409);
            await unchanged(s.project);checkConnection();await a.checkDraftCustody();checkConnection();
            if(a.view.constantTempoStingerDraft)assertCurrentConstantTempoStingerDraft(a.view,snapshot(s),op.view,planFor(s) as typeof plan);else assertCurrentDraftArtifact(a.view,snapshot(s),op.view,planFor(s) as typeof plan);
          }else if(a.view.constantTempoStinger){
            assert(op&&!op.finalizing&&!gate.poisoned,'stale_artifact','Saved Build finalization is unconfirmed.',409);const current=snapshot(s);runtimeBinding(current,a.view,op.view,{expectedRevision:s.revision,artifactId:a.view.id,expectedSourceSha256:current.draft.draft_sha256,expectedPolicySha256:current.draft.schema===V3_DRAFT?current.draft.policy_sha256:undefined});await unchanged(s.project);await runtimeBuildUnchanged(a,checkConnection);
          }else assertCurrentArtifact(a.view,snapshot(s),op?.view);
        };
        await verify();const data=await readBounded(a.path,LIMITS.wavBytes);assert(data.length===a.view.bytes&&sha256(data)===a.view.sha256,'artifact_changed','Artifact integrity check failed.',409);await verify();
        checkConnection();res.writeHead(200,{'Content-Type':'audio/wav','Content-Length':data.length,'ETag':`"${a.view.sha256}"`});
        if(protectedDownload)await new Promise<void>(resolve=>{
          if(res.destroyed){resolve();return;}
          const done=()=>{clearTimeout(timer);res.off('finish',done);res.off('close',done);res.off('error',done);resolve();};
          const timer=setTimeout(()=>{res.destroy();done();},30_000);res.once('finish',done);res.once('close',done);res.once('error',done);res.end(data);
        });else res.end(data);return;
        }finally{if(protectedDownload)draftDownloadReading=false;}
      }
      if(req.method==='POST'){const authoredRoute=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/([^/]+)$/);if(authoredRoute){const session=sessions.get(authoredRoute[1]);if(session?.draft.schema===V3_DRAFT&&supportsAuthoredTimingEdit(session.draft))assert(['commands','validate','save-as','build','export-runtime'].includes(authoredRoute[2]),'unsupported_authored_operation','Authored timing supports editing, saved Build and its bounded runtime handoff only; this operation has no qualification.',409);}}
      if(req.method==='POST'&&(match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/stinger-attach$/))){
        const b=stingerAttachHead(req,instanceId),previous=gate.existing(b.requestId,sha256(JSON.stringify({route:url,body:b})));if(previous){req.resume();send(res,202,{operationId:previous});return;}
        const s=getSession(match[1]);assert(config.executables.constantTempoStingerAttachV1&&config.executables.projectV3&&config.executables.constantTempoStingerProjectV1,'stinger_attach_unavailable','Register independent ordinary, attachment and versioned Stinger author pins.',409);
        const plan=planFor(s);assert(plan.schema===V3_PLAN,'stinger_attach_unavailable','First attachment requires explicit V3 authoring.',409);assertAttachSource(snapshot(s),b,plan);
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading&&!waveformAbort,'operation_busy','Wait until active work and uploads finish.',409);
        uploadReading=true;let wav:Buffer;try{wav=await readStingerAttachBody(req,b);}finally{uploadReading=false;}
        const id=await submit('stinger-attach',{...b},url,s,async op=>{
          const prior={...s,actions:[...s.actions]},original=s.project,draft=s.draft as DraftV3,currentPlan=planFor(s) as PlanV3,baseline=structuredClone(snapshot(s));op.heldSnapshot=baseline;assertAttachSource(baseline,b,currentPlan);
          const planText=JSON.stringify(currentPlan)+'\n',request=nativeAttachRequest(b,draft),requestText=JSON.stringify(request)+'\n';
          await phase(op,'capturing-stinger');await unchanged(original);const captured=path.join(op.dir,'input-project');await captureTree(original.path,captured,INPUT_BYTES);const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash;assert(capturedSeal===original.seal,'source_changed','Captured source differs from the registered original.',409);
          const journal=await readBounded(path.join(captured,'.sme-v3-history/journal.json'),1024*1024),beforeJournalSha256=sha256(journal),sourceHistoryActions=checkpointHistoryActions(journal);
          await writeFresh(path.join(op.dir,'stinger-attach-input.wav'),wav);await writeFresh(path.join(op.dir,'stinger-attach-plan.json'),planText);await writeFresh(path.join(op.dir,'stinger-attach-request.json'),requestText);
          const intent={schema:'bugu.sme.web-stinger-attach-intent/v1',operationId:op.view.id,instanceId,request:b,session:baseline,originalProject:{id:original.id,path:original.path,seal:original.seal},draft,plan:currentPlan,planSha256:sha256(planText),beforeJournalSha256,sourceHistoryActions,capturedSeal,inputSha256:sha256(wav),nativeToolSha256:config.executables.constantTempoStingerAttachV1!.sha256};const intentText=JSON.stringify(intent)+'\n';await writeFresh(path.join(op.dir,'stinger-attach-intent.json'),intentText);
          const checkInputs=async()=>{await unchanged(original);assert(s.project===original&&s.revision===baseline.revision&&isDeepStrictEqual(s.draft,draft)&&JSON.stringify(planFor(s))===JSON.stringify(currentPlan),'stale_draft','Attachment source session changed.',409);assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&sha256(await readBounded(path.join(op.dir,'stinger-attach-input.wav'),96044))===b.inputSha256&&sha256(await readBounded(path.join(op.dir,'stinger-attach-plan.json'),16*1024))===sha256(planText)&&sha256(await readBounded(path.join(op.dir,'stinger-attach-request.json'),8192))===sha256(requestText)&&sha256(await readBounded(path.join(op.dir,'stinger-attach-intent.json'),128*1024))===sha256(intentText),'stinger_attach_custody_changed','Frozen attachment inputs or intent changed.',409);};
          const args=['--project',captured,'--plan',path.join(op.dir,'stinger-attach-plan.json'),'--request',path.join(op.dir,'stinger-attach-request.json'),'--input',path.join(op.dir,'stinger-attach-input.wav')];
          await phase(op,'checking-stinger');const inventory=(await fs.readdir(op.dir)).sort();op.mediaCheckPending=true;let checked:{stdout:string;stderr:string}|undefined,rejected=false;
          try{checked=await invoke(op,'constantTempoStingerAttachV1',['--check-only',...args],'stinger-attach-check');}catch(error){const details=error instanceof ApiError&&error.details!==null&&typeof error.details==='object'?error.details as Record<string,unknown>:{};if(error instanceof ApiError&&error.code==='process_failed'&&details.exitCode===1&&details.signal===null&&!op.control.custodyUnknown)rejected=true;else throw error;}await checkInputs();
          assert(isDeepStrictEqual((await fs.readdir(op.dir)).sort(),[...inventory,'stinger-attach-check.stdout.log','stinger-attach-check.stderr.log'].sort()),'stinger_attach_check_mismatch','Nonpublishing check created unexpected output.',422);
          if(rejected){const stdout=await readBounded(path.join(op.dir,'stinger-attach-check.stdout.log'),LIMITS.logBytes),stderr=await readBounded(path.join(op.dir,'stinger-attach-check.stderr.log'),LIMITS.logBytes);assert(stdout.length===0&&/^constant-tempo-stinger-attach-v1\.[A-Za-z0-9_]+: stage=[a-z]+, compiler_stage=[a-z_]+, published=false, allocator_leak=false\n/.test(stderr.toString('utf8')),'stinger_attach_check_mismatch','Rejected native check did not provide confirmed nonpublication.',422);await writeFresh(path.join(op.dir,'stinger-attach-rejection.json'),JSON.stringify({schema:'bugu.sme.web-stinger-attach-rejection/v1',operationId:op.view.id,instanceId,toolSha256:config.executables.constantTempoStingerAttachV1!.sha256,requestSha256:sha256(requestText),planSha256:sha256(planText),inputSha256:b.inputSha256,capturedSeal,exitCode:1,signal:null,stdoutSha256:sha256(stdout),stderrSha256:sha256(stderr)})+'\n');op.mediaCheckPending=false;throw new ApiError(422,'stinger_attach_precheck_rejected','原生预检拒绝此输入，未创建项目；原项目仍可使用，请检查输入后以新请求重试。');}
          assert(checked,'stinger_attach_check_mismatch','Native check returned no result.',422);
          const checkReceipt=validateStingerAttachReceipt(jsonParse(checked.stdout),draft,currentPlan,planText,beforeJournalSha256,sourceHistoryActions,request,wav,false),checkText=JSON.stringify(checkReceipt)+'\n';await writeFresh(path.join(op.dir,'stinger-attach-check.json'),checkText);op.mediaCheckPending=false;
          await publication(op,'stinger-attach','stinger-attach-project');await phase(op,'attaching-stinger');const destination=path.join(op.dir,'stinger-attach-project');
          const result=await invoke(op,'constantTempoStingerAttachV1',[...args,'--output-dir',destination],'stinger-attach');await checkInputs();const receipt=jsonParse(result.stdout);
          if(receipt.schema===ATTACH_SCHEMA&&record(receipt.lineage).project_published===true)await publication(op,'stinger-attach','stinger-attach-project',receipt);
          validateStingerAttachReceipt(receipt,draft,currentPlan,planText,beforeJournalSha256,sourceHistoryActions,request,wav,true);validateAttachCheckPublication(checkReceipt,receipt);
          const receiptText=JSON.stringify(receipt)+'\n';await writeFresh(path.join(op.dir,'stinger-attach-receipt.json'),receiptText);
          const output=await registerProject(destination,b.name);output.savedRevision=1;const next=await preview(op,output,initialPlan(output),'stinger-attach-reopened');assert(next.schema===V3_DRAFT,'stinger_attach_reopen_mismatch','Attachment changed author version.',422);validateStingerAttachReopened(next,draft,receipt);validateAttachedSource(await readBounded(path.join(captured,'project.toml'),128*1024),await readBounded(path.join(destination,'project.toml'),128*1024),next.stinger_overlay!.definition);
          const lineage=record(receipt.lineage);for(const [file,key] of [['project.toml','after_project_sha256'],['author-spec.json','after_policy_sha256'],['source-provenance-v3.json','after_provenance_sha256'],['.sme-v3-history/journal.json','after_journal_sha256']])assert(sha256(await readBounded(path.join(destination,file),1024*1024))===lineage[key],'stinger_attach_reopen_mismatch','Published output differs from its native receipt.',422);
          assert(sha256(await readBounded(path.join(destination,ATTACH_PATH),96044))===b.inputSha256,'stinger_attach_reopen_mismatch','Published Stinger media changed.',422);
          async function retained(root:string,dir=''):Promise<string[]>{const rows:string[]=[];for(const entry of (await fs.readdir(path.join(root,dir))).sort()){const rel=path.join(dir,entry);if(rel==='.sme-v3-history'||rel==='project.toml'||rel==='source-provenance-v3.json'||rel===ATTACH_PATH)continue;const st=await fs.lstat(path.join(root,rel));if(st.isDirectory())rows.push(...await retained(root,rel));else rows.push(rel+':'+sha256(await readBounded(path.join(root,rel),INPUT_BYTES)));}return rows;}
          assert(isDeepStrictEqual(await retained(captured),await retained(destination)),'stinger_attach_retained_files','Attachment changed retained input files.',422);
          op.beforeCommit=async()=>{await checkInputs();assert((await scanTree(destination,INPUT_BYTES)).hash===output.seal&&sha256(await readBounded(path.join(op.dir,'stinger-attach-receipt.json'),16*1024))===sha256(receiptText)&&sha256(await readBounded(path.join(op.dir,'stinger-attach-check.json'),16*1024))===sha256(checkText)&&sha256(await readBounded(path.join(op.dir,'stinger-attach-check.stdout.log'),LIMITS.logBytes))===sha256(checked.stdout)&&sha256(await readBounded(path.join(op.dir,'stinger-attach.stdout.log'),LIMITS.logBytes))===sha256(result.stdout),'stinger_attach_custody_changed','Published attachment evidence changed before registration.',409);};
          op.rollbackCheckpoint=()=>{projects.delete(output.id);Object.assign(s,prior);s.operationId=op.control.custodyUnknown?op.view.id:null;};
          op.commit=()=>{op.view.publication!.registered=true;projects.set(output.id,output);s.project=output;s.actions=[];s.draft=next;s.revision++;s.artifact=null;s.validation={status:'not_run',revision:s.revision,draftSha256:next.draft_sha256};op.view.project={id:output.id,name:output.name,derived:true,location:output.location};};
        });send(res,202,{operationId:id});return;
      }
      if(req.method==='POST'&&(match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/stinger-media-replace$/))){
        const b=stingerMediaReplaceHead(req,instanceId),previous=gate.existing(b.requestId,sha256(JSON.stringify({route:url,body:b})));if(previous){req.resume();send(res,202,{operationId:previous});return;}
        const s=getSession(match[1]);assert(config.executables.constantTempoStingerMediaReplaceV1&&config.executables.constantTempoStingerProjectV1,'stinger_media_replace_unavailable','Register independent ordinary, replacement and versioned Stinger author pins.',409);
        const plan=planFor(s);assert(plan.schema===V3_PLAN,'stinger_media_replace_unavailable','Replacement requires explicit versioned Stinger authoring.',409);assertReplaceSource(snapshot(s),b,plan);
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading&&!waveformAbort,'operation_busy','Wait until active work and uploads finish.',409);
        uploadReading=true;let wav:Buffer;try{wav=await readStingerMediaReplaceBody(req,b);}finally{uploadReading=false;}
        const id=await submit('stinger-media-replace',{...b},url,s,async op=>{
          const prior={...s,actions:[...s.actions]},original=s.project,draft=s.draft as DraftV3,currentPlan=planFor(s) as PlanV3,baseline=structuredClone(snapshot(s));op.heldSnapshot=baseline;assertReplaceSource(baseline,b,currentPlan);
          const planText=JSON.stringify(currentPlan)+'\n',request=nativeReplaceRequest(b,draft),requestText=JSON.stringify(request)+'\n';
          await phase(op,'capturing-stinger');await unchanged(original);await validateReplacementSourceTree(original.path,draft);const captured=path.join(op.dir,'input-project');await captureTree(original.path,captured,INPUT_BYTES);const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash;assert(capturedSeal===original.seal,'source_changed','Captured source differs from the registered original.',409);
          const journal=await readBounded(path.join(captured,'.sme-v3-history/journal.json'),1024*1024),beforeJournalSha256=sha256(journal),sourceHistoryActions=checkpointHistoryActions(journal);
          await writeFresh(path.join(op.dir,'stinger-media-replace-input.wav'),wav);await writeFresh(path.join(op.dir,'stinger-media-replace-plan.json'),planText);await writeFresh(path.join(op.dir,'stinger-media-replace-request.json'),requestText);
          const intent={schema:'bugu.sme.web-stinger-media-replace-intent/v1',operationId:op.view.id,instanceId,request:b,session:baseline,originalProject:{id:original.id,path:original.path,seal:original.seal},draft,plan:currentPlan,planSha256:sha256(planText),beforeJournalSha256,sourceHistoryActions,capturedSeal,inputSha256:sha256(wav),nativeToolSha256:config.executables.constantTempoStingerMediaReplaceV1!.sha256};const intentText=JSON.stringify(intent)+'\n';await writeFresh(path.join(op.dir,'stinger-media-replace-intent.json'),intentText);
          const checkInputs=async()=>{await unchanged(original);await validateReplacementSourceTree(original.path,draft);assert(s.project===original&&s.revision===baseline.revision&&isDeepStrictEqual(s.draft,draft)&&JSON.stringify(planFor(s))===JSON.stringify(currentPlan),'stale_draft','Replacement source session changed.',409);assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&sha256(await readBounded(path.join(op.dir,'stinger-media-replace-input.wav'),96044))===b.inputSha256&&sha256(await readBounded(path.join(op.dir,'stinger-media-replace-plan.json'),16*1024))===sha256(planText)&&sha256(await readBounded(path.join(op.dir,'stinger-media-replace-request.json'),8192))===sha256(requestText)&&sha256(await readBounded(path.join(op.dir,'stinger-media-replace-intent.json'),128*1024))===sha256(intentText),'stinger_media_replace_custody_changed','Frozen replacement inputs or intent changed.',409);};
          const args=['--project',captured,'--plan',path.join(op.dir,'stinger-media-replace-plan.json'),'--request',path.join(op.dir,'stinger-media-replace-request.json'),'--input',path.join(op.dir,'stinger-media-replace-input.wav')];
          await phase(op,'checking-stinger');const inventory=(await fs.readdir(op.dir)).sort();op.mediaCheckPending=true;let checked:{stdout:string;stderr:string}|undefined,rejected=false;
          try{checked=await invoke(op,'constantTempoStingerMediaReplaceV1',['--check-only',...args],'stinger-media-replace-check');}catch(error){const details=error instanceof ApiError&&error.details!==null&&typeof error.details==='object'?error.details as Record<string,unknown>:{};if(error instanceof ApiError&&error.code==='process_failed'&&details.exitCode===1&&details.signal===null&&!op.control.custodyUnknown)rejected=true;else throw error;}await checkInputs();
          assert(isDeepStrictEqual((await fs.readdir(op.dir)).sort(),[...inventory,'stinger-media-replace-check.stdout.log','stinger-media-replace-check.stderr.log'].sort()),'stinger_media_replace_check_mismatch','Nonpublishing check created unexpected output.',422);
          if(rejected){const stdout=await readBounded(path.join(op.dir,'stinger-media-replace-check.stdout.log'),LIMITS.logBytes),stderr=await readBounded(path.join(op.dir,'stinger-media-replace-check.stderr.log'),LIMITS.logBytes);assert(stdout.length===0&&/^constant-tempo-stinger-media-replace-v1\.[A-Za-z0-9_]+: stage=[a-z_]+, compiler_stage=[a-z_]+, published=false, allocator_leak=false\n/.test(stderr.toString('utf8')),'stinger_media_replace_check_mismatch','Rejected native check did not provide confirmed nonpublication.',422);await writeFresh(path.join(op.dir,'stinger-media-replace-rejection.json'),JSON.stringify({schema:'bugu.sme.web-stinger-media-replace-rejection/v1',operationId:op.view.id,instanceId,toolSha256:config.executables.constantTempoStingerMediaReplaceV1!.sha256,requestSha256:sha256(requestText),planSha256:sha256(planText),inputSha256:b.inputSha256,capturedSeal,exitCode:1,signal:null,stdoutSha256:sha256(stdout),stderrSha256:sha256(stderr)})+'\n');op.mediaCheckPending=false;throw new ApiError(422,'stinger_media_replace_precheck_rejected','原生预检拒绝此输入，未创建项目；原项目仍可使用，请检查输入后以新请求重试。');}
          assert(checked,'stinger_media_replace_check_mismatch','Native check returned no result.',422);
          const checkReceipt=validateStingerMediaReplaceReceipt(jsonParse(checked.stdout),draft,currentPlan,planText,beforeJournalSha256,sourceHistoryActions,request,wav,false),checkText=JSON.stringify(checkReceipt)+'\n';await writeFresh(path.join(op.dir,'stinger-media-replace-check.json'),checkText);op.mediaCheckPending=false;
          await publication(op,'stinger-media-replace','stinger-media-replace-project');await phase(op,'replacing-stinger-media');const destination=path.join(op.dir,'stinger-media-replace-project');
          const result=await invoke(op,'constantTempoStingerMediaReplaceV1',[...args,'--output-dir',destination],'stinger-media-replace');await checkInputs();const receipt=jsonParse(result.stdout);
          if(receipt.schema===REPLACE_SCHEMA&&record(receipt.lineage).project_published===true)await publication(op,'stinger-media-replace','stinger-media-replace-project',receipt);
          validateStingerMediaReplaceReceipt(receipt,draft,currentPlan,planText,beforeJournalSha256,sourceHistoryActions,request,wav,true);validateReplaceCheckPublication(checkReceipt,receipt);
          const receiptText=JSON.stringify(receipt)+'\n';await writeFresh(path.join(op.dir,'stinger-media-replace-receipt.json'),receiptText);
          const output=await registerProject(destination,b.name);output.savedRevision=1;const next=await preview(op,output,initialPlan(output),'stinger-media-replace-reopened');assert(next.schema===V3_DRAFT,'stinger_media_replace_reopen_mismatch','Replacement changed author version.',422);validateStingerMediaReplaceReopened(next,draft,receipt);await validateReplacementSourceTree(destination,next);validateReplacedSource(await readBounded(path.join(captured,'project.toml'),128*1024),await readBounded(path.join(destination,'project.toml'),128*1024),draft.stinger_overlay!.definition,next.stinger_overlay!.definition);
          const lineage=record(receipt.lineage);for(const [file,key] of [['project.toml','after_project_sha256'],['author-spec.json','after_policy_sha256'],['source-provenance-v3.json','after_provenance_sha256'],['.sme-v3-history/journal.json','after_journal_sha256']])assert(sha256(await readBounded(path.join(destination,file),1024*1024))===lineage[key],'stinger_media_replace_reopen_mismatch','Published output differs from its native receipt.',422);
          assert(sha256(await readBounded(path.join(destination,parseOverlayDefinition(draft.stinger_overlay!.definition).source_path),96044))===b.inputSha256,'stinger_media_replace_reopen_mismatch','Published Stinger media changed.',422);
          async function retained(root:string,dir=''):Promise<string[]>{const rows:string[]=[];for(const entry of (await fs.readdir(path.join(root,dir))).sort()){const rel=path.join(dir,entry);if(rel==='.sme-v3-history'||rel==='project.toml'||rel==='source-provenance-v3.json'||rel===parseOverlayDefinition(draft.stinger_overlay!.definition).source_path)continue;const st=await fs.lstat(path.join(root,rel));assert(!st.isSymbolicLink(),'authored_init_retained','Retained input became a symlink.',422);if(st.isDirectory())rows.push(rel+'/',...await retained(root,rel));else{assert(st.isFile(),'authored_init_retained','Retained input changed type.',422);rows.push(rel+':'+sha256(await readBounded(path.join(root,rel),INPUT_BYTES)));}}return rows;}
          assert(isDeepStrictEqual(await retained(captured),await retained(destination)),'stinger_media_replace_retained_files','Replacement changed retained input files.',422);
          op.beforeCommit=async()=>{await checkInputs();await validateReplacementSourceTree(destination,next);assert((await scanTree(destination,INPUT_BYTES)).hash===output.seal&&sha256(await readBounded(path.join(op.dir,'stinger-media-replace-receipt.json'),16*1024))===sha256(receiptText)&&sha256(await readBounded(path.join(op.dir,'stinger-media-replace-check.json'),16*1024))===sha256(checkText)&&sha256(await readBounded(path.join(op.dir,'stinger-media-replace-check.stdout.log'),LIMITS.logBytes))===sha256(checked.stdout)&&sha256(await readBounded(path.join(op.dir,'stinger-media-replace.stdout.log'),LIMITS.logBytes))===sha256(result.stdout),'stinger_media_replace_custody_changed','Published replacement evidence changed before registration.',409);};
          op.rollbackCheckpoint=()=>{projects.delete(output.id);Object.assign(s,prior);s.operationId=op.control.custodyUnknown?op.view.id:null;};
          op.commit=()=>{op.view.publication!.registered=true;projects.set(output.id,output);s.project=output;s.actions=[];s.draft=next;s.revision++;s.artifact=null;s.validation={status:'not_run',revision:s.revision,draftSha256:next.draft_sha256};op.view.project={id:output.id,name:output.name,derived:true,location:output.location};};
        });send(res,202,{operationId:id});return;
      }
      if(req.method==='POST'&&url==='/api/audio/prepare-wav'){
        assert(config.executables.prepareWavV1,'preparation_unavailable','Register the pinned WAV preparation tool.',409);
        const request=wavPreparationUpload(req,instanceId),body={...request},prior=gate.existing(request.requestId,sha256(JSON.stringify({route:url,body})));
        if(prior){req.resume();send(res,202,{operationId:prior});return;}
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading&&!waveformAbort,'operation_busy','Wait until the active operation or upload completes.',409);
        uploadReading=true;let upload:Buffer;try{upload=await readWavPreparationBody(req,request);}finally{uploadReading=false;}
        const id=await submit('prepare-wav',body,url,undefined,async op=>{
          await phase(op,'capturing-original');const parsed=parseWavPreparationUpload(upload),inputRoot=path.join(op.dir,'inputs'),preparedRoot=path.join(op.dir,'prepared');
          const inputTreeSha256=await captureWavPreparation(parsed,inputRoot),toolSha256=config.executables.prepareWavV1!.sha256;
          const intent:PreparationIntent={schema:'bugu.sme.wav-preparation-intent/v1',operationId:op.view.id,...request,requestSha256:sha256(parsed.requestBytes),originalSha256:parsed.request.original_sha256,inputTreeSha256,toolSha256};
          const intentBytes=Buffer.from(JSON.stringify(intent)+'\n');await writeFresh(path.join(op.dir,'preparation-intent.json'),intentBytes);
          const checkInput=async()=>assert((await scanTree(inputRoot,WAV_PREPARATION_LIMITS.inputBytes)).hash===inputTreeSha256,'preparation_changed','Captured original or request changed.',409);
          await phase(op,'preparing-wav');await checkInput();const prepared=await invoke(op,'prepareWavV1',['prepare',path.join(inputRoot,'request.json'),'--into',preparedRoot],'wav-prepare');await checkInput();
          const f=await readPreparationFiles(op.dir),prepareBytes=Buffer.from(prepared.stdout);validatePreparationNativeResult(prepareBytes,'prepare',f.request,f.original,f.wav,f.manifest);await writeFresh(path.join(op.dir,'prepare-result.json'),prepareBytes);
          await phase(op,'verifying-preparation');const verified=await invoke(op,'prepareWavV1',['verify',path.join(inputRoot,'request.json'),'--prepared',preparedRoot],'wav-verify');await checkInput();
          const after=await readPreparationFiles(op.dir);assert(after.outputTreeSha256===f.outputTreeSha256,'preparation_changed','Native verifier changed prepared evidence.',409);const verifyBytes=Buffer.from(verified.stdout);validatePreparationNativeResult(verifyBytes,'verify',after.request,after.original,after.wav,after.manifest);await writeFresh(path.join(op.dir,'verify-result.json'),verifyBytes);
          await phase(op,'packaging-preparation');const core:Omit<PreparationReceipt,'packageReceiptSha256'|'packageSha256'|'packageBytes'>={schema:'bugu.sme.wav-preparation-receipt/v1',operationId:op.view.id,instanceId,intentSha256:sha256(intentBytes),toolSha256,requestSha256:sha256(f.request),originalSha256:sha256(f.original),inputTreeSha256,outputTreeSha256:f.outputTreeSha256,prepareResultSha256:sha256(prepareBytes),verifyResultSha256:sha256(verifyBytes),preparedSha256:sha256(f.wav),manifestSha256:sha256(f.manifest),originalBytes:f.original.length,preparedBytes:f.wav.length,manifestBytes:f.manifest.length};
          const packageReceipt=preparationPackageReceipt(core),zip=await preparationPackage(op.dir,packageReceipt);await writeFresh(path.join(op.dir,'preparation.zip'),zip);await checkInput();
          const receipt:PreparationReceipt={...core,packageReceiptSha256:sha256(packageReceipt),packageSha256:sha256(zip),packageBytes:zip.length};await writeFresh(path.join(op.dir,'preparation-receipt.json'),JSON.stringify(receipt)+'\n');
          const evidence=await verifyPreparationEvidence(op.dir),view=preparationView(evidence,randomUUID(),false);
          op.commit=()=>{preparations.set(view.id,{view,evidence,operationId:op.view.id});op.view.wavPreparation=view;};
        });send(res,202,{operationId:id});return;
      }
      if(req.method==='POST'&&(match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/update-media$/))){
        const head=mediaUpdateHead(req,instanceId),b=head.manifest;
        const previous=gate.existing(b.requestId,sha256(JSON.stringify({route:url,body:b})));if(previous){req.resume();send(res,202,{operationId:previous});return;}
        const s=getSession(match[1]),name=b.name;
        assert(b.expectedRevision===s.revision,'stale_revision','The session changed. Reload its latest snapshot.',409);
        assert(config.executables.mediaUpdateV3&&config.executables.projectV3&&s.draft.schema===V3_DRAFT&&supportsMediaUpdate(s.draft),'media_update_unavailable','Media update requires the pinned tool and ordinary, Cue, or explicitly qualified constant-tempo V3 project.',409);
        assert(b.expectedDraftSha256===s.draft.draft_sha256&&b.expectedPlanSha256===s.draft.plan_sha256,'stale_draft','The current draft or complete plan changed.',409);
        const target=s.draft.states.flatMap(state=>state.layers).find(layer=>layer.sound_id===b.soundId);assert(target,'invalid_media_target','Choose a currently assigned sound.',409);
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading&&!waveformAbort,'operation_busy','Wait for the active operation or upload.',409);
        uploadReading=true;let upload:Awaited<ReturnType<typeof readMediaUpdate>>;try{upload=await readMediaUpdate(req,head);}finally{uploadReading=false;}
        const id=await submit('media-update',b,url,s,async op=>{
          assert(projects.size<32,'project_limit','This launch reached its registered project limit.',409);
          const prior={...s,actions:[...s.actions]},original=s.project,draft=s.draft as DraftV3,plan=planFor(s) as PlanV3,planText=JSON.stringify(plan)+'\n';
          assert(sha256(planText)===b.expectedPlanSha256,'stale_draft','Frozen plan does not match the acknowledged draft.',409);
          await unchanged(original);const captured=path.join(op.dir,'input-project');await captureTree(original.path,captured,INPUT_BYTES);
          const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash;
          const journalBytes=await readBounded(path.join(captured,'.sme-v3-history/journal.json'),1024*1024),journal=sha256(journalBytes),sourceHistoryActions=checkpointHistoryActions(journalBytes);
          const mediaPath=target.path,beforeMedia=sha256(await readBounded(path.join(captured,mediaPath),MEDIA_UPDATE_LIMITS.wavBytes));
          const nativeRequest=nativeMediaRequest(b,beforeMedia),requestText=JSON.stringify(nativeRequest)+'\n';
          await writeFresh(path.join(op.dir,'media-update-input.bin'),upload.upload);await writeFresh(path.join(op.dir,'replacement.wav'),upload.wav);
          await writeFresh(path.join(op.dir,'media-update-request.json'),requestText);
          await writeFresh(path.join(op.dir,'media-update-plan.json'),planText);
          const intent={schema:'bugu.sme.web-media-update-intent/v1',mediaToolSha256:config.executables.mediaUpdateV3!.sha256,uploadRequest:head.request,nativeRequest,requestSha256:sha256(requestText),mediaPath,operationId:op.view.id,instanceId,request:b,session:snapshot(s),originalProject:{id:original.id,path:original.path,seal:original.seal},draft,plan,planSha256:sha256(planText),beforeJournalSha256:journal,sourceHistoryActions,capturedSeal};
          const intentText=JSON.stringify(intent)+'\n';await writeFresh(path.join(op.dir,'media-update-intent.json'),intentText);
          // This formal mode has no output capability. A reaped exit1 is a
          // rejected check, never an attempted publication or an stderr guess.
          await phase(op,'checking-media');op.mediaCheckPending=true;
          const inventory=(await fs.readdir(op.dir)).sort();let checkReceipt:Record<string,unknown>|null=null,rejected=false;
          try{
            const result=await invoke(op,'mediaUpdateV3',['--check-only','--project',captured,'--plan',path.join(op.dir,'media-update-plan.json'),'--request',path.join(op.dir,'media-update-request.json'),'--input',path.join(op.dir,'replacement.wav')],'media-update-check');
            checkReceipt=validateMediaCheckReceipt(jsonParse(result.stdout),draft,plan,planText,journal,sourceHistoryActions,nativeRequest,requestText,mediaPath);
          }catch(error){
            const details=error instanceof ApiError&&error.details!==null&&typeof error.details==='object'?error.details as Record<string,unknown>:{};
            if(error instanceof ApiError&&error.code==='process_failed'&&details.exitCode===1&&details.signal===null&&!op.control.custodyUnknown)rejected=true;else throw error;
          }
          assert(isDeepStrictEqual((await fs.readdir(op.dir)).sort(),[...inventory,'media-update-check.stdout.log','media-update-check.stderr.log'].sort()),'media_update_check_mismatch','Nonpublishing check created unexpected output.',422);
          await unchanged(original);assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&sha256(await readBounded(path.join(op.dir,'replacement.wav'),MEDIA_UPDATE_LIMITS.wavBytes))===b.sha256&&sha256(await readBounded(path.join(op.dir,'media-update-request.json'),16*1024))===sha256(requestText)&&sha256(await readBounded(path.join(op.dir,'media-update-plan.json'),16*1024))===sha256(planText)&&sha256(await readBounded(path.join(op.dir,'media-update-input.bin'),MEDIA_UPDATE_LIMITS.uploadBytes))===head.request.archiveSha256&&sha256(await readBounded(path.join(op.dir,'media-update-intent.json'),128*1024))===sha256(intentText),'media_update_check_mismatch','Checked inputs changed.',422);
          const stdout=await readBounded(path.join(op.dir,'media-update-check.stdout.log'),LIMITS.logBytes),stderr=await readBounded(path.join(op.dir,'media-update-check.stderr.log'),LIMITS.logBytes);
          if(rejected)assert(stdout.length===0,'media_update_check_mismatch','Rejected check returned unexpected result bytes.',422);else assert(isDeepStrictEqual(jsonParse(stdout.toString('utf8')),checkReceipt),'media_update_check_mismatch','Native check log differs from its returned receipt.',422);
          const checkRecord:MediaCheckRecord={schema:MEDIA_CHECK_RECORD_SCHEMA,mode:'check-only',operationId:op.view.id,instanceId,toolSha256:config.executables.mediaUpdateV3!.sha256,requestSha256:sha256(requestText),planSha256:sha256(planText),inputSha256:b.sha256,capturedSeal,status:rejected?'rejected':'passed',exitCode:rejected?1:0,signal:null,stdoutSha256:sha256(stdout),stderrSha256:sha256(stderr),receipt:checkReceipt};
          const checkText=JSON.stringify(checkRecord)+'\n';await writeFresh(path.join(op.dir,'media-update-check.json'),checkText);op.mediaCheckPending=false;
          if(rejected)throw new ApiError(422,'media_update_precheck_rejected','原生预检未通过，未创建项目。原项目仍可使用；检查输入后可用新请求重试。');
          await publication(op,'media-update','media-update-project');await phase(op,'updating-media');
          const destination=path.join(op.dir,'media-update-project');
          const result=await invoke(op,'mediaUpdateV3',['--project',captured,'--plan',path.join(op.dir,'media-update-plan.json'),'--request',path.join(op.dir,'media-update-request.json'),'--input',path.join(op.dir,'replacement.wav'),'--output-dir',destination],'media-update');
          const receipt=jsonParse(result.stdout);
          if(receipt.schema===MEDIA_UPDATE_SCHEMA&&receipt.project_published===true)await publication(op,'media-update','media-update-project',receipt);
          validateMediaReceipt(receipt,draft,plan,planText,journal,sourceHistoryActions,nativeRequest,requestText,mediaPath);validateMediaCheckPublication(checkReceipt!,receipt);
          const receiptText=JSON.stringify(receipt)+'\n';await writeFresh(path.join(op.dir,'media-update-receipt.json'),receiptText);
          const output=await registerProject(destination,name);output.savedRevision=1;
          const next=await preview(op,output,initialPlan(output),'media-update-reopened');assert(next.schema===V3_DRAFT,'media_update_reopen_mismatch','Media update changed storage schema.',422);validateMediaReopened(next,draft,receipt);
          assert(sha256(await readBounded(path.join(destination,'.sme-v3-history/journal.json'),1024*1024))===receipt.after_journal_sha256,'media_update_receipt_mismatch','Media update journal differs from receipt.',422);
          async function retained(root:string,dir=''):Promise<string[]>{const rows:string[]=[];for(const entry of (await fs.readdir(path.join(root,dir))).sort()){const rel=path.join(dir,entry);if(rel==='.sme-v3-history'||rel==='project.toml'||rel==='source-provenance-v3.json'||rel==='media-source-ledger.json'||rel===mediaPath)continue;const st=await fs.lstat(path.join(root,rel));if(st.isDirectory())rows.push(rel+'/',...await retained(root,rel));else rows.push(rel+':'+sha256(await readBounded(path.join(root,rel),INPUT_BYTES)));}return rows;}
          assert(isDeepStrictEqual(await retained(captured),await retained(destination)),'media_update_retained_files','Media update retained files changed.',422);
          assert(sha256(await readBounded(path.join(destination,mediaPath),MEDIA_UPDATE_LIMITS.wavBytes))===b.sha256&&sha256(await readBounded(path.join(destination,'media-source-ledger.json'),64*1024))===receipt.ledger_sha256,'media_update_receipt_mismatch','Output media or ledger differs from receipt.',422);
          await validateMediaLedgerTransfer(captured,destination,b);
          op.beforeCommit=async()=>{await unchanged(original);assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&(await scanTree(destination,INPUT_BYTES)).hash===output.seal&&sha256(await readBounded(path.join(op.dir,'media-update-plan.json'),16*1024))===sha256(planText)&&sha256(await readBounded(path.join(op.dir,'media-update-intent.json'),128*1024))===sha256(intentText)&&sha256(await readBounded(path.join(op.dir,'media-update-receipt.json'),16*1024))===sha256(receiptText)&&sha256(await readBounded(path.join(op.dir,'media-update-request.json'),16*1024))===sha256(requestText)&&sha256(await readBounded(path.join(op.dir,'replacement.wav'),MEDIA_UPDATE_LIMITS.wavBytes))===b.sha256&&sha256(await readBounded(path.join(op.dir,'media-update-input.bin'),MEDIA_UPDATE_LIMITS.uploadBytes))===head.request.archiveSha256&&sha256(await readBounded(path.join(op.dir,'media-update-check.json'),16*1024))===sha256(checkText)&&sha256(await readBounded(path.join(op.dir,'media-update-check.stdout.log'),LIMITS.logBytes))===checkRecord.stdoutSha256&&sha256(await readBounded(path.join(op.dir,'media-update-check.stderr.log'),LIMITS.logBytes))===checkRecord.stderrSha256,'media_update_custody_changed','Media update evidence changed.',409);};
          op.rollbackCheckpoint=()=>{projects.delete(output.id);Object.assign(s,prior);s.operationId=op.control.custodyUnknown?op.view.id:null;};
          op.commit=()=>{op.view.publication!.registered=true;projects.set(output.id,output);s.project=output;s.actions=[];s.draft=next;s.revision++;s.artifact=null;s.validation={status:'not_run',revision:s.revision,draftSha256:next.draft_sha256};op.view.project={id:output.id,name:output.name,derived:true,location:output.location};};
        });send(res,202,{operationId:id});return;
      }
      if(req.method==='POST'&&(url==='/api/projects/from-stems'||url==='/api/projects/check-stems')){
        const checkOnly=url==='/api/projects/check-stems';
        assert(config.executables.stemCheckV1,'stem_check_unavailable','Register the pinned read-only stem check tool before checking or creating from WAVs.',409);
        assert(checkOnly||config.executables.projectV3,'v3_tool_unavailable','A pinned V3 project tool is required.',409);
        const request=stemUploadRequest(req,instanceId),body={...request};
        const prior=gate.existing(request.requestId,sha256(JSON.stringify({route:url,body})));
        if(prior){req.resume();send(res,202,{operationId:prior});return;}
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading&&!waveformAbort,'operation_busy','Wait until the active operation or upload is complete.',409);
        uploadReading=true;let upload:Buffer;
        try{upload=await readStemUploadBody(req,request);}finally{uploadReading=false;}
        const id=await submit(checkOnly?'check-stems':'create',body,url,undefined,async op=>{
          if(!checkOnly)assert(sessions.size<LIMITS.sessions&&projects.size<32,'session_limit','This launch reached its project or session limit.',409);
          await phase(op,'checking-stem-upload');const parsed=parseStemUpload(upload);
          await writeFresh(path.join(op.dir,'stem-input.bin'),upload);
          const input=path.join(op.dir,'input-recipe');await captureStemUpload(parsed,input);
          const inputSeal=await scanTree(input,INPUT_BYTES);
          const intent={schema:'bugu.sme.stem-upload-intent/v2' as const,operationId:op.view.id,...request,
            manifestSha256:sha256(await readBounded(path.join(input,'stem-upload-manifest.json'),64*1024)),
            recipeSha256:sha256(await readBounded(path.join(input,'recipe.json'),64*1024)),inputTreeSha256:inputSeal.hash};
          await writeFresh(path.join(op.dir,'stem-upload-intent.json'),JSON.stringify(intent)+'\n');
          op.view.stemUpload=intent;await persistOperation(op);
          const checkInput=async()=>{assert((await scanTree(input,INPUT_BYTES)).hash===inputSeal.hash,'source_changed','Captured stem inputs changed.',409);};
          const checked=await checkCapturedStems(op,parsed,checkInput);
          if(!checkOnly)await createCapturedRecipe(op,'recipe.json',request.name,parsed.profile,checkInput,parsed.sourceBytes,checked,parsed.recipe.bpm);
        },checkOnly?RESERVATION['check-stems']:112*1024*1024);send(res,202,{operationId:id});return;
      }
      if(req.method==='POST'&&url==='/api/projects/import'){
        assert(constantTempoStingerPins()||(config.executables.projectV3&&config.executables.runtimeV3),'unsupported_import','Pinned V3 tools are required.',409);
        const request=importRequest(req,instanceId),b={...request};const prior=gate.existing(request.requestId,sha256(JSON.stringify({route:url,body:b})));
        if(prior){req.resume();send(res,202,{operationId:prior});return;}
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading&&!waveformAbort,'operation_busy','Wait until the active operation or upload is complete.',409);
        uploadReading=true;let zip:Buffer;
        try{zip=await readImportBody(req,request);}finally{uploadReading=false;}
        const id=await submit('import',b,url,undefined,async op=>{
          assert(sessions.size<LIMITS.sessions&&projects.size<32,'session_limit','This launch reached its project or session limit.',409);
          await phase(op,'checking-import');const combo=inspectPortableProjectSchema(zip)===CONSTANT_TEMPO_STINGER_PORTABLE_SCHEMA;assert(combo?constantTempoStingerPins():config.executables.projectV3&&config.executables.runtimeV3,'unsupported_import','Exact archive tool roles required.',409);const parsed=combo?parseConstantTempoStingerProject(zip,constantTempoStingerTools()):parsePortableProject(zip,{projectV3:config.executables.projectV3!,runtimeV3:config.executables.runtimeV3!});const importSchema=combo?'bugu.sme.constant-tempo-stinger-portable-import/v1':'bugu.sme.portable-import/v1';
          await writeFresh(path.join(op.dir,'input.zip'),zip);await writeFresh(path.join(op.dir,'import-intent.json'),JSON.stringify({schema:importSchema,operationId:op.view.id,...request,manifestSha256:sha256(JSON.stringify(parsed.manifest)),project:parsed.project,...(combo?{constantTempo:(parsed.manifest as any).constantTempo,stingerOverlay:(parsed.manifest as any).stingerOverlay,authorCapability:(parsed.manifest as any).authorCapability,...((parsed.manifest as any).arrangementCapability?{arrangementCapability:(parsed.manifest as any).arrangementCapability}:{}),tools:parsed.manifest.tools}:{})})+'\n');
          for(const pin of (combo?Object.values(constantTempoStingerTools()):[config.executables.projectV3!,config.executables.runtimeV3!]))await verifyExecutable(pin);
          await publication(op,'import','imported-project');await phase(op,'extracting-import');const destination=path.join(op.dir,'imported-project');if(combo)await extractConstantTempoStingerProject(parsed as ReturnType<typeof parseConstantTempoStingerProject>,destination,()=>requireOperationNotCancelled(op.control));else await extractPortableProject(parsed as ReturnType<typeof parsePortableProject>,destination,()=>requireOperationNotCancelled(op.control));
          const observed={schema:importSchema,operationId:op.view.id,archiveSha256:request.archiveSha256,archiveBytes:request.archiveBytes,project_sha256:parsed.project.sourceSha256,policy_sha256:parsed.project.policySha256,authority_sha256:parsed.project.authoritySha256,treeSha256:parsed.project.treeSha256};
          await writeFresh(path.join(op.dir,'import-receipt.json'),JSON.stringify(observed)+'\n');await publication(op,'import','imported-project',observed);
          await phase(op,'verifying-import');assert(await projectAuthorRole(destination)===(combo?'constantTempoStingerProjectV1':'projectV3'),'import_binding_mismatch','Archive schema and native author role differ.',422);const project=await registerProject(destination,request.name);project.savedRevision=parsed.project.savedRevision;
          assert(project.baseHash===parsed.project.sourceSha256&&project.policyHash===parsed.project.policySha256&&project.authorityHash===parsed.project.authoritySha256&&project.seal===parsed.project.treeSha256,'import_binding_mismatch','Extracted project changed identity.',422);
          const draft=await preview(op,project,initialPlan(project),'imported-preview');if(combo){assert(draft.schema===V3_DRAFT,'unsupported_import','Versioned native draft required.',422);validateConstantTempoStingerImportedDraft(parsed as ReturnType<typeof parseConstantTempoStingerProject>,draft);}assert(draft.schema===V3_DRAFT&&(combo||!draft.stinger_overlay)&&!draft.fixed_sidechain&&!draft.dirty&&!draft.source_dirty&&!draft.history_dirty,'unsupported_import','A clean ordinary or Cue V3 project is required.',422);
          const saved=parsed.manifest.savedDefaultRoute;
          assert(draft.saved_revision===parsed.project.savedRevision&&draft.document_revision===parsed.project.documentRevision&&draft.generation===parsed.project.generation&&draft.draft_sha256===parsed.project.sourceSha256&&draft.policy_sha256===parsed.project.policySha256&&draft.authority_sha256===parsed.project.authoritySha256&&isDeepStrictEqual(draft.route,{state_ids:saved.stateIds,edge_ids:saved.edgeIds})&&draft.script_sha256===saved.scriptSha256&&draft.provenance_sha256===saved.provenanceSha256&&draft.route_binding_sha256===saved.routeBindingSha256,'import_binding_mismatch','Native replay differs from the complete saved manifest.',422);
          await unchanged(project);const session:Session={id:randomUUID(),project,revision:1,actions:[],draft,validation:{status:'not_run',revision:1,draftSha256:draft.draft_sha256},artifact:null,operationId:op.view.id};
          op.commit=()=>{op.view.publication!.registered=true;projects.set(project.id,project);sessions.set(session.id,session);op.session=session;op.view.sessionId=session.id;op.view.project={id:project.id,name:project.name,derived:true,location:project.location};};
        });send(res,202,{operationId:id});return;
      }
      assert(req.method==='POST','not_found','Unknown endpoint.',404);const value=await readRequestBody(req);
      if(req.method==='POST'&&(match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/stinger-checkpoint$/))){
        const b=parseStingerCheckpointRequest(value);assert(b.instanceId===instanceId,'instance_mismatch','Checkpoint belongs to another server instance.',409);const previous=gate.existing(b.requestId,sha256(JSON.stringify({route:url,body:b})));if(previous){send(res,202,{operationId:previous});return;}
        const s=getSession(match[1]);assert(config.executables.constantTempoStingerCheckpointV1&&config.executables.constantTempoStingerProjectV1,'stinger_checkpoint_unavailable','Register the independent checkpoint and existing versioned Stinger author pins.',409);
        const plan=planFor(s);assert(plan.schema===V3_PLAN,'stinger_checkpoint_unavailable','Checkpoint requires explicit versioned Stinger authoring.',409);assertStingerCheckpointSource(snapshot(s),b,plan);
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading&&!waveformAbort,'operation_busy','Wait until active work and uploads finish.',409);
        const id=await submit('stinger-checkpoint',{...b},url,s,async op=>{
          const prior={...s,actions:[...s.actions]},original=s.project,draft=s.draft as DraftV3,currentPlan=planFor(s) as PlanV3,baseline=structuredClone(snapshot(s));op.heldSnapshot=baseline;assertStingerCheckpointSource(baseline,b,currentPlan);
          const planText=JSON.stringify(currentPlan)+'\n';
          await phase(op,'capturing-stinger');await unchanged(original);await validateStingerCheckpointMedia(original.path,draft);const captured=path.join(op.dir,'input-project');await captureTree(original.path,captured,INPUT_BYTES);const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash;assert(capturedSeal===original.seal,'source_changed','Captured source differs from the registered original.',409);
          const journal=await readBounded(path.join(captured,'.sme-v3-history/journal.json'),1024*1024),beforeJournalSha256=sha256(journal),sourceHistoryActions=checkpointHistoryActions(journal);
          const request=nativeStingerCheckpointRequest(draft,planText,beforeJournalSha256),requestText=JSON.stringify(request)+'\n';
          await writeFresh(path.join(op.dir,'stinger-checkpoint-plan.json'),planText);await writeFresh(path.join(op.dir,'stinger-checkpoint-request.json'),requestText);
          const intent={schema:'bugu.sme.web-stinger-checkpoint-intent/v1',operationId:op.view.id,instanceId,request:b,session:baseline,originalProject:{id:original.id,path:original.path,seal:original.seal},draft,plan:currentPlan,planSha256:sha256(planText),beforeJournalSha256,sourceHistoryActions,capturedSeal,nativeToolSha256:config.executables.constantTempoStingerCheckpointV1!.sha256};const intentText=JSON.stringify(intent)+'\n';await writeFresh(path.join(op.dir,'stinger-checkpoint-intent.json'),intentText);
          const checkInputs=async()=>{await unchanged(original);await validateStingerCheckpointMedia(original.path,draft);assert(s.project===original&&s.revision===baseline.revision&&isDeepStrictEqual(s.draft,draft)&&JSON.stringify(planFor(s))===JSON.stringify(currentPlan),'stale_draft','Checkpoint source session changed.',409);assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&sha256(await readBounded(path.join(op.dir,'stinger-checkpoint-plan.json'),16*1024))===sha256(planText)&&sha256(await readBounded(path.join(op.dir,'stinger-checkpoint-request.json'),8192))===sha256(requestText)&&sha256(await readBounded(path.join(op.dir,'stinger-checkpoint-intent.json'),128*1024))===sha256(intentText),'stinger_checkpoint_custody_changed','Frozen checkpoint inputs or intent changed.',409);};
          const args=['--project',captured,'--plan',path.join(op.dir,'stinger-checkpoint-plan.json'),'--request',path.join(op.dir,'stinger-checkpoint-request.json')];
          await phase(op,'checking-stinger');const inventory=(await fs.readdir(op.dir)).sort();op.mediaCheckPending=true;let checked:{stdout:string;stderr:string}|undefined,rejected=false;
          try{checked=await invoke(op,'constantTempoStingerCheckpointV1',['--check-only',...args],'stinger-checkpoint-check');}catch(error){const details=error instanceof ApiError&&error.details!==null&&typeof error.details==='object'?error.details as Record<string,unknown>:{};if(error instanceof ApiError&&error.code==='process_failed'&&details.exitCode===1&&details.signal===null&&!op.control.custodyUnknown)rejected=true;else throw error;}await checkInputs();
          assert(isDeepStrictEqual((await fs.readdir(op.dir)).sort(),[...inventory,'stinger-checkpoint-check.stdout.log','stinger-checkpoint-check.stderr.log'].sort()),'stinger_checkpoint_check_mismatch','Nonpublishing check created unexpected output.',422);
          if(rejected){const stdout=await readBounded(path.join(op.dir,'stinger-checkpoint-check.stdout.log'),LIMITS.logBytes),stderr=await readBounded(path.join(op.dir,'stinger-checkpoint-check.stderr.log'),LIMITS.logBytes);assert(stdout.length===0&&/^constant-tempo-stinger-checkpoint-v1\.[A-Za-z0-9_]+: stage=[a-z_]+, compiler_stage=[a-z_]+, published=false, allocator_leak=false\n/.test(stderr.toString('utf8')),'stinger_checkpoint_check_mismatch','Rejected native check did not provide confirmed nonpublication.',422);await writeFresh(path.join(op.dir,'stinger-checkpoint-rejection.json'),JSON.stringify({schema:'bugu.sme.web-stinger-checkpoint-rejection/v1',operationId:op.view.id,instanceId,toolSha256:config.executables.constantTempoStingerCheckpointV1!.sha256,requestSha256:sha256(requestText),planSha256:sha256(planText),capturedSeal,exitCode:1,signal:null,stdoutSha256:sha256(stdout),stderrSha256:sha256(stderr)})+'\n');op.mediaCheckPending=false;throw new ApiError(422,'stinger_checkpoint_precheck_rejected','原生预检拒绝此输入，未创建项目；原项目仍可使用，请检查输入后以新请求重试。');}
          assert(checked,'stinger_checkpoint_check_mismatch','Native check returned no result.',422);
          const checkReceipt=validateStingerCheckpointReceipt(jsonParse(checked.stdout),draft,currentPlan,planText,beforeJournalSha256,sourceHistoryActions,request,false),checkText=JSON.stringify(checkReceipt)+'\n';await writeFresh(path.join(op.dir,'stinger-checkpoint-check.json'),checkText);op.mediaCheckPending=false;
          await publication(op,'stinger-checkpoint','stinger-checkpoint-project');await phase(op,'checkpointing-stinger');const destination=path.join(op.dir,'stinger-checkpoint-project');
          const result=await invoke(op,'constantTempoStingerCheckpointV1',[...args,'--output-dir',destination],'stinger-checkpoint');await checkInputs();const receipt=jsonParse(result.stdout);
          if(receipt.schema===STINGER_CHECKPOINT_SCHEMA&&record(receipt.lineage).project_published===true)await publication(op,'stinger-checkpoint','stinger-checkpoint-project',receipt);
          validateStingerCheckpointReceipt(receipt,draft,currentPlan,planText,beforeJournalSha256,sourceHistoryActions,request,true);validateStingerCheckpointCheckPublication(checkReceipt,receipt);
          const receiptText=JSON.stringify(receipt)+'\n';await writeFresh(path.join(op.dir,'stinger-checkpoint-receipt.json'),receiptText);
          const output=await registerProject(destination,b.name);output.savedRevision=1;const next=await preview(op,output,initialPlan(output),'stinger-checkpoint-reopened');assert(next.schema===V3_DRAFT,'stinger_checkpoint_reopen_mismatch','Checkpoint changed author version.',422);validateStingerCheckpointReopened(next,draft,receipt);await validateStingerCheckpointMedia(destination,next);
          const lineage=record(receipt.lineage);for(const [file,key] of [['project.toml','after_project_sha256'],['author-spec.json','after_policy_sha256'],['source-provenance-v3.json','after_provenance_sha256'],['.sme-v3-history/journal.json','after_journal_sha256']])assert(sha256(await readBounded(path.join(destination,file),1024*1024))===lineage[key],'stinger_checkpoint_reopen_mismatch','Published output differs from its native receipt.',422);
          async function retained(root:string,dir=''):Promise<string[]>{const rows:string[]=[];for(const entry of (await fs.readdir(path.join(root,dir))).sort()){const rel=path.join(dir,entry);if(rel==='.sme-v3-history'||rel==='project.toml'||rel==='source-provenance-v3.json')continue;const st=await fs.lstat(path.join(root,rel));if(st.isDirectory())rows.push(rel+'/',...await retained(root,rel));else rows.push(rel+':'+sha256(await readBounded(path.join(root,rel),INPUT_BYTES)));}return rows;}
          assert(isDeepStrictEqual(await retained(captured),await retained(destination)),'stinger_checkpoint_retained_files','Checkpoint changed retained input files.',422);
          op.beforeCommit=async()=>{await checkInputs();await validateStingerCheckpointMedia(destination,next);assert((await scanTree(destination,INPUT_BYTES)).hash===output.seal&&sha256(await readBounded(path.join(op.dir,'stinger-checkpoint-receipt.json'),16*1024))===sha256(receiptText)&&sha256(await readBounded(path.join(op.dir,'stinger-checkpoint-check.json'),16*1024))===sha256(checkText)&&sha256(await readBounded(path.join(op.dir,'stinger-checkpoint-check.stdout.log'),LIMITS.logBytes))===sha256(checked.stdout)&&sha256(await readBounded(path.join(op.dir,'stinger-checkpoint.stdout.log'),LIMITS.logBytes))===sha256(result.stdout),'stinger_checkpoint_custody_changed','Published checkpoint evidence changed before registration.',409);};
          op.rollbackCheckpoint=()=>{projects.delete(output.id);Object.assign(s,prior);s.operationId=op.control.custodyUnknown?op.view.id:null;};
          op.commit=()=>{op.view.publication!.registered=true;projects.set(output.id,output);s.project=output;s.actions=[];s.draft=next;s.revision++;s.artifact=null;s.validation={status:'not_run',revision:s.revision,draftSha256:next.draft_sha256};op.view.project={id:output.id,name:output.name,derived:true,location:output.location};};
        });send(res,202,{operationId:id});return;
      }
      if(req.method==='POST'&&(match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/stinger-sidechain-attach$/))){
        const b=parseStingerSidechainAttachRequest(value);assert(b.instanceId===instanceId,'instance_mismatch','Checkpoint belongs to another server instance.',409);const previous=gate.existing(b.requestId,sha256(JSON.stringify({route:url,body:b})));if(previous){send(res,202,{operationId:previous});return;}
        const s=getSession(match[1]);assert(config.executables.constantTempoStingerSidechainAttachV1&&config.executables.constantTempoStingerProjectV1&&config.executables.constantTempoStingerSidechainProjectV1,'stinger_sidechain_attach_unavailable','Register the independent checkpoint and existing versioned Stinger author pins.',409);
        const plan=planFor(s);assert(plan.schema===V3_PLAN,'stinger_sidechain_attach_unavailable','Checkpoint requires explicit versioned Stinger authoring.',409);assertStingerSidechainAttachSource(snapshot(s),b,plan);
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading&&!waveformAbort,'operation_busy','Wait until active work and uploads finish.',409);
        const id=await submit('stinger-sidechain-attach',{...b},url,s,async op=>{
          const prior={...s,actions:[...s.actions]},original=s.project,draft=s.draft as DraftV3,currentPlan=planFor(s) as PlanV3,baseline=structuredClone(snapshot(s));op.heldSnapshot=baseline;assertStingerSidechainAttachSource(baseline,b,currentPlan);
          const planText=JSON.stringify(currentPlan)+'\n';
          await phase(op,'capturing-stinger');await unchanged(original);await validateStingerSidechainAttachMedia(original.path,draft);const captured=path.join(op.dir,'input-project');await captureTree(original.path,captured,INPUT_BYTES);const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash;assert(capturedSeal===original.seal,'source_changed','Captured source differs from the registered original.',409);
          const journal=await readBounded(path.join(captured,'.sme-v3-history/journal.json'),1024*1024),beforeJournalSha256=sha256(journal),sourceHistoryActions=checkpointHistoryActions(journal);
          const request=nativeStingerSidechainAttachRequest(b,draft,planText,beforeJournalSha256),requestText=JSON.stringify(request)+'\n';
          await writeFresh(path.join(op.dir,'stinger-sidechain-attach-plan.json'),planText);await writeFresh(path.join(op.dir,'stinger-sidechain-attach-request.json'),requestText);
          const intent={schema:'bugu.sme.web-stinger-sidechain-attach-intent/v1',operationId:op.view.id,instanceId,request:b,session:baseline,originalProject:{id:original.id,path:original.path,seal:original.seal},draft,plan:currentPlan,planSha256:sha256(planText),beforeJournalSha256,sourceHistoryActions,capturedSeal,nativeToolSha256:config.executables.constantTempoStingerSidechainAttachV1!.sha256};const intentText=JSON.stringify(intent)+'\n';await writeFresh(path.join(op.dir,'stinger-sidechain-attach-intent.json'),intentText);
          const checkInputs=async()=>{await unchanged(original);await validateStingerSidechainAttachMedia(original.path,draft);assert(s.project===original&&s.revision===baseline.revision&&isDeepStrictEqual(s.draft,draft)&&JSON.stringify(planFor(s))===JSON.stringify(currentPlan),'stale_draft','Checkpoint source session changed.',409);assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&sha256(await readBounded(path.join(op.dir,'stinger-sidechain-attach-plan.json'),16*1024))===sha256(planText)&&sha256(await readBounded(path.join(op.dir,'stinger-sidechain-attach-request.json'),8192))===sha256(requestText)&&sha256(await readBounded(path.join(op.dir,'stinger-sidechain-attach-intent.json'),128*1024))===sha256(intentText),'stinger_sidechain_attach_custody_changed','Frozen checkpoint inputs or intent changed.',409);};
          const args=['--project',captured,'--plan',path.join(op.dir,'stinger-sidechain-attach-plan.json'),'--request',path.join(op.dir,'stinger-sidechain-attach-request.json')];
          await phase(op,'checking-stinger');const inventory=(await fs.readdir(op.dir)).sort();op.mediaCheckPending=true;let checked:{stdout:string;stderr:string}|undefined,rejected=false;
          try{checked=await invoke(op,'constantTempoStingerSidechainAttachV1',['--check-only',...args],'stinger-sidechain-attach-check');}catch(error){const details=error instanceof ApiError&&error.details!==null&&typeof error.details==='object'?error.details as Record<string,unknown>:{};if(error instanceof ApiError&&error.code==='process_failed'&&details.exitCode===1&&details.signal===null&&!op.control.custodyUnknown)rejected=true;else throw error;}await checkInputs();
          assert(isDeepStrictEqual((await fs.readdir(op.dir)).sort(),[...inventory,'stinger-sidechain-attach-check.stdout.log','stinger-sidechain-attach-check.stderr.log'].sort()),'stinger_sidechain_attach_check_mismatch','Nonpublishing check created unexpected output.',422);
          if(rejected){const stdout=await readBounded(path.join(op.dir,'stinger-sidechain-attach-check.stdout.log'),LIMITS.logBytes),stderr=await readBounded(path.join(op.dir,'stinger-sidechain-attach-check.stderr.log'),LIMITS.logBytes);assert(stdout.length===0&&/^constant-tempo-stinger-sidechain-attach-v1\.[A-Za-z0-9_]+: stage=[a-z_]+, compiler_stage=[a-z_]+, published=false, allocator_leak=false\n/.test(stderr.toString('utf8')),'stinger_sidechain_attach_check_mismatch','Rejected native check did not provide confirmed nonpublication.',422);await writeFresh(path.join(op.dir,'stinger-sidechain-attach-rejection.json'),JSON.stringify({schema:'bugu.sme.web-stinger-sidechain-attach-rejection/v1',operationId:op.view.id,instanceId,toolSha256:config.executables.constantTempoStingerSidechainAttachV1!.sha256,requestSha256:sha256(requestText),planSha256:sha256(planText),capturedSeal,exitCode:1,signal:null,stdoutSha256:sha256(stdout),stderrSha256:sha256(stderr)})+'\n');op.mediaCheckPending=false;throw new ApiError(422,'stinger_sidechain_attach_precheck_rejected','原生预检拒绝此输入，未创建项目；原项目仍可使用，请检查输入后以新请求重试。');}
          assert(checked,'stinger_sidechain_attach_check_mismatch','Native check returned no result.',422);
          const checkReceipt=validateStingerSidechainAttachReceipt(jsonParse(checked.stdout),draft,currentPlan,planText,beforeJournalSha256,sourceHistoryActions,request,false),checkText=JSON.stringify(checkReceipt)+'\n';await writeFresh(path.join(op.dir,'stinger-sidechain-attach-check.json'),checkText);op.mediaCheckPending=false;
          await publication(op,'stinger-sidechain-attach','stinger-sidechain-attach-project');await phase(op,'checkpointing-stinger');const destination=path.join(op.dir,'stinger-sidechain-attach-project');
          const result=await invoke(op,'constantTempoStingerSidechainAttachV1',[...args,'--output-dir',destination],'stinger-sidechain-attach');await checkInputs();const receipt=jsonParse(result.stdout);
          if(receipt.schema===STINGER_SIDECHAIN_ATTACH_SCHEMA&&record(receipt.lineage).project_published===true)await publication(op,'stinger-sidechain-attach','stinger-sidechain-attach-project',receipt);
          validateStingerSidechainAttachReceipt(receipt,draft,currentPlan,planText,beforeJournalSha256,sourceHistoryActions,request,true);validateStingerSidechainAttachCheckPublication(checkReceipt,receipt);
          const receiptText=JSON.stringify(receipt)+'\n';await writeFresh(path.join(op.dir,'stinger-sidechain-attach-receipt.json'),receiptText);
          const output=await registerProject(destination,b.name);output.savedRevision=1;const next=await preview(op,output,initialPlan(output),'stinger-sidechain-attach-reopened');assert(next.schema===V3_DRAFT,'stinger_sidechain_attach_reopen_mismatch','Checkpoint changed author version.',422);validateStingerSidechainAttachReopened(next,draft,receipt);validateSidechainAttachedSource(await readBounded(path.join(captured,'project.toml'),64*1024),await readBounded(path.join(destination,'project.toml'),64*1024),request.sidechain_definition);await validateStingerSidechainAttachMedia(destination,next);
          const lineage=record(receipt.lineage);for(const [file,key] of [['project.toml','after_project_sha256'],['author-spec.json','after_policy_sha256'],['source-provenance-v3.json','after_provenance_sha256'],['.sme-v3-history/journal.json','after_journal_sha256']])assert(sha256(await readBounded(path.join(destination,file),1024*1024))===lineage[key],'stinger_sidechain_attach_reopen_mismatch','Published output differs from its native receipt.',422);
          async function retained(root:string,dir=''):Promise<string[]>{const rows:string[]=[];for(const entry of (await fs.readdir(path.join(root,dir))).sort()){const rel=path.join(dir,entry);if(rel==='.sme-v3-history'||rel==='project.toml'||rel==='source-provenance-v3.json')continue;const st=await fs.lstat(path.join(root,rel));if(st.isDirectory())rows.push(rel+'/',...await retained(root,rel));else rows.push(rel+':'+sha256(await readBounded(path.join(root,rel),INPUT_BYTES)));}return rows;}
          assert(isDeepStrictEqual(await retained(captured),await retained(destination)),'stinger_sidechain_attach_retained_files','Checkpoint changed retained input files.',422);
          op.beforeCommit=async()=>{await checkInputs();await validateStingerSidechainAttachMedia(destination,next);assert((await scanTree(destination,INPUT_BYTES)).hash===output.seal&&sha256(await readBounded(path.join(op.dir,'stinger-sidechain-attach-receipt.json'),16*1024))===sha256(receiptText)&&sha256(await readBounded(path.join(op.dir,'stinger-sidechain-attach-check.json'),16*1024))===sha256(checkText)&&sha256(await readBounded(path.join(op.dir,'stinger-sidechain-attach-check.stdout.log'),LIMITS.logBytes))===sha256(checked.stdout)&&sha256(await readBounded(path.join(op.dir,'stinger-sidechain-attach.stdout.log'),LIMITS.logBytes))===sha256(result.stdout),'stinger_sidechain_attach_custody_changed','Published checkpoint evidence changed before registration.',409);};
          op.rollbackCheckpoint=()=>{projects.delete(output.id);Object.assign(s,prior);s.operationId=op.control.custodyUnknown?op.view.id:null;};
          op.commit=()=>{op.view.publication!.registered=true;projects.set(output.id,output);s.project=output;s.actions=[];s.draft=next;s.revision++;s.artifact=null;s.validation={status:'not_run',revision:s.revision,draftSha256:next.draft_sha256};op.view.project={id:output.id,name:output.name,derived:true,location:output.location};};
        });send(res,202,{operationId:id});return;
      }
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/source-audition$/))){
        fields(value,['expectedRevision','expectedSourceSha256','expectedPlanSha256','soundId','expectedFileSha256']);const s=getSession(match[1]);
        const revision=positive(value.expectedRevision),draftHash=hashString(value.expectedSourceSha256),planHash=hashString(value.expectedPlanSha256),soundId=authored(value.soundId),fileHash=hashString(value.expectedFileSha256);
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading,'operation_busy','Wait until the active operation is complete.',409);
        assert(!waveformAbort,'source_read_busy','One source inspection can run at a time.',429);
        assert(s.revision===revision&&s.draft.draft_sha256===draftHash&&s.draft.plan_sha256===planHash,'stale_revision','The original-source audition view is stale.',409);
        assert(s.draft.schema===V3_DRAFT&&supportsMediaCatalog(s.draft),'source_audition_unsupported','Only ordinary, exit-Cue and explicitly versioned constant-tempo Stinger V3 music sources are supported.',409);
        const project=s.project,draft=s.draft,controller=new AbortController();waveformAbort=controller;
        const abort=()=>controller.abort(),timer=setTimeout(()=>{abort();if(res.headersSent)res.destroy();},WAVEFORM_LIMITS.timeoutMs);res.once('close',abort);
        const check=()=>assert(!controller.signal.aborted&&!closing&&sessions.get(s.id)===s&&s.project===project&&s.revision===revision&&s.draft===draft&&!gate.active&&!gate.poisoned,'stale_revision','The original-source audition was cancelled or changed.',409);
        try {await unchanged(project);check();const bytes=await readSourceAudition(project.path,draft,soundId,fileHash,check);await unchanged(project);check();
          res.writeHead(200,{'Content-Type':'audio/wav','Content-Length':bytes.length,'X-Bugu-Source-Sha256':fileHash});
          // Keep source-read custody until the bounded response has actually
          // flushed or the client has disconnected, not just until res.end().
          await new Promise<void>(resolve=>{if(res.destroyed){resolve();return;}const done=()=>{res.off('close',done);res.off('error',done);resolve();};res.once('close',done);res.once('error',done);res.end(bytes,done);});
        }finally{clearTimeout(timer);res.off('close',abort);if(waveformAbort===controller)waveformAbort=null;}return;
      }
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/media-catalog$/))){
        fields(value,['expectedRevision','expectedSourceSha256','expectedPlanSha256']);const s=getSession(match[1]);
        const revision=positive(value.expectedRevision),draftHash=hashString(value.expectedSourceSha256),planHash=hashString(value.expectedPlanSha256);
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading,'operation_busy','Wait until the active operation is complete.',409);
        assert(!waveformAbort,'source_read_busy','One source inspection can run at a time.',429);
        assert(s.revision===revision&&s.draft.draft_sha256===draftHash&&s.draft.plan_sha256===planHash,'stale_revision','The source catalog view is stale.',409);
        assert(s.draft.schema===V3_DRAFT&&supportsMediaCatalog(s.draft),'media_catalog_unsupported','Only ordinary, exit-Cue and explicitly versioned constant-tempo Stinger V3 music catalogs are supported.',409);
        const project=s.project,draft=s.draft,controller=new AbortController();waveformAbort=controller;
        const abort=()=>controller.abort(),timer=setTimeout(abort,WAVEFORM_LIMITS.timeoutMs);res.once('close',abort);
        const check=()=>assert(!controller.signal.aborted&&!closing&&sessions.get(s.id)===s&&s.project===project&&s.revision===revision&&s.draft===draft&&!gate.active&&!gate.poisoned,'stale_revision','The source catalog read was cancelled or changed.',409);
        try {await unchanged(project);check();const catalog=await readMediaCatalog(project.path,draft,check);await unchanged(project);check();
          send(res,200,{schema:'bugu.sme.media-catalog/v1',projectId:project.id,sessionId:s.id,revision,draftSha256:draftHash,planSha256:planHash,baseProjectSha256:draft.base_project_sha256,authoritySha256:draft.authority_sha256,licenseScope:'user_declarations_not_independently_verified',...catalog});
        }finally{clearTimeout(timer);res.off('close',abort);if(waveformAbort===controller)waveformAbort=null;}return;
      }
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/waveform$/))){
        fields(value,['layerId','expectedRevision','expectedSourceSha256']);const s=getSession(match[1]);const revision=positive(value.expectedRevision),draftHash=hashString(value.expectedSourceSha256),layerId=authored(value.layerId);
        assert(!closing&&!gate.active&&!gate.poisoned&&!uploadReading&&!preparationDownloadReading&&!draftDownloadReading,'operation_busy','Wait until the active engine operation is complete.',409);
        assert(!waveformAbort,'waveform_busy','One source waveform can be read at a time.',429);
        assert(s.revision===revision&&s.draft.draft_sha256===draftHash,'stale_revision','The selected source view is stale.',409);
        assert(s.draft.schema!==V3_DRAFT||(s.draft.fixed_meter===undefined&&s.draft.fixed_meter_edit===undefined),'unsupported_waveform_profile','Fixed-meter source inspection is not enabled in this profile.',409);
        const groups=s.draft.schema===V3_DRAFT?s.draft.states:s.draft.scenes;const layer=groups.flatMap(group=>group.layers).find(layer=>layer.id===layerId);assert(layer,'unknown_layer','Select an existing source track.',404);
        const project=s.project,file=path.join(project.path,layer.path);assert(within(project.path,file),'unsafe_path','Audio must remain in its registered project.',422);
        const controller=new AbortController();waveformAbort=controller;const abort=()=>controller.abort();const timer=setTimeout(abort,WAVEFORM_LIMITS.timeoutMs);res.once('close',abort);
        try{
          await unchanged(project);assert(!controller.signal.aborted,'waveform_cancelled','Source waveform reading was cancelled.',409);
          const envelope=await readSourceEnvelope(file,controller.signal);await unchanged(project);
          assert(!controller.signal.aborted&&!closing,'waveform_cancelled','Source waveform reading was cancelled.',409);
          assert(sessions.get(s.id)===s&&s.project===project&&s.revision===revision&&s.draft.draft_sha256===draftHash&&!gate.active&&!gate.poisoned,'stale_revision','The source view changed while reading.',409);
          send(res,200,{schema:'bugu.sme.source-waveform/v1',sessionId:s.id,revision,draftSha256:draftHash,layerId:layer.id,soundId:layer.sound_id,relativePath:layer.path,...envelope});
        }finally{clearTimeout(timer);res.off('close',abort);if(waveformAbort===controller)waveformAbort=null;}return;
      }
      if((match=url.match(/^\/api\/operations\/([a-f0-9-]{36})\/graph-edge-live-command$/))){
        const raw=fields(value,['requestId','instanceId','expectedRevision','artifactId','edgeId']);const body={requestId:identity(raw.requestId),instanceId:identity(raw.instanceId),expectedRevision:positive(raw.expectedRevision),artifactId:identity(raw.artifactId),edgeId:graphLiveLabel(raw.edgeId)};
        const op=operations.get(match[1]);assert(op?.graphControl&&op.view.graphLive,'not_found','Unknown graph Live operation.',404);
        // Exact already-owned retries are readbacks even after terminal closure.
        if(!op.view.graphLive.command)assert(!closing&&!op.finalizing&&op.view.status==='running'&&!op.control.cancelRequested&&gate.active===op.view.id&&!gate.poisoned,'graph_live_closed','The graph Live command slot is closed.',409);
        send(res,202,await op.graphControl.command(body));return;
      }
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/graph-edge-live$/))){
        const raw=fields(value,['requestId','instanceId','expectedRevision','edgeId']);
        const body={requestId:identity(raw.requestId),instanceId:identity(raw.instanceId),expectedRevision:positive(raw.expectedRevision),edgeId:graphLiveLabel(raw.edgeId)};
        assert(body.instanceId===instanceId,'live_instance_mismatch','Live admission belongs to another server instance.',409);
        const previous=gate.existing(body.requestId as string,sha256(JSON.stringify({route:url,body})));if(previous){send(res,202,{operationId:previous,instanceId});return;}
        const s=getSession(match[1]);
        assert(config.executables.graphEdgeLiveV1,'live_unavailable','Register the separately pinned graph-edge Live executable first.',409);
        assert(s.artifact?.draftAudition===undefined,'draft_audition_not_live','Current-draft audition audio cannot be used for Live.',409);
        assert(s.draft.schema===V3_DRAFT&&!s.draft.dirty&&!s.draft.constant_tempo&&!s.draft.fixed_meter&&!s.draft.cue_timing&&!s.draft.stinger_overlay&&!s.draft.fixed_sidechain,'live_profile_unsupported','This separate Live slice requires a saved ordinary 120 BPM 4/4 V3 graph.',409);
        assert(body.expectedRevision===s.revision,'stale_revision','Live revision changed.',409);
        const draft=s.draft,selected=draft.edges.find(e=>e.id===body.edgeId);assert(selected&&selected.from===draft.initial_state,'graph_live_edge','Select one authored initial-state outgoing edge.',409);
        const used=draft.states.flatMap(st=>st.layers.map(l=>l.sound_id));assert(new Set(used).size===used.length,'graph_live_sources','This Live profile requires uniquely assigned source sounds.',409);
        const artifact=s.artifact&&artifacts.get(s.artifact.id);assert(artifact,'live_build_required','Build this saved revision before starting single-edge graph Live audio.',409);
        const build=operations.get(artifact.operationId);assertCurrentArtifact(artifact.view,snapshot(s),build?.view);
        const revision=s.revision,artifactId=artifact.view.id,bundleSha256=graphLiveBuildSeal(artifact.view,artifact.runtimeBundle);
        assert(bundleSha256,'live_bundle_changed','The current Build has no bound Live bundle identity.',409);
        const edgeNativeId=graphMusicId(selected.id),sourceNativeId=graphMusicId(selected.from),targetNativeId=graphMusicId(selected.to);
        const id=await submit('graph-edge-live',body,url,s,async op=>{
          await phase(op,'live-admitted');const response=await op.live!.wait();requireOperationNotCancelled(op.control);
          await phase(op,'live-preparing');
          assert(sessions.get(s.id)===s&&s.revision===revision&&s.artifact?.id===artifactId,'stale_revision','The admitted Live session or Build changed.',409);
          assertCurrentArtifact(artifact.view,snapshot(s),build?.view);
          const bundle=path.join(build!.dir,'bundle');await unchanged(s.project);requireOperationNotCancelled(op.control);
          assert(bundleSha256&&(await scanTree(bundle,INPUT_BYTES)).hash===bundleSha256,'live_bundle_changed','The compiled live bundle no longer matches this build.',409);
          const frozen=path.join(op.dir,'bundle');await captureTree(bundle,frozen,INPUT_BYTES);requireOperationNotCancelled(op.control);
          assert((await scanTree(frozen,INPUT_BYTES)).hash===bundleSha256,'live_bundle_changed','The captured live bundle changed.',409);
          await writeFresh(path.join(op.dir,'live-input.json'),JSON.stringify({requestId:body.requestId,instanceId,sessionId:s.id,revision,artifactId,bundleSha256})+'\n');
          const names=['bank.smebank','scene-policy.json','scene-script.json','preview-provenance.json','manifest.json'] as const;
          assert(JSON.stringify((await fs.readdir(frozen)).sort())===JSON.stringify([...names].sort()),'graph_live_bundle','Unexpected bundle inventory.',409);
          const files={} as Record<typeof names[number],Buffer>;for(const name of names)files[name]=await readBounded(path.join(frozen,name),name==='bank.smebank'?16*1024*1024:64*1024);
          validateV3Bundle(jsonParse((await readBounded(path.join(build!.dir,'build-v3.stdout.log'),256*1024)).toString('utf8')),draft,files);
          const manifest=jsonParse(files['manifest.json'].toString('utf8'));
          assert(manifest.initial_state_id===sourceNativeId&&Array.isArray(manifest.edges)&&manifest.edges.some((e:any)=>e.id===edgeNativeId&&e.from===sourceNativeId&&e.to===targetNativeId),'graph_live_mapping','Authored edge identity differs from the verified complete bundle.',409);
          await phase(op,'live-streaming');
          const result=await streamGraphEdgeLive(config.executables.graphEdgeLiveV1!,frozen,op.dir,response,op.live!.abort.signal,op.graphControl!);
          const {events,...native}=result;op.view.graphLive!.native=native;
          op.control.custodyUnknown=unresolvedLiveCustody(result);
          op.view.diagnostics.push({code:result.reason,message:!result.nativeStarted?'Native playback was not started.':result.cleanupComplete&&result.processReaped?'Native cleanup and process exit were confirmed.':'Native cleanup or process exit was not confirmed; preserve all evidence.'});
          requireLiveOutcome(result,op.control.cancelRequested);
        },INPUT_BYTES+128*1024,op=>{
          const now=Date.now();op.live=new LiveAdmission(now);
          op.view.graphLive={schema:'bugu.sme.graph-edge-live-operation/v1',edgeId:selected.id,sourceStateId:selected.from,targetStateId:selected.to,edgeNativeId,sourceNativeId,targetNativeId,started:false,command:null,requestId:body.requestId,instanceId,revision,artifactId,buildOperationId:build!.view.id,bundleSha256,admittedAt:new Date(now).toISOString(),expiresAt:op.live.expiresAt,consumedAt:null,native:null};
          op.graphControl=new GraphEdgeControl(op.view.graphLive,op.dir,()=>{op.control.custodyUnknown=true;op.live!.stop('cancelled');});
          op.control.terminate=reason=>{op.graphControl!.stop();op.live!.stop(reason==='server_shutdown'?'server_shutdown':'cancelled');};
        });send(res,202,{operationId:id,instanceId});return;
      }
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/live$/))){
        const raw=fields(value,['requestId','instanceId','expectedRevision']);
        const body={requestId:identity(raw.requestId),instanceId:identity(raw.instanceId),expectedRevision:positive(raw.expectedRevision)};
        assert(body.instanceId===instanceId,'live_instance_mismatch','Live admission belongs to another server instance.',409);
        const previous=gate.existing(body.requestId as string,sha256(JSON.stringify({route:url,body})));if(previous){send(res,202,{operationId:previous,instanceId});return;}
        const s=getSession(match[1]);
        assert(config.executables.initialLive,'live_unavailable','Register the pinned initial-only live executable first.',409);
        assert(s.artifact?.draftAudition===undefined,'draft_audition_not_live','Current-draft audition audio cannot be used for Live.',409);
        assert(s.draft.schema==='bugu.sme.web-draft/v1','live_profile_unsupported','Live supports only the original fixed four-scene profile; no V2/V3 or graph transitions.',409);
        const artifact=s.artifact&&artifacts.get(s.artifact.id);assert(artifact,'live_build_required','Build this saved revision before starting initial-only live audio.',409);
        const build=operations.get(artifact.operationId);assertCurrentArtifact(artifact.view,snapshot(s),build?.view);
        const revision=s.revision,artifactId=artifact.view.id,bundleSha256=artifact.bundleSha256;
        assert(bundleSha256,'live_bundle_changed','The current Build has no bound Live bundle identity.',409);
        const id=await submit('initial-live',body,url,s,async op=>{
          await phase(op,'live-admitted');const response=await op.live!.wait();requireOperationNotCancelled(op.control);
          await phase(op,'live-preparing');
          assert(sessions.get(s.id)===s&&s.revision===revision&&s.artifact?.id===artifactId,'stale_revision','The admitted Live session or Build changed.',409);
          assertCurrentArtifact(artifact.view,snapshot(s),build?.view);
          const bundle=path.join(build!.dir,'bundle');await unchanged(s.project);requireOperationNotCancelled(op.control);
          assert(bundleSha256&&(await scanTree(bundle,INPUT_BYTES)).hash===bundleSha256,'live_bundle_changed','The compiled live bundle no longer matches this build.',409);
          const frozen=path.join(op.dir,'bundle');await captureTree(bundle,frozen,INPUT_BYTES);requireOperationNotCancelled(op.control);
          assert((await scanTree(frozen,INPUT_BYTES)).hash===bundleSha256,'live_bundle_changed','The captured live bundle changed.',409);
          await writeFresh(path.join(op.dir,'live-input.json'),JSON.stringify({requestId:body.requestId,instanceId,sessionId:s.id,revision,artifactId,bundleSha256})+'\n');
          await phase(op,'live-streaming');
          const result=await streamLive(config.executables.initialLive!,frozen,op.dir,response,op.live!.abort.signal);
          const {events,...native}=result;op.view.live!.native=native;
          op.control.custodyUnknown=unresolvedLiveCustody(result);
          op.view.diagnostics.push({code:result.reason,message:!result.nativeStarted?'Native playback was not started.':result.cleanupComplete&&result.processReaped?'Native cleanup and process exit were confirmed.':'Native cleanup or process exit was not confirmed; preserve all evidence.'});
          requireLiveOutcome(result,op.control.cancelRequested);
        },INPUT_BYTES+128*1024,op=>{
          const now=Date.now();op.live=new LiveAdmission(now);
          op.view.live={schema:'bugu.sme.initial-live-operation/v1',requestId:body.requestId,instanceId,revision,artifactId,buildOperationId:build!.view.id,bundleSha256,admittedAt:new Date(now).toISOString(),expiresAt:op.live.expiresAt,consumedAt:null,native:null};
          op.control.terminate=reason=>op.live!.stop(reason==='server_shutdown'?'server_shutdown':'cancelled');
        });send(res,202,{operationId:id,instanceId});return;
      }
      if(url==='/api/recovery/preparations/restore'){
        const body=fields(value,['candidateId','catalogFingerprint','requestId','instanceId']);
        assert(body.instanceId===instanceId,'preparation_instance_mismatch','Restore belongs to another server instance.',409);
        const candidateId=identity(body.candidateId),fingerprint=hashString(body.catalogFingerprint),candidate=restart?.preparations.get(candidateId),view=diskRecovery?.preparations?.find(c=>c.id===candidateId);
        assert(restart&&candidate&&view&&fingerprint===restart.fingerprint,'recovery_unavailable','Preparation recovery candidate or catalog is unavailable.',409);
        assert(!view.blocked&&diskRecovery?.status==='available','recovery_unresolved','Prior custody remains unresolved.',409);
        assert(config.executables.prepareWavV1?.sha256===candidate.receipt.toolSha256,'preparation_tool_changed','Recovery requires the same trusted preparation executable SHA-256.',409);
        const catalog=restart;const id=await submit('restore-preparation',body,url,undefined,async op=>{
          await phase(op,'verifying-prior-preparation');await verifyCatalog(catalog);const before=(await scanTree(catalog.root,LIMITS.workBytes)).hash;
          const prior=await verifyPreparationEvidence(candidate.root,candidate),f=await readPreparationFiles(candidate.root);
          const result=await invoke(op,'prepareWavV1',['verify',path.join(candidate.root,'inputs/request.json'),'--prepared',path.join(candidate.root,'prepared')],'restore-wav-verify');
          const native=Buffer.from(result.stdout);validatePreparationNativeResult(native,'verify',f.request,f.original,f.wav,f.manifest);await writeFresh(path.join(op.dir,'restore-verify-result.json'),native);
          await verifyCatalog(catalog);await verifyPreparationEvidence(candidate.root,candidate);assert((await scanTree(catalog.root,LIMITS.workBytes)).hash===before,'recovery_changed','Prior owner changed during read-only verification.',409);
          const receipt=Buffer.from(JSON.stringify({schema:'bugu.sme.wav-preparation-restore/v1',operationId:op.view.id,instanceId,candidateId,catalogFingerprint:fingerprint,sourceReceiptSha256:prior.receiptSha256,toolSha256:config.executables.prepareWavV1!.sha256,verifyResultSha256:sha256(native),sourceTreeSha256:before})+'\n');await writeFresh(path.join(op.dir,'preparation-restore-receipt.json'),receipt);
          const resultView=preparationView(prior,randomUUID(),true);op.commit=()=>{preparations.set(resultView.id,{view:resultView,evidence:prior,operationId:op.view.id,catalog,restoreReceiptSha256:sha256(receipt),restoreVerifySha256:sha256(native)});op.view.wavPreparation=resultView;};
        });send(res,202,{operationId:id});return;
      }
      if(url==='/api/recovery/restore'){
        const b=fields(value,['candidateId','requestId']);const candidateId=identity(b.candidateId);
        const candidate=restart?.candidates.get(candidateId);const view=diskRecovery?.candidates.find(c=>c.id===candidateId);
        assert(restart&&candidate&&view,'recovery_unavailable','This recovery candidate is unavailable.',409);
        assert(!view.blocked&&diskRecovery?.status==='available','recovery_unresolved','Prior process or operation custody remains unresolved. No replay or publication was started.',409);
        const catalog=restart;
        const id=await submit('open',b,url,undefined,async op=>{
          assert(sessions.size<LIMITS.sessions,'session_limit','At most eight sessions are supported.',409);
          await verifyCatalog(catalog);
          const old=candidate.project;
          const registered=[...projects.values()].find(p=>!p.derived&&p.path===old.path);
          if(!old.derived)assert(registered&&registered.seal===old.seal&&registered.baseHash===old.baseHash&&registered.planSchema===old.planSchema,'recovery_source_conflict','The original project is not registered unchanged. Inspect the old draft before proceeding.',409);
          await safeExisting(old.path,'directory');
          assert((await scanTree(old.path,INPUT_BYTES)).hash===old.seal,'recovery_source_conflict','Recovery source files changed. No draft was imported.',409);
          if(old.derived)assert(projects.size<32,'project_limit','This launch reached its registered project limit.',409);
          const copy=path.join(op.dir,'recovered-project');
          if(old.derived)await captureTree(old.path,copy,INPUT_BYTES);
          const project:Project=old.derived?{...old,id:randomUUID(),path:copy,location:path.relative(workRoot,copy),...await projectIdentity(copy)}:{...registered!};
          assert(await projectPlanSchema(project.path)===old.planSchema&&candidate.plan.schema===old.planSchema,'recovery_source_conflict','Persisted capability version does not match the protected source.',409);
          if(candidate.plan.schema===V3_PLAN){assert(project.policyHash===candidate.plan.expected_policy_sha256&&project.authorityHash===candidate.plan.expected_provenance_sha256,'recovery_source_conflict','V3 policy or saved history changed.',409);project.savedRevision=candidate.plan.expected_revision;}
          const draft=await preview(op,project,candidate.plan,'recovery-preview');
          assert(draft.draft_sha256===candidate.draftHash&&draft.dirty===candidate.dirty&&draft.generation===candidate.generation,'recovery_draft_conflict','Replayed draft does not match its persisted identity.',409);
          if(draft.schema===V3_DRAFT)assert(candidate.v3&&JSON.stringify(v3RecoveryBinding(draft))===JSON.stringify(candidate.v3),'recovery_draft_conflict','V3 graph, route, policy or undo/redo history changed during native replay.',409);
          await verifyCatalog(catalog);await unchanged(project);
          assert((await scanTree(old.path,INPUT_BYTES)).hash===old.seal,'recovery_source_conflict','Recovery source changed during verification.',409);
          const restored:Session={id:randomUUID(),project,revision:1,actions:candidate.plan.schema===V3_PLAN?candidate.plan.actions:candidate.plan.actions.slice(0,-1),draft,validation:{status:'not_run',revision:1,draftSha256:draft.draft_sha256},artifact:null,operationId:op.view.id};
          op.commit=()=>{if(project.derived)projects.set(project.id,project);sessions.set(restored.id,restored);op.session=restored;op.view.sessionId=restored.id;};
        });send(res,202,{operationId:id});return;
      }
      if(url==='/api/sessions'){
        const b=fields(value,['projectId','requestId']);const project=projects.get(identity(b.projectId));assert(project,'not_found','Unknown registered project.',404);
        const id=await submit('open',b,url,undefined,async op=>{assert(sessions.size<LIMITS.sessions,'session_limit','At most eight sessions are supported.',409);const draft=await preview(op,project,initialPlan(project));const s:Session={id:randomUUID(),project,revision:1,actions:[],draft,validation:{status:'not_run',revision:1,draftSha256:draft.draft_sha256},artifact:null,operationId:op.view.id};op.commit=()=>{sessions.set(s.id,s);op.session=s;op.view.sessionId=s.id;};});send(res,202,{operationId:id});return;
      }
      if((match=url.match(/^\/api\/projects\/([A-Za-z0-9_-]+)\/authored-init$/))){
        const b=fields(value,['requestId','instanceId','expectedProjectSha256','expectedPolicySha256','policyPath','name','acknowledgeNewHistory']);
        assert(b.instanceId===instanceId&&b.acknowledgeNewHistory===true,'authored_init_ack','Confirm a new history in this server instance.',409);
        const original=projects.get(identity(match[1]));assert(original,'not_found','Unknown registered raw project.',404);
        const policyPath=authoredPolicyPath(b.policyPath),name=displayName(b.name);hashString(b.expectedProjectSha256);hashString(b.expectedPolicySha256);
        assert(config.executables.authoredSceneProjectV1,'authored_tool_unavailable','Register the pinned authored scene author.',409);
        const id=await submit('authored-init',b,url,undefined,async op=>{
          assert(sessions.size<LIMITS.sessions&&projects.size<32,'project_limit','No capacity for another authored copy.',409);
          await unchanged(original);assert(original.baseHash===b.expectedProjectSha256,'stale_project','Raw project identity changed.',409);
          for(const file of ['author-spec.json','source-provenance-v3.json','.sme-v3-history']){let absent=false;try{await fs.lstat(path.join(original.path,file));}catch(e){if((e as NodeJS.ErrnoException).code==='ENOENT')absent=true;else throw e;}assert(absent,'authored_init_existing_authority','Init requires raw source without existing author history.',409);}
          const policyBytes=await readBounded(path.join(original.path,policyPath),16*1024);parseAuthoredScenePolicy(policyBytes.toString('utf8'));assert(sha256(policyBytes)===b.expectedPolicySha256,'stale_policy','Raw policy identity changed.',409);
          const captured=path.join(op.dir,'input-project'),destination=path.join(op.dir,'authored-project');await captureTree(original.path,captured,INPUT_BYTES);const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash;assert(capturedSeal===original.seal,'authored_init_custody_changed','Raw source changed during capture.',409);
          const intent={schema:'bugu.sme.web-authored-init-intent/v1',operationId:op.view.id,instanceId,request:b,source:{id:original.id,path:original.path,seal:original.seal},capturedSeal,toolSha256:config.executables.authoredSceneProjectV1!.sha256};
          const intentText=JSON.stringify(intent)+'\n';await writeFresh(path.join(op.dir,'authored-init-intent.json'),intentText);await publication(op,'authored-init','authored-project');
          const result=await invoke(op,'authoredSceneProjectV1',['--operation','init','--project',captured,'--policy',policyPath,'--output-dir',destination],'authored-init');
          const receipt=jsonParse(result.stdout);if(receipt.project_published===true)await publication(op,'authored-init','authored-project',receipt);
          fields(receipt,['schema','original_modified','draft_saved','compile_validation','runtime_qualified','project_published','before_project_sha256','after_project_sha256','policy_sha256','plan_sha256','final_revision','generation']);
          assert(receipt.original_modified===false&&receipt.draft_saved===true&&receipt.schema==='bugu.sme.authored-scene-edit-project-result/v1'&&receipt.compile_validation==='authored_scene_inner'&&receipt.runtime_qualified===false&&receipt.project_published===true&&receipt.before_project_sha256===original.baseHash&&receipt.after_project_sha256===original.baseHash&&receipt.policy_sha256===b.expectedPolicySha256&&receipt.final_revision===1&&receipt.generation===0,'authored_init_receipt','Native init receipt differs from the captured source.',422);hashString(receipt.plan_sha256);
          const receiptText=JSON.stringify(receipt)+'\n';await writeFresh(path.join(op.dir,'authored-init-receipt.json'),receiptText);
          const output=await registerProject(destination,name);output.savedRevision=1;assert(receipt.plan_sha256===sha256(JSON.stringify(initialPlan(output))),'authored_init_plan','Native init empty plan differs from reopened authority.',422);const next=await preview(op,output,initialPlan(output),'authored-init-reopened');
          assert(next.schema===V3_DRAFT&&supportsAuthoredTimingEdit(next)&&next.document_revision===1&&next.generation===0&&!next.dirty&&!next.can_undo&&!next.can_redo&&next.base_project_sha256===original.baseHash&&next.policy_sha256===b.expectedPolicySha256,'authored_init_reopen','New authored copy failed native reopen.',422);
          async function retained(root:string,dir=''):Promise<string[]>{const rows:string[]=[];for(const entry of (await fs.readdir(path.join(root,dir))).sort()){const rel=path.join(dir,entry);if(rel==='author-spec.json'||rel==='source-provenance-v3.json'||rel==='.sme-v3-history')continue;const st=await fs.lstat(path.join(root,rel));if(st.isDirectory())rows.push(rel+'/',...await retained(root,rel));else rows.push(rel+':'+sha256(await readBounded(path.join(root,rel),INPUT_BYTES)));}return rows;}
          assert(isDeepStrictEqual(await retained(captured),await retained(destination)),'authored_init_retained','Init changed original source or retained media.',422);
          const created:Session={id:randomUUID(),project:output,revision:1,actions:[],draft:next,validation:{status:'passed',revision:1,draftSha256:next.draft_sha256,operationId:op.view.id},artifact:null,operationId:op.view.id};
          op.beforeCommit=async()=>{await unchanged(original);assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&(await scanTree(destination,INPUT_BYTES)).hash===output.seal&&sha256(await readBounded(path.join(op.dir,'authored-init-intent.json'),128*1024))===sha256(intentText)&&sha256(await readBounded(path.join(op.dir,'authored-init-receipt.json'),16*1024))===sha256(receiptText),'authored_init_custody_changed','Authored init evidence changed before registration.',409);};
          op.rollbackCheckpoint=()=>{projects.delete(output.id);sessions.delete(created.id);op.view.sessionId=null;delete op.view.session;op.session=undefined;};
          op.commit=()=>{op.view.publication!.registered=true;projects.set(output.id,output);sessions.set(created.id,created);op.session=created;op.view.sessionId=created.id;op.view.project={id:output.id,name,derived:true,location:output.location};};
        });send(res,202,{operationId:id});return;
      }
      if(url==='/api/projects/create'){
        const {body:b,recipeId,name,profile}=parseCreateRequest(value);const recipe=recipes.get(recipeId);assert(recipe,'not_found','Unknown registered recipe.',404);
        if(profile!=='recipe')assert(config.executables.projectV3,'v3_tool_unavailable','Register the pinned V3 project executable before creating graph projects.',409);
        const id=await submit('create',b,url,undefined,async op=>{
          assert(sessions.size<LIMITS.sessions,'session_limit','At most eight sessions are supported.',409);assert(projects.size<32,'project_limit','This launch reached its registered project limit.',409);
          await recipeUnchanged(recipe);await captureTree(recipe.root,path.join(op.dir,'input-recipe'),INPUT_BYTES);
          await createCapturedRecipe(op,path.basename(recipe.path),name,profile,()=>recipeUnchanged(recipe));
        },profile==='recipe'?RESERVATION.create:GRAPH_CREATE_RESERVATION);send(res,202,{operationId:id});return;
      }
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/inspect-runtime$/))){
        const s=getSession(match[1]),b=fields(value,['requestId','expectedRevision','artifactId','expectedSourceSha256','expectedPolicySha256']);
        const previous=gate.existing(identity(b.requestId),sha256(JSON.stringify({route:url,body:b})));if(previous){send(res,202,{operationId:previous});return;}
        const a=s.artifact&&artifacts.get(s.artifact.id);assert(a&&a.runtimeBundle,'inspection_build_required','Run saved ordinary/Cue V3 Build before inspecting its execution timeline.',409);const build=operations.get(a.operationId);assert(build&&!build.finalizing,'stale_artifact','Build finalization is incomplete.',409);runtimeBinding(snapshot(s),a.view,build.view,b);
        const id=await submit('inspect-runtime',b,url,s,async op=>{
          const check=()=>requireOperationNotCancelled(op.control);await phase(op,'checking-runtime-timeline');await unchanged(s.project);runtimeBinding(snapshot(s),a.view,build.view,b);await runtimeBuildUnchanged(a,check);
          assert(a.runtimeBundle!.projectV3Sha256===config.executables.projectV3?.sha256&&a.runtimeBundle!.runtimeV3Sha256===config.executables.runtimeV3?.sha256,'runtime_timeline_unavailable','Saved Build tool identities do not match this launch.',409);
          const review=await readRuntimeTimeline({evidence:a.runtimeBundle!,artifact:a.view,sessionId:s.id,revision:s.revision,check});await phase(op,'checking-timeline-report');
          const bytes=Buffer.from(JSON.stringify(review,null,2)+'\n');assert(bytes.length<=RUNTIME_TIMELINE_LIMITS.reviewBytes,'runtime_timeline_limit','Runtime timeline exceeds the retained report bound.',409);const reviewPath=path.join(op.dir,'runtime-timeline.json');await writeFresh(reviewPath,bytes);
          const verify=async()=>{check();runtimeBinding(snapshot(s),a.view,build.view,b);await unchanged(s.project);await runtimeBuildUnchanged(a,check);const current=await readRuntimeTimeline({evidence:a.runtimeBundle!,artifact:a.view,sessionId:s.id,revision:s.revision,check});assert(isDeepStrictEqual(current,review)&&(await readBounded(reviewPath,RUNTIME_TIMELINE_LIMITS.reviewBytes)).equals(bytes),'runtime_timeline_changed','Saved timeline inspection evidence changed.',409);check();};
          op.beforeCommit=async()=>{await verify();assert(Buffer.byteLength(JSON.stringify({...op.view,runtimeTimeline:review,session:snapshot(s)},null,2)+'\n')<=RUNTIME_TIMELINE_LIMITS.operationBytes,'runtime_timeline_limit','Timeline and session exceed the retained operation envelope bound.',409);};
          op.commit=()=>{op.view.runtimeTimeline=review;op.checkTimelineRead=async()=>{assert(op.view.status==='succeeded'&&op.view.receiptStatus==='persisted'&&!op.finalizing&&!op.control.custodyUnknown&&!op.control.cancelRequested,'runtime_timeline_unavailable','Timeline has no persisted successful receipt.',409);await verify();assert((await readBounded(path.join(op.dir,'operation.json'),128*1024)).equals(Buffer.from(JSON.stringify(op.view,null,2)+'\n')),'runtime_timeline_changed','Persisted timeline inspection operation changed.',409);};};
        });send(res,202,{operationId:id});return;
      }
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/inspect-build$/))){
        const s=getSession(match[1]),b=fields(value,['requestId','expectedRevision','artifactId','expectedSourceSha256','expectedPolicySha256']);
        const previous=gate.existing(identity(b.requestId),sha256(JSON.stringify({route:url,body:b})));if(previous){send(res,202,{operationId:previous});return;}
        const a=s.artifact&&artifacts.get(s.artifact.id);assert(a&&a.runtimeBundle,'inspection_build_required','Run saved ordinary/Cue Build before inspecting stored bank quality.',409);const build=operations.get(a.operationId);assert(build&&!build.finalizing,'stale_artifact','Build finalization is incomplete.',409);runtimeBinding(snapshot(s),a.view,build.view,b);
        const id=await submit('inspect-build',b,url,s,async op=>{
          const check=()=>requireOperationNotCancelled(op.control);await phase(op,'checking-build-quality');await unchanged(s.project);const current=snapshot(s);runtimeBinding(current,a.view,build.view,b);await runtimeBuildUnchanged(a,check);
          const files=await readVerifiedRuntimeBundle(a.runtimeBundle!,a.view,check),catalog=await readMediaCatalog(s.project.path,current.draft,check),bank=files['bank.smebank'],bankPath=path.join(op.dir,'bank.smebank');
          await writeFresh(bankPath,bank);const bankSha256=sha256(bank);check();await phase(op,'inspecting-bank');
          const inspected=await invoke(op,'author',['--diagnostics-json','inspect-diagnostics.json','inspect','bank.smebank'],'inspect-bank');check();
          const raw=Buffer.from(inspected.stdout);assert(raw.length<=2*1024*1024,'quality_report_limit','Native bank inspection exceeds the bounded report limit.',409);
          const rawPath=path.join(op.dir,'inspect-bank.stdout.log'),diagnosticPath=path.join(op.dir,'inspect-diagnostics.json'),diagnosticBytes=await readBounded(diagnosticPath,64*1024),diagnostic=jsonParse(diagnosticBytes.toString('utf8'));
          assert(diagnostic.schema_version===1&&diagnostic.command==='inspect'&&diagnostic.success===true&&diagnostic.project_id===null&&diagnostic.project_hash===null&&Array.isArray(diagnostic.diagnostics)&&diagnostic.diagnostics.length===1&&record(diagnostic.diagnostics[0]).code==='author.BankInspected'&&Array.isArray(diagnostic.outputs)&&diagnostic.outputs.length===0,'quality_inspection_failed','Native inspector did not report successful bank loading.',422);
          await phase(op,'checking-quality-report');const review=projectBuildQuality(raw,{draft:a.runtimeBundle!.draft,artifact:a.view,bundleFiles:files,catalog,revision:s.revision,sessionId:s.id,inspectorSha256:config.executables.author.sha256,bundleSha256:a.runtimeBundle!.bundleSha256});
          const reviewBytes=Buffer.from(JSON.stringify(review,null,2)+'\n');assert(reviewBytes.length<=80*1024,'quality_report_limit','Quality projection exceeds its retained receipt bound.',409);const reviewPath=path.join(op.dir,'quality-review.json');await writeFresh(reviewPath,reviewBytes);
          const verify=async()=>{check();runtimeBinding(snapshot(s),a.view,build.view,b);await unchanged(s.project);await runtimeBuildUnchanged(a,check);assert(sha256(await readBounded(bankPath,16*1024*1024))===bankSha256&&sha256(await readBounded(rawPath,2*1024*1024))===sha256(raw)&&sha256(await readBounded(diagnosticPath,64*1024))===sha256(diagnosticBytes)&&(await readBounded(reviewPath,80*1024)).equals(reviewBytes),'quality_report_changed','Captured bank or inspection evidence changed.',409);check();};
          op.beforeCommit=async()=>{await verify();assert(Buffer.byteLength(JSON.stringify({...op.view,buildQuality:review,session:snapshot(s)},null,2))<=120*1024,'quality_report_limit','Quality result and session exceed the retained operation envelope bound.',409);};op.commit=()=>{op.view.buildQuality=review;op.checkQualityRead=async()=>{assert(op.view.status==='succeeded'&&op.view.receiptStatus==='persisted'&&!op.finalizing&&!op.control.custodyUnknown,'quality_unavailable','Quality result has no persisted successful receipt.',409);await verify();assert((await readBounded(path.join(op.dir,'operation.json'),128*1024)).equals(Buffer.from(JSON.stringify(op.view,null,2)+'\n')),'quality_report_changed','Persisted inspection operation changed.',409);};};
        });send(res,202,{operationId:id});return;
      }
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/export-runtime$/))){
        const s=getSession(match[1]),b=fields(value,['requestId','expectedRevision','artifactId','expectedSourceSha256','expectedPolicySha256']);
        const previous=gate.existing(identity(b.requestId),sha256(JSON.stringify({route:url,body:b})));if(previous){send(res,202,{operationId:previous});return;}
        const a=s.artifact&&artifacts.get(s.artifact.id);assert(a&&(a.runtimeBundle||a.constantTempoStingerRuntimeBundle||a.authoredRuntimeBundle),'export_build_required','Run a supported saved Build before exporting its runtime bundle.',409);const build=operations.get(a.operationId);assert(build&&!build.finalizing,'stale_artifact','Build finalization is incomplete.',409);runtimeBinding(snapshot(s),a.view,build.view,b);
        assert(a.authoredRuntimeBundle?config.executables.authoredScenePublisherV1&&config.executables.authoredSceneRuntimeV1:isTempoStinger(s.draft)?constantTempoStingerPins():config.executables.projectV3&&config.executables.runtimeV3,'unsupported_runtime_export','Pinned V3 tools are required.',409);
        const id=await submit('runtime-export',b,url,s,async op=>{
          const check=()=>requireOperationNotCancelled(op.control);
          await phase(op,'checking-runtime-export');await unchanged(s.project);const current=snapshot(s);runtimeBinding(current,a.view,build.view,b);await runtimeBuildUnchanged(a,check);
          for(const pin of (a.authoredRuntimeBundle?[config.executables.authoredScenePublisherV1!,config.executables.authoredSceneRuntimeV1!]:isTempoStinger(s.draft)?Object.values(constantTempoStingerTools()):[config.executables.projectV3!,config.executables.runtimeV3!]))await verifyExecutable(pin);check();
          const output=path.join(op.dir,'runtime-bundle.zip');await phase(op,'packaging');
          const result=a.authoredRuntimeBundle?await packageAuthoredRuntimeBundle({evidence:a.authoredRuntimeBundle,artifact:a.view,revision:s.revision,output,tools:{publisher:config.executables.authoredScenePublisherV1!,runtime:config.executables.authoredSceneRuntimeV1!},check}):a.constantTempoStingerRuntimeBundle?await packageConstantTempoStingerRuntimeBundle({evidence:a.constantTempoStingerRuntimeBundle,artifact:a.view,revision:s.revision,output,tools:constantTempoStingerTools(),check}):await packageRuntimeBundle({evidence:a.runtimeBundle!,artifact:a.view,revision:s.revision,output,tools:{projectV3:config.executables.projectV3!,runtimeV3:config.executables.runtimeV3!},check});
          const view:RuntimeExport={schema:a.authoredRuntimeBundle?AUTHORED_RUNTIME_SCHEMA:a.constantTempoStingerRuntimeBundle?'bugu.sme.constant-tempo-stinger-runtime-export/v1':'bugu.sme.runtime-export/v1',id:randomUUID(),url:'',sha256:result.sha256,bytes:result.bytes,mediaType:'application/zip',filename:`runtime-bundle-r${s.revision}.zip`,revision:s.revision,sourceSha256:current.draft.draft_sha256,artifactId:a.view.id,bundleSha256:(a.authoredRuntimeBundle||a.constantTempoStingerRuntimeBundle||a.runtimeBundle)!.bundleSha256,routeBindingSha256:a.authoredRuntimeBundle?a.authoredRuntimeBundle.draft.script_sha256:a.constantTempoStingerRuntimeBundle?a.constantTempoStingerRuntimeBundle.draft.route_binding_sha256:a.view.routeAudition!.routeBindingSha256};view.url=`/api/runtime-exports/${view.id}`;
          op.beforeCommit=async()=>{await unchanged(s.project);runtimeBinding(snapshot(s),a.view,build.view,b);await runtimeBuildUnchanged(a,check);assert(sha256(await readBounded(output,RUNTIME_EXPORT_LIMITS.zipBytes))===view.sha256,'export_changed','Runtime ZIP changed before registration.',409);};
          op.commit=()=>{runtimeExports.set(view.id,{view,path:output,sessionId:s.id,operationId:op.view.id,artifact:a});op.view.runtimeExport=view;};
        });send(res,202,{operationId:id});return;
      }
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/export$/))){
        const s=getSession(match[1]),b=fields(value,['requestId','expectedRevision','artifactId','expectedSourceSha256','expectedPolicySha256']);
        const previous=gate.existing(identity(b.requestId),sha256(JSON.stringify({route:url,body:b})));if(previous){send(res,202,{operationId:previous});return;}
        const a=s.artifact&&artifacts.get(s.artifact.id);assert(a,'export_build_required','Build the saved revision before exporting.',409);const build=operations.get(a.operationId);assert(build&&!build.finalizing,'stale_artifact','Build finalization is incomplete.',409);portableBinding(snapshot(s),a.view,build.view,b);
        assert(isTempoStinger(s.draft)?constantTempoStingerPins():config.executables.projectV3&&config.executables.runtimeV3,'unsupported_export','Pinned V3 tools are required.',409);
        const id=await submit('export',b,url,s,async op=>{
          await phase(op,'checking-export');await unchanged(s.project);const current=snapshot(s);portableBinding(current,a.view,build.view,b);requireOperationNotCancelled(op.control);
          for(const pin of (isTempoStinger(s.draft)?Object.values(constantTempoStingerTools()):[config.executables.projectV3!,config.executables.runtimeV3!]))await verifyExecutable(pin);
          const exportCheck=()=>requireOperationNotCancelled(op.control);if(isTempoStinger(current.draft))await runtimeBuildUnchanged(a,exportCheck);
          const output=path.join(op.dir,'portable-project.zip');await phase(op,'packaging');
          const result=isTempoStinger(current.draft)?await packageConstantTempoStingerProject({root:s.project.path,seal:s.project.seal,draft:current.draft,revision:s.revision,artifact:a.view,wavPath:a.path,output,tools:constantTempoStingerTools(),check:()=>requireOperationNotCancelled(op.control)}):await packagePortableProject({root:s.project.path,seal:s.project.seal,draft:current.draft,revision:s.revision,artifact:a.view,wavPath:a.path,output,tools:{projectV3:config.executables.projectV3!,runtimeV3:config.executables.runtimeV3!},check:()=>requireOperationNotCancelled(op.control)});
          await unchanged(s.project);portableBinding(snapshot(s),a.view,build.view,b);await phase(op,'checking-export-result');
          const view:PortableExport={id:randomUUID(),url:'',sha256:result.sha256,bytes:result.bytes,mediaType:'application/zip',filename:`portable-project-r${s.revision}.zip`,revision:s.revision,sourceSha256:current.draft.draft_sha256,artifactId:a.view.id};view.url=`/api/exports/${view.id}`;
          if(isTempoStinger(current.draft))op.beforeCommit=async()=>{await unchanged(s.project);portableBinding(snapshot(s),a.view,build.view,b);await runtimeBuildUnchanged(a,exportCheck);};
          op.commit=()=>{exports.set(view.id,{view,path:output,sessionId:s.id,operationId:op.view.id});op.view.portableExport=view;};
        });send(res,202,{operationId:id});return;
      }
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/draft-audition$/))){
        const s=getSession(match[1]),b=fields(value,['requestId','expectedRevision','expectedDraftSha256','expectedPlanSha256'],['route','triggerAtFrame']);
        assert(!(s.draft.schema===V3_DRAFT&&supportsAuthoredTimingEdit(s.draft)),'unsupported_authored_draft_audition','Save As and reopen the authored scene before Build audio preview.',409);
        // Resolve exact retries before consulting a newer draft or route graph.
        const previous=gate.existing(identity(b.requestId),sha256(JSON.stringify({route:url,body:b})));if(previous){send(res,202,{operationId:previous});return;}
        if(s.draft.schema===V3_DRAFT&&supportsConstantTempoStingerEdit(s.draft)){
          const base=planFor(s);assert(base.schema===V3_PLAN,'invalid_plan','Expected exact V3 cumulative plan.',409);
          const baseline=structuredClone(snapshot(s)),draft=baseline.draft as DraftV3,trigger=parseConstantTempoStingerDraftRequest(b,baseline,constantTempoStingerPins(),base),proof=constantTempoStingerDraftProof(draft,base),planText=JSON.stringify(base)+'\n';
          assert(draft.generation<LIMITS.generations,'generation_limit','Private render needs one bounded generation.',409);
          const id=await submit('draft-audition',b,url,s,async op=>{
            const checkSession=async()=>{await unchanged(s.project);assert(s.project.id===baseline.projectId&&s.revision===baseline.revision&&isDeepStrictEqual(s.draft,draft)&&isDeepStrictEqual(s.validation,baseline.validation)&&JSON.stringify(planFor(s))===JSON.stringify(base),'stale_draft_audition','The source/history snapshot changed during private rendering.',409);};
            await checkSession();await phase(op,'capturing-draft');const captured=path.join(op.dir,'draft-source'),planPath=path.join(op.dir,'draft-plan.json'),destination=path.join(op.dir,'private-render-project');await captureTree(s.project.path,captured,INPUT_BYTES);await writeFresh(planPath,planText);
            const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash;
            const checkInput=async()=>{await checkSession();assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&sha256(await readBounded(planPath,16*1024))===proof.draftPlanSha256,'draft_input_changed','Private render source or plan changed.',409);};
            await phase(op,'saving-private-render');const saved=await invoke(op,'constantTempoStingerProjectV1',['--operation','save','--project',captured,'--plan',planPath,'--output-dir',destination],'draft-private-save');await checkInput();validateV3SaveReceipt(jsonParse(saved.stdout),draft,s.project.baseHash,proof.draftPlanSha256);
            const privateProject=await registerProject(destination,s.project.name);privateProject.savedRevision=draft.document_revision;
            const renderedDraft=await preview(op,privateProject,initialPlan(privateProject),'private-render-preview');assert(renderedDraft.schema===V3_DRAFT,'preview_mismatch','Private render changed author version.',422);validateV3Reopened(renderedDraft,draft);await checkInput();
            const result=await renderConstantTempoStinger(op,s,privateProject,renderedDraft,trigger,checkInput);result.artifact.constantTempoStingerDraft=proof;
            const privateReceiptPath=path.join(op.dir,'draft-private-save.stdout.log'),privateReceiptHash=sha256(saved.stdout);
            const checkCustody=async()=>{assert(sha256(await readBounded(privateReceiptPath,16*1024*1024))===privateReceiptHash&&sha256(await readBounded(result.evidence.planPath,16*1024))===result.evidence.planSha256&&sha256(await readBounded(result.evidence.receiptPath,16*1024*1024))===result.evidence.receiptSha256,'draft_input_changed','Retained private receipts changed.',409);await unchanged(s.project);assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&sha256(await readBounded(planPath,16*1024))===proof.draftPlanSha256,'draft_input_changed','Retained private render inputs changed.',409);await unchanged(privateProject);assert((await scanTree(result.evidence.inputPath,INPUT_BYTES)).hash===result.evidence.inputSha256&&(await scanTree(result.evidence.bundlePath,INPUT_BYTES)).hash===result.evidence.bundleSha256&&(await scanTree(result.evidence.outputPath,8*1024*1024)).hash===result.evidence.outputSha256,'draft_input_changed','Retained private render evidence changed.',409);};
            op.beforeCommit=async()=>{await checkSession();await checkCustody();};
            op.commit=()=>{artifacts.set(result.artifact.id,{view:result.artifact,path:result.evidence.wavPath,sessionId:s.id,operationId:op.view.id,checkDraftCustody:checkCustody});s.artifact=result.artifact;op.view.artifact=result.artifact;};
          });send(res,202,{operationId:id});return;
        }
        const request=parseDraftAuditionRequest(b,s,Boolean(config.executables.projectV3&&config.executables.runtimeV3));
        const baseline=structuredClone(snapshot(s));assert(baseline.draft.schema===V3_DRAFT,'unsupported_draft_audition','Expected V3 draft.',409);
        const draft=baseline.draft,base=planFor(s);assert(base.schema===V3_PLAN,'invalid_plan','Expected cumulative V3 draft plan.',409);
        const audition=draftAuditionPlan(base,draft,request.route),binding=draftAuditionArtifact(draft,audition.base);
        const id=await submit('draft-audition',b,url,s,async op=>{
          const checkSession=()=>assert(s.revision===baseline.revision&&s.project.id===baseline.projectId&&isDeepStrictEqual(s.draft,draft)&&isDeepStrictEqual(s.validation,baseline.validation)&&JSON.stringify(planFor(s))===JSON.stringify(audition.base),'stale_draft_audition','The frozen draft or authoring state changed during audition.',409);
          checkSession();await unchanged(s.project);await phase(op,'capturing-draft');
          const captured=path.join(op.dir,'input-project'),buildPlan=path.join(op.dir,'build-plan.json');await captureTree(s.project.path,captured,INPUT_BYTES);
          const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash;assert(capturedSeal===s.project.seal,'draft_input_changed','Draft capture differs from the registered immutable project.',409);
          await writeFresh(buildPlan,audition.text);await writeFresh(path.join(op.dir,'draft-plan.json'),audition.baseText);
          const input={schema:'bugu.sme.draft-audition-input/v1',sessionId:s.id,revision:s.revision,projectId:s.project.id,projectTreeSha256:capturedSeal,draftAudition:binding,sourceSha256:draft.draft_sha256,policySha256:draft.policy_sha256,renderPlanSha256:audition.sha256,route:audition.route};
          const inputText=JSON.stringify(input,null,2)+'\n',inputFile=path.join(op.dir,'draft-audition-input.json');await writeFresh(inputFile,inputText);
          const checkInput=async()=>{
            checkSession();await unchanged(s.project);
            assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&sha256(await readBounded(path.join(captured,'project.toml'),64*1024))===draft.base_project_sha256&&sha256(await readBounded(buildPlan,16*1024))===audition.sha256&&sha256(await readBounded(path.join(op.dir,'draft-plan.json'),16*1024))===audition.baseSha256&&sha256(await readBounded(inputFile,64*1024))===sha256(inputText),'draft_input_changed','Captured source, cumulative plan or route audition input changed.',409);
          };
          await checkInput();await phase(op,'previewing-draft');
          const preview=await invoke(op,'projectV3',['--operation','preview','--project',captured,'--plan',buildPlan],'draft-preview');
          assert(Buffer.byteLength(preview.stdout)<=256*1024,'preview_limit','V3 draft preview response is too large.',422);await checkInput();
          const buildDraft=validateDraftAuditionPreview(jsonParse(preview.stdout),draft,audition,Boolean(request.route));await checkCuePolicy(s.project,buildDraft);
          await phase(op,'building-draft');await checkInput();const bundle=path.join(op.dir,'bundle');
          const built=await invoke(op,'projectV3',['--operation','build','--project',captured,'--plan',buildPlan,'--output-dir',bundle],'draft-build-v3');
          assert(Buffer.byteLength(built.stdout)<=256*1024,'preview_limit','V3 build response is too large.',422);await checkInput();await phase(op,'inspecting-draft');
          const filenames=['bank.smebank','scene-policy.json','scene-script.json','preview-provenance.json','manifest.json'] as const;
          assert(JSON.stringify((await fs.readdir(bundle)).sort())===JSON.stringify([...filenames].sort()),'invalid_v3_report','Unexpected V3 compiled bundle inventory.',422);
          const files={} as Record<typeof filenames[number],Buffer>;for(const name of filenames)files[name]=await readBounded(path.join(bundle,name),name==='bank.smebank'?16*1024*1024:64*1024);
          const facts=validateV3Bundle(jsonParse(built.stdout),buildDraft,files),bundleSeal=(await scanTree(bundle,INPUT_BYTES)).hash;
          await phase(op,'rendering-draft');await checkInput();const render=path.join(op.dir,'render');await invoke(op,'runtimeV3',['--bundle',bundle,'--output-dir',render],'draft-runtime-v3');
          await phase(op,'checking-draft-artifacts');await checkInput();
          const reportFile=path.join(render,'report.json'),reportBytes=await readBounded(reportFile,1024*1024),file=path.join(render,'output.wav'),wav=await readBounded(file,LIMITS.wavBytes);
          assert((await scanTree(bundle,INPUT_BYTES)).hash===bundleSeal,'invalid_v3_report','The draft bundle changed during native execution.',422);validateV3Runtime(jsonParse(reportBytes.toString('utf8')),buildDraft,facts,wav);
          const renderSeal=(await scanTree(render,INPUT_BYTES)).hash;
          const artifact:Artifact={id:randomUUID(),url:'',sha256:sha256(wav),bytes:wav.length,revision:baseline.revision,mediaType:'audio/wav',routeAudition:routeAuditionArtifact(buildDraft,request.route?'custom':'default',audition.sha256),draftAudition:binding};artifact.url=`/api/artifacts/${artifact.id}`;
          const checkCustody=async()=>{
            // Fetch may follow a validation operation without changing source;
            // full authoring-state checks belong to the current-artifact guard.
            await unchanged(s.project);
            assert(!op.control.custodyUnknown&&(await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&sha256(await readBounded(buildPlan,16*1024))===audition.sha256&&sha256(await readBounded(path.join(op.dir,'draft-plan.json'),16*1024))===audition.baseSha256&&sha256(await readBounded(inputFile,64*1024))===sha256(inputText)&&(await scanTree(bundle,INPUT_BYTES)).hash===bundleSeal&&(await scanTree(render,INPUT_BYTES)).hash===renderSeal&&sha256(await readBounded(reportFile,1024*1024))===sha256(reportBytes)&&sha256(await readBounded(file,LIMITS.wavBytes))===artifact.sha256,'draft_custody_changed','Draft input, bundle, runtime report or audio custody changed.',409);
          };
          op.beforeCommit=async()=>{await checkInput();await checkCustody();};
          op.commit=()=>{artifacts.set(artifact.id,{view:artifact,path:file,sessionId:s.id,operationId:op.view.id,checkDraftCustody:checkCustody});s.artifact=artifact;op.view.artifact=artifact;};
        });send(res,202,{operationId:id});return;
      }
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/checkpoint$/))){
        const raw=fields(value,['requestId','name','expectedRevision','expectedDraftSha256','expectedPlanSha256','acknowledged']);const b={requestId:raw.requestId,name:raw.name,expectedRevision:raw.expectedRevision,expectedDraftSha256:raw.expectedDraftSha256,expectedPlanSha256:raw.expectedPlanSha256,acknowledged:raw.acknowledged};
        const previous=gate.existing(identity(b.requestId),sha256(JSON.stringify({route:url,body:b})));if(previous){send(res,202,{operationId:previous});return;}
        const s=getSession(match[1]),name=displayName(b.name);assert(positive(b.expectedRevision)===s.revision,'stale_revision','The session changed. Reload its latest snapshot.',409);
        assert(b.acknowledged===true,'checkpoint_acknowledgement','Acknowledge that the copy and its ZIP do not contain the old undo history.',409);
        assert(config.executables.checkpointV3&&config.executables.projectV3&&s.draft.schema===V3_DRAFT&&s.draft.fixed_meter===undefined&&s.draft.fixed_meter_edit===undefined&&(!s.draft.constant_tempo||s.draft.constant_tempo_checkpoint?.schema==='bugu.sme.constant-tempo-checkpoint/v1')&&!s.draft.stinger_overlay&&!s.draft.fixed_sidechain,'checkpoint_unavailable','Checkpoint requires the pinned tool and an ordinary, Cue, or explicitly checkpoint-capable constant-tempo V3 project.',409);
        assert(hashString(b.expectedDraftSha256)===s.draft.draft_sha256&&hashString(b.expectedPlanSha256)===s.draft.plan_sha256,'stale_draft','The current draft or complete plan changed.',409);
        const id=await submit('checkpoint',b,url,s,async op=>{
          const prior={...s,actions:[...s.actions]},original=s.project,draft=s.draft as DraftV3,plan=planFor(s) as PlanV3,planText=JSON.stringify(plan)+'\n';
          assert(sha256(planText)===b.expectedPlanSha256,'stale_draft','Frozen plan does not match the acknowledged draft.',409);
          await unchanged(original);const captured=path.join(op.dir,'input-project');await captureTree(original.path,captured,INPUT_BYTES);
          const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash;
          const journalBytes=await readBounded(path.join(captured,'.sme-v3-history/journal.json'),1024*1024),journal=sha256(journalBytes),sourceHistoryActions=checkpointHistoryActions(journalBytes);
          await writeFresh(path.join(op.dir,'checkpoint-plan.json'),planText);
          const intent={schema:'bugu.sme.web-checkpoint-intent/v1',operationId:op.view.id,instanceId,request:b,session:snapshot(s),originalProject:{id:original.id,path:original.path,seal:original.seal},draft,plan,planSha256:sha256(planText),beforeJournalSha256:journal,sourceHistoryActions,capturedSeal};
          const intentText=JSON.stringify(intent)+'\n';await writeFresh(path.join(op.dir,'checkpoint-intent.json'),intentText);
          await publication(op,'checkpoint','checkpoint-project');await phase(op,'checkpointing');
          const destination=path.join(op.dir,'checkpoint-project');
          const result=await invoke(op,'checkpointV3',['--project',captured,'--plan',path.join(op.dir,'checkpoint-plan.json'),'--output-dir',destination],'checkpoint');
          const receipt=jsonParse(result.stdout);
          if(receipt.schema===CHECKPOINT_SCHEMA&&receipt.project_published===true)await publication(op,'checkpoint','checkpoint-project',receipt);
          validateCheckpointReceipt(receipt,draft,plan,planText,journal,sourceHistoryActions);
          const receiptText=JSON.stringify(receipt)+'\n';await writeFresh(path.join(op.dir,'checkpoint-receipt.json'),receiptText);
          const output=await registerProject(destination,name);output.savedRevision=1;
          const next=await preview(op,output,initialPlan(output),'checkpoint-reopened');assert(next.schema===V3_DRAFT,'checkpoint_reopen_mismatch','Checkpoint changed storage schema.',422);validateCheckpointReopened(next,draft,receipt);
          assert(sha256(await readBounded(path.join(destination,'.sme-v3-history/journal.json'),1024*1024))===receipt.after_journal_sha256,'checkpoint_receipt_mismatch','Checkpoint journal differs from receipt.',422);
          async function retained(root:string,dir=''):Promise<string[]>{const rows:string[]=[];for(const entry of (await fs.readdir(path.join(root,dir))).sort()){const rel=path.join(dir,entry);if(rel==='.sme-v3-history'||rel==='project.toml'||rel==='source-provenance-v3.json')continue;const st=await fs.lstat(path.join(root,rel));if(st.isDirectory())rows.push(rel+'/',...await retained(root,rel));else rows.push(rel+':'+sha256(await readBounded(path.join(root,rel),INPUT_BYTES)));}return rows;}
          assert(isDeepStrictEqual(await retained(captured),await retained(destination)),'checkpoint_retained_files','Checkpoint retained files changed.',422);
          op.beforeCommit=async()=>{await unchanged(original);assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&(await scanTree(destination,INPUT_BYTES)).hash===output.seal&&sha256(await readBounded(path.join(op.dir,'checkpoint-plan.json'),16*1024))===sha256(planText)&&sha256(await readBounded(path.join(op.dir,'checkpoint-intent.json'),128*1024))===sha256(intentText)&&sha256(await readBounded(path.join(op.dir,'checkpoint-receipt.json'),16*1024))===sha256(receiptText),'checkpoint_custody_changed','Checkpoint evidence changed.',409);};
          op.rollbackCheckpoint=()=>{projects.delete(output.id);Object.assign(s,prior);s.operationId=op.control.custodyUnknown?op.view.id:null;};
          op.commit=()=>{op.view.publication!.registered=true;projects.set(output.id,output);s.project=output;s.actions=[];s.draft=next;s.revision++;s.artifact=null;s.validation={status:'not_run',revision:s.revision,draftSha256:next.draft_sha256};op.view.project={id:output.id,name:output.name,derived:true,location:output.location};};
        });send(res,202,{operationId:id});return;
      }
      if((match=url.match(/^\/api\/operations\/([a-f0-9-]{36})\/cancel$/))){fields(value,[]);const op=operations.get(match[1]);assert(op,'not_found','Unknown operation.',404);assert(isCancellableOperationKind(op.view.kind),'not_cancellable','Save-as publication cannot be cancelled. Its atomic publication receipt must finish.',409);if(op.live&&op.finalizing){if(!op.control.cancelRequested){op.control.cancelRequested=true;op.view.cancelRequested=true;op.control.terminate?.('cancelled');}send(res,200,operationView(op));return;}await requestOperationCancellation(op,()=>persistOperation(op));send(res,200,operationView(op));return;}
      if((match=url.match(/^\/api\/sessions\/([a-f0-9-]{36})\/(commands|validate|save-as|build)$/))){
        const s=getSession(match[1]);const action=match[2];const b=fields(value,['requestId','expectedRevision',...(action==='commands'?['action']:action==='save-as'?['name']:[])],action==='build'?['triggerAtFrame','route']:[]);
        // Preserve exact retries before checking the now-current route baseline.
        if(action==='build'){const previous=gate.existing(identity(b.requestId),sha256(JSON.stringify({route:url,body:b})));if(previous){send(res,202,{operationId:previous});return;}}
        const requestedRoute=action==='build'&&b.route!==undefined?parseRouteAuditionRequest(b.route,s.draft,Boolean(config.executables.projectV3&&config.executables.runtimeV3)):undefined;
        if(action==='build'&&s.draft.schema===V3_DRAFT&&supportsAuthoredTimingEdit(s.draft)){assert(b.route===undefined&&b.triggerAtFrame===undefined,'unsupported_authored_build_override','Authored Build uses the saved source and fixed bounded script.',409);assert(config.executables.authoredSceneProjectV1&&config.executables.authoredScenePublisherV1&&config.executables.authoredSceneRuntimeV1,'authored_tool_unavailable','Register the authored author/publisher/runtime pins.',409);}
        else if(action==='build'){if(isTempoStinger(s.draft))assert(constantTempoStingerPins(),'unsupported_constant_tempo_stinger_build','Register all three explicit versioned Stinger pins before building.',409);if(s.draft.schema===V3_DRAFT&&supportsConstantTempoStingerSidechainEdit(s.draft))assert(config.executables.constantTempoStingerSidechainProjectV1&&config.executables.constantTempoStingerSidechainPublisherV1&&config.executables.constantTempoStingerSidechainRuntimeV1,'unsupported_sidechain_build','Register the explicit combined author/publisher/runtime pins.',409);else if(s.draft.schema===V3_DRAFT&&s.draft.fixed_sidechain)assert(config.executables.projectV3&&config.executables.sidechainPublisherV1&&config.executables.sidechainRuntimeV1,'unsupported_sidechain_build','Register the explicit sidechain publisher and runtime before building.',409);if(s.draft.schema===V3_DRAFT&&s.draft.stinger_overlay)triggerFrame(b.triggerAtFrame);else assert(b.triggerAtFrame===undefined,'unsupported_overlay_trigger','Trigger frames require an explicit Stinger project.',409);}const command=action==='commands'?parseCommand(b.action):undefined;const name=action==='save-as'?displayName(b.name):undefined;
        if(command&&s.draft.schema===V3_DRAFT)assertConstantTempoCommand(command,s.draft);
        const id=await submit(action==='commands'?'command':action as OperationKind,b,url,s,async op=>{
          await unchanged(s.project);
          if(command){assert(s.actions.length<LIMITS.planActions-1,'action_limit','Save a new branch to continue after 15 draft actions.',409);assert(s.draft.generation<LIMITS.generations,'generation_limit','This branch reached the eight-generation edit limit.',409);
            if(command.type==='undo')assert(s.draft.can_undo,'nothing_to_undo','Nothing to undo.',409);if(command.type==='redo')assert(s.draft.can_redo,'nothing_to_redo','Nothing to redo.',409);
            if(command.type==='add-track'||command.type==='remove-track')assert(s.project.planSchema==='bugu.sme.scene-edit/v2','unsupported_command','Track addition and removal require an explicit V2 project.',409);
            const pa=s.draft.schema===V3_DRAFT?authoredBoundary(400,()=>v3CommandToAction(command,s.draft as DraftV3)):commandToPlanAction(command,s.draft.document_revision);
            const actions=[...s.actions,pa];const draft=await preview(op,s.project,planFor({...s,actions,draft:{...s.draft,document_revision:s.draft.document_revision+1}}));op.commit=()=>{s.actions=actions;s.draft=draft;s.revision++;s.artifact=null;s.validation={status:'not_run',revision:s.revision,draftSha256:draft.draft_sha256};};return;
          }
          if(action==='validate'||action==='save-as'){
            assert(s.draft.generation<LIMITS.generations,'generation_limit','This branch reached the eight-generation edit limit.',409);const plan=planFor(s);const output=await edit(op,s,plan,action==='validate'?'validation':'save');
            if(action==='validate'){op.commit=()=>{s.validation={status:'passed',revision:s.revision,draftSha256:s.draft.draft_sha256,operationId:op.view.id};};return;}
            output.name=name!;const draft=await preview(op,output,initialPlan(output),'saved-preview');assert(!draft.dirty&&draft.generation===s.draft.generation+1,'saved_preview_mismatch','Saved branch did not reopen cleanly.',422);if(s.draft.schema===V3_DRAFT){assert(draft.schema===V3_DRAFT,'saved_preview_mismatch','Saved V3 branch changed schema.',422);validateV3Reopened(draft,s.draft);}op.commit=()=>{if(op.view.publication)op.view.publication.registered=true;projects.set(output.id,output);s.project=output;s.actions=[];s.draft=draft;s.revision++;s.artifact=null;s.validation={status:'passed',revision:s.revision,draftSha256:draft.draft_sha256,operationId:op.view.id};op.view.project={id:output.id,name:output.name,derived:true,location:output.location};};return;
          }
          if(s.draft.schema===V3_DRAFT){
            const draft=s.draft;const source=await readBounded(path.join(s.project.path,'project.toml'),64*1024);assert(sha256(source)===s.project.baseHash,'source_changed','Registered source identity changed.',409);assert(!draft.dirty,'unsaved_draft','Save the source and history before building.',409);validateSidechainBaseline(source,draft);
            if(supportsAuthoredTimingEdit(draft)){
              await checkCuePolicy(s.project,draft);await phase(op,'building');
              const bundle=path.join(op.dir,'bundle'),captured=path.join(op.dir,'input-project'),render=path.join(op.dir,'render');await captureTree(s.project.path,captured,INPUT_BYTES);
              const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash;assert(capturedSeal===s.project.seal,'authored_build_custody_changed','Saved project changed during capture.',409);const projectBytes=await readBounded(path.join(captured,'project.toml'),128*1024),policy=await readBounded(path.join(captured,'author-spec.json'),16*1024);
              const audio=draft.stinger_overlay?await readBounded(path.join(captured,parseOverlayDefinition(draft.stinger_overlay.definition).source_path),96044):undefined;
              const built=await invoke(op,'authoredScenePublisherV1',['--project',captured,'--policy','author-spec.json','--output-dir',bundle],'build-authored-v1');await unchanged(s.project);await phase(op,'inspecting');
              exactInventory(await fs.readdir(bundle),authoredBundleFiles(draft));const inputs:Record<string,Buffer>={};for(const n of authoredBundleFiles(draft))inputs[n]=await readBounded(path.join(bundle,n),n==='bank.smebank'?16*1024*1024:2*1024*1024);
              const facts=validateAuthoredBundle(jsonParse(built.stdout),draft,inputs,projectBytes,policy,audio),bundleSeal=(await scanTree(bundle,INPUT_BYTES)).hash;
              await phase(op,'rendering');await invoke(op,'authoredSceneRuntimeV1',['--bundle',bundle,'--output-dir',render],'runtime-authored-v1');await phase(op,'checking-artifacts');
              exactInventory(await fs.readdir(render),authoredRenderFiles(draft));const rendered:Record<string,Buffer>={};for(const n of authoredRenderFiles(draft))rendered[n]=await readBounded(path.join(render,n),n==='output.wav'?LIMITS.wavBytes:2*1024*1024);
              validateAuthoredRender(draft,inputs,rendered);const renderSeal=(await scanTree(render,INPUT_BYTES)).hash,wav=rendered['output.wav'];
              const artifact:Artifact={id:randomUUID(),url:'',sha256:sha256(wav),bytes:wav.length,revision:s.revision,mediaType:'audio/wav',authoredTiming:facts};artifact.url=`/api/artifacts/${artifact.id}`;
              const project=s.project;const custody=async()=>{await unchanged(project);assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&(await scanTree(bundle,INPUT_BYTES)).hash===bundleSeal&&(await scanTree(render,INPUT_BYTES)).hash===renderSeal,'authored_build_custody_changed','Captured authored inputs or output changed.',409);};
              const authoredRuntimeBundle:AuthoredRuntimeEvidence={draft:structuredClone(draft),inputPath:captured,inputSha256:capturedSeal,bundlePath:bundle,bundleSha256:bundleSeal,renderPath:render,renderSha256:renderSeal,receiptPath:path.join(op.dir,'build-authored-v1.stdout.log'),receiptSha256:sha256(built.stdout),tools:{publisherSha256:config.executables.authoredScenePublisherV1!.sha256,runtimeSha256:config.executables.authoredSceneRuntimeV1!.sha256}};
              op.beforeCommit=custody;op.commit=()=>{artifacts.set(artifact.id,{view:artifact,path:path.join(render,'output.wav'),sessionId:s.id,operationId:op.view.id,checkSavedCustody:custody,authoredRuntimeBundle});s.artifact=artifact;op.view.artifact=artifact;};return;
            }
            if(supportsConstantTempoStingerSidechainEdit(draft)){
              assert(draft.stinger_overlay&&!draft.cue_timing&&config.executables.constantTempoStingerSidechainProjectV1&&config.executables.constantTempoStingerSidechainPublisherV1&&config.executables.constantTempoStingerSidechainRuntimeV1,'sidechain_tool_unavailable','Register the explicit pinned sidechain publisher and runtime before building.',409);
              const trigger=triggerFrame(b.triggerAtFrame);await checkCuePolicy(s.project,draft);
              await phase(op,'building');const bundle=path.join(op.dir,'bundle'),captured=path.join(op.dir,'input-project');await captureTree(s.project.path,captured,INPUT_BYTES);
              const definition=parseOverlayDefinition(draft.stinger_overlay.definition),projectBytes=await readBounded(path.join(captured,'project.toml'),128*1024),audio=await readBounded(path.join(captured,definition.source_path),96044);
              const built=await invoke(op,'constantTempoStingerSidechainPublisherV1',['--project',captured,'--policy','author-spec.json','--trigger-at-frame',String(trigger),'--output-dir',bundle],'build-sidechain-v1');await unchanged(s.project);await phase(op,'inspecting');
              exactInventory(await fs.readdir(bundle),[...SIDECHAIN_OUTER_FILES,'scene']);await safeExisting(path.join(bundle,'scene'),'directory');exactInventory(await fs.readdir(path.join(bundle,'scene')),SCENE_FILES);
              const outer={} as SidechainOuterFiles,scene={} as SceneFiles;for(const name of SIDECHAIN_OUTER_FILES)outer[name]=await readBounded(path.join(bundle,name),128*1024);for(const name of SCENE_FILES)scene[name]=await readBounded(path.join(bundle,'scene',name),name==='bank.smebank'?16*1024*1024:64*1024);
              const facts=validateConstantTempoSidechainBundle(jsonParse(built.stdout),draft,outer,scene,trigger,projectBytes,audio),bundleSeal=(await scanTree(bundle,INPUT_BYTES)).hash;
              await phase(op,'rendering');const render=path.join(op.dir,'render');await invoke(op,'constantTempoStingerSidechainRuntimeV1',['--bundle',bundle,'--output-dir',render],'runtime-sidechain-v1');await unchanged(s.project);await phase(op,'checking-artifacts');
              assert((await scanTree(bundle,INPUT_BYTES)).hash===bundleSeal,'sidechain_binding_mismatch','The sidechain bundle changed during execution.',422);
              exactInventory(await fs.readdir(render),SIDECHAIN_RENDER_FILES);const rendered:Record<string,Buffer>={};for(const name of SIDECHAIN_RENDER_FILES)rendered[name]=await readBounded(path.join(render,name),name==='output.wav'?LIMITS.wavBytes:name==='report.json'?1024*1024:128*1024);
              validateConstantTempoSidechainArtifacts(rendered,outer,scene);const wav=rendered['output.wav'],execution=validateConstantTempoSidechainRuntime(jsonParse(rendered['report.json'].toString('utf8')),draft,facts,wav);
              const artifact:Artifact={id:randomUUID(),url:'',sha256:sha256(wav),bytes:wav.length,revision:s.revision,mediaType:'audio/wav',constantTempoStingerSidechain:{schema:'bugu.sme.constant-tempo-stinger-sidechain-artifact/v1',bpm:draft.constant_tempo!.bpm,overlaySha256:facts.definitionHash,audioSha256:facts.audioHash,sidechainDefinitionSha256:facts.sidechainHash},...execution};artifact.url=`/api/artifacts/${artifact.id}`;
              op.commit=()=>{artifacts.set(artifact.id,{view:artifact,path:path.join(render,'output.wav'),sessionId:s.id,operationId:op.view.id});s.artifact=artifact;op.view.artifact=artifact;};return;
            }
            if(draft.fixed_sidechain){
              assert(draft.stinger_overlay&&!draft.cue_timing&&config.executables.projectV3&&config.executables.sidechainPublisherV1&&config.executables.sidechainRuntimeV1,'sidechain_tool_unavailable','Register the explicit pinned sidechain publisher and runtime before building.',409);
              const trigger=triggerFrame(b.triggerAtFrame);await checkCuePolicy(s.project,draft);
              await phase(op,'building');const bundle=path.join(op.dir,'bundle'),captured=path.join(op.dir,'input-project');await captureTree(s.project.path,captured,INPUT_BYTES);
              const definition=parseOverlayDefinition(draft.stinger_overlay.definition),projectBytes=await readBounded(path.join(captured,'project.toml'),128*1024),audio=await readBounded(path.join(captured,definition.source_path),96044);
              const built=await invoke(op,'sidechainPublisherV1',['--project',captured,'--policy','author-spec.json','--trigger-at-frame',String(trigger),'--output-dir',bundle],'build-sidechain-v1');await unchanged(s.project);await phase(op,'inspecting');
              exactInventory(await fs.readdir(bundle),[...SIDECHAIN_OUTER_FILES,'scene']);await safeExisting(path.join(bundle,'scene'),'directory');exactInventory(await fs.readdir(path.join(bundle,'scene')),SCENE_FILES);
              const outer={} as SidechainOuterFiles,scene={} as SceneFiles;for(const name of SIDECHAIN_OUTER_FILES)outer[name]=await readBounded(path.join(bundle,name),128*1024);for(const name of SCENE_FILES)scene[name]=await readBounded(path.join(bundle,'scene',name),name==='bank.smebank'?16*1024*1024:64*1024);
              const facts=validateSidechainBundle(jsonParse(built.stdout),draft,outer,scene,trigger,projectBytes,audio),bundleSeal=(await scanTree(bundle,INPUT_BYTES)).hash;
              await phase(op,'rendering');const render=path.join(op.dir,'render');await invoke(op,'sidechainRuntimeV1',['--bundle',bundle,'--output-dir',render],'runtime-sidechain-v1');await unchanged(s.project);await phase(op,'checking-artifacts');
              assert((await scanTree(bundle,INPUT_BYTES)).hash===bundleSeal,'sidechain_binding_mismatch','The sidechain bundle changed during execution.',422);
              exactInventory(await fs.readdir(render),SIDECHAIN_RENDER_FILES);const rendered:Record<string,Buffer>={};for(const name of SIDECHAIN_RENDER_FILES)rendered[name]=await readBounded(path.join(render,name),name==='output.wav'?LIMITS.wavBytes:name==='report.json'?1024*1024:128*1024);
              validateSidechainArtifacts(rendered,outer,scene);const wav=rendered['output.wav'],execution=validateSidechainRuntime(jsonParse(rendered['report.json'].toString('utf8')),draft,facts,wav);
              const artifact:Artifact={id:randomUUID(),url:'',sha256:sha256(wav),bytes:wav.length,revision:s.revision,mediaType:'audio/wav',...execution};artifact.url=`/api/artifacts/${artifact.id}`;
              op.commit=()=>{artifacts.set(artifact.id,{view:artifact,path:path.join(render,'output.wav'),sessionId:s.id,operationId:op.view.id});s.artifact=artifact;op.view.artifact=artifact;};return;
            }
            rejectFixedSidechainBuild(draft);
            if(supportsConstantTempoStingerEdit(draft)){
              assert(requestedRoute===undefined,'unsupported_route_audition','Versioned Stinger build uses its exact saved default route.',409);
              const result=await renderConstantTempoStinger(op,s,s.project,draft,triggerFrame(b.triggerAtFrame),()=>unchanged(s.project));
              op.beforeCommit=result.checkCustody;
              op.commit=()=>{artifacts.set(result.artifact.id,{view:result.artifact,path:result.evidence.wavPath,sessionId:s.id,operationId:op.view.id,constantTempoStingerRuntimeBundle:result.evidence});s.artifact=result.artifact;op.view.artifact=result.artifact;};return;
            }
            if(draft.stinger_overlay){
              assert(!draft.cue_timing&&config.executables.projectV3&&config.executables.stingerPublisherV1&&config.executables.stingerRuntimeV1,'overlay_tool_unavailable','Explicit pinned Stinger publisher/runtime tools and a fixed V3 project are required.',409);
              const trigger=triggerFrame(b.triggerAtFrame);await checkCuePolicy(s.project,draft);
              await phase(op,'building');const bundle=path.join(op.dir,'bundle'),captured=path.join(op.dir,'input-project');await captureTree(s.project.path,captured,INPUT_BYTES);
              const definition=parseOverlayDefinition(draft.stinger_overlay.definition);const projectBytes=await readBounded(path.join(captured,'project.toml'),128*1024),audio=await readBounded(path.join(captured,definition.source_path),96044);
              const built=await invoke(op,'stingerPublisherV1',['--project',captured,'--policy','author-spec.json','--trigger-at-frame',String(trigger),'--output-dir',bundle],'build-stinger-v1');await unchanged(s.project);await phase(op,'inspecting');
              exactInventory(await fs.readdir(bundle),[...OUTER_FILES,'scene']);await safeExisting(path.join(bundle,'scene'),'directory');exactInventory(await fs.readdir(path.join(bundle,'scene')),SCENE_FILES);
              const outer={} as OuterFiles,scene={} as SceneFiles;for(const name of OUTER_FILES)outer[name]=await readBounded(path.join(bundle,name),128*1024);for(const name of SCENE_FILES)scene[name]=await readBounded(path.join(bundle,'scene',name),name==='bank.smebank'?16*1024*1024:64*1024);
              const facts=validateStingerBundle(jsonParse(built.stdout),draft,outer,scene,trigger,projectBytes,audio);
              const bundleSeal=(await scanTree(bundle,INPUT_BYTES)).hash;
              await phase(op,'rendering');const render=path.join(op.dir,'render');await invoke(op,'stingerRuntimeV1',['--bundle',bundle,'--output-dir',render],'runtime-stinger-v1');await unchanged(s.project);await phase(op,'checking-artifacts');
              assert((await scanTree(bundle,INPUT_BYTES)).hash===bundleSeal,'overlay_binding_mismatch','Bundle changed during execution.',422);
              exactInventory(await fs.readdir(render),RENDER_FILES);const rendered:Record<string,Buffer>={};for(const name of RENDER_FILES)rendered[name]=await readBounded(path.join(render,name),name==='output.wav'?LIMITS.wavBytes:name==='report.json'?1024*1024:128*1024);
              validateStingerArtifacts(rendered,outer,scene);const wav=rendered['output.wav'];const overlay=validateStingerRuntime(jsonParse(rendered['report.json'].toString('utf8')),draft,facts,wav);
              const artifact:Artifact={id:randomUUID(),url:'',sha256:sha256(wav),bytes:wav.length,revision:s.revision,mediaType:'audio/wav',overlay};artifact.url=`/api/artifacts/${artifact.id}`;
              op.commit=()=>{artifacts.set(artifact.id,{view:artifact,path:path.join(render,'output.wav'),sessionId:s.id,operationId:op.view.id});s.artifact=artifact;op.view.artifact=artifact;};return;
            }
            assert(config.executables.projectV3&&config.executables.runtimeV3,'v3_tool_unavailable','Pinned V3 build/runtime tools are required.',409);
            await phase(op,'building');const bundle=path.join(op.dir,'bundle');const captured=path.join(op.dir,'input-project');await captureTree(s.project.path,captured,INPUT_BYTES);
            const basePlan=planFor(s);assert(basePlan.schema===V3_PLAN,'invalid_plan','Expected a saved V3 build plan.');
            const audition=auditionPlan(basePlan,draft,requestedRoute),buildPlan=path.join(op.dir,'build-plan.json');await writeFresh(buildPlan,audition.text);
            const capturedSeal=(await scanTree(captured,INPUT_BYTES)).hash;
            const checkAuditionInput=async()=>{assert((await scanTree(captured,INPUT_BYTES)).hash===capturedSeal&&sha256(await readBounded(buildPlan,16*1024))===audition.sha256,'route_input_changed','The captured project or exact audition plan changed.',409);};
            let buildDraft=draft;
            if(requestedRoute){
              await phase(op,'previewing-route');
              const result=await invoke(op,'projectV3',['--operation','preview','--project',captured,'--plan',buildPlan],'route-preview');
              assert(Buffer.byteLength(result.stdout)<=256*1024,'preview_limit','V3 route preview response is too large.',422);
              await unchanged(s.project);await checkAuditionInput();
              buildDraft=validateAuditionDraft(jsonParse(result.stdout),draft,audition.base,audition.sha256,audition.route);
              await phase(op,'building');
            }
            await checkAuditionInput();
            const built=await invoke(op,'projectV3',['--operation','build','--project',captured,'--plan',buildPlan,'--output-dir',bundle],'build-v3');await unchanged(s.project);await checkAuditionInput();await phase(op,'inspecting');
            const filenames=['bank.smebank','scene-policy.json','scene-script.json','preview-provenance.json','manifest.json'] as const;
            assert(JSON.stringify((await fs.readdir(bundle)).sort())===JSON.stringify([...filenames].sort()),'invalid_v3_report','Unexpected V3 compiled bundle inventory.',422);
            const files={} as Record<typeof filenames[number],Buffer>;for(const name of filenames)files[name]=await readBounded(path.join(bundle,name),name==='bank.smebank'?16*1024*1024:64*1024);
            const facts=validateV3Bundle(jsonParse(built.stdout),buildDraft,files);const bundleSeal=(await scanTree(bundle,INPUT_BYTES)).hash;await phase(op,'rendering');const render=path.join(op.dir,'render');await invoke(op,'runtimeV3',['--bundle',bundle,'--output-dir',render],'runtime-v3');await unchanged(s.project);await phase(op,'checking-artifacts');
            const reportBytes=await readBounded(path.join(render,'report.json'),1024*1024),report=jsonParse(reportBytes.toString('utf8'));const file=path.join(render,'output.wav');const wav=await readBounded(file,LIMITS.wavBytes);assert((await scanTree(bundle,INPUT_BYTES)).hash===bundleSeal,'invalid_v3_report','The V3 bundle changed during execution.',422);await checkAuditionInput();validateV3Runtime(report,buildDraft,facts,wav);
            const runtimeBundle:RuntimeBundleEvidence={outputPath:render,outputSha256:(await scanTree(render,8*1024*1024)).hash,projectV3Sha256:config.executables.projectV3.sha256,runtimeV3Sha256:config.executables.runtimeV3.sha256,bundlePath:bundle,bundleSha256:bundleSeal,draft:structuredClone(buildDraft),inputPath:captured,inputSha256:capturedSeal,planPath:buildPlan,planSha256:audition.sha256,receiptPath:path.join(op.dir,'build-v3.stdout.log'),receiptSha256:sha256(built.stdout),reportPath:path.join(render,'report.json'),reportSha256:sha256(reportBytes),wavPath:file};
            const artifact:Artifact={id:randomUUID(),url:'',sha256:sha256(wav),bytes:wav.length,revision:s.revision,mediaType:'audio/wav',routeAudition:routeAuditionArtifact(buildDraft,requestedRoute?'custom':'default',audition.sha256)};artifact.url=`/api/artifacts/${artifact.id}`;
            op.commit=()=>{artifacts.set(artifact.id,{view:artifact,path:file,sessionId:s.id,operationId:op.view.id,runtimeBundle});s.artifact=artifact;op.view.artifact=artifact;};return;
          }
          assert(!s.draft.dirty,'unsaved_draft','Save the draft as a new branch before building.',409);await phase(op,'building');const bundle=path.join(op.dir,'bundle');await captureTree(s.project.path,path.join(op.dir,'input-project'),INPUT_BYTES);await invoke(op,'author',['--diagnostics-json','build-diagnostics.json','build-scene','input-project','--scene','scene-author-v1.json','--into','bundle'],'build');await unchanged(s.project);await phase(op,'inspecting');await invoke(op,'author',['--diagnostics-json','inspect-diagnostics.json','inspect-scene','bundle'],'inspect');await phase(op,'rendering');const render=path.join(op.dir,'render');await invoke(op,'runtime',['--bundle',bundle,'--output-dir',render],'runtime');await unchanged(s.project);await phase(op,'checking-artifacts');const report=jsonParse((await readBounded(path.join(render,'report.json'),1024*1024)).toString('utf8'));assert(report.schema==='bugu.sme.scene-project-report/v1'&&report.result==='passed'&&report.worker_joined===true&&report.session_closed===true&&report.provider_destroyed===true&&report.shutdown_resources_observed===true,'runtime_receipt_failed','The runtime did not report completed bounded execution and cleanup.',422);const file=path.join(render,'output.wav');const wav=await readBounded(file,LIMITS.wavBytes);const hash=sha256(wav);assert(wav.length>=44&&wav.subarray(0,4).toString()==='RIFF'&&wav.subarray(8,12).toString()==='WAVE'&&receiptHash(report.output_sha256)===hash,'wav_receipt_mismatch','The rendered WAV does not match its runtime receipt.',422);const artifact:Artifact={id:randomUUID(),url:'',sha256:hash,bytes:wav.length,revision:s.revision,mediaType:'audio/wav'};artifact.url=`/api/artifacts/${artifact.id}`;const bundleSha256=(await scanTree(bundle,INPUT_BYTES)).hash;op.commit=()=>{artifacts.set(artifact.id,{view:artifact,path:file,sessionId:s.id,operationId:op.view.id,bundleSha256});s.artifact=artifact;op.view.artifact=artifact;};
        });send(res,202,{operationId:id});return;
      }
      throw new ApiError(404,'not_found','Unknown endpoint.');
    })().catch(e=>{if(res.headersSent){res.destroy();return;}const err=e instanceof ApiError?e:new ApiError(500,'request_failed','The request could not be completed.');send(res,err.status,{error:{code:err.code,message:err.message}});});
  });
  server.maxConnections=32;server.maxRequestsPerSocket=128;
  server.on('clientError',(_e,socket)=>{socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');});
  await new Promise<void>((resolve,reject)=>{server.once('error',reject);server.listen(port,'127.0.0.1',()=>{server.off('error',reject);resolve();});});const address=server.address();assert(address&&typeof address!=='string','listen_failed','No loopback address.');host=`127.0.0.1:${address.port}`;origin=`http://${host}`;
  return {server,origin,token,close:async()=>{closing=true;waveformAbort?.abort();for(const op of operations.values())if(op.view.status==='running'&&op.view.cancellable||op.live&&op.finalizing){op.control.cancelRequested=true;op.view.cancelRequested=true;op.control.terminate?.('server_shutdown');}while(uploadReading||draftDownloadReading||waveformAbort||(gate.active&&!gate.poisoned))await new Promise(r=>setTimeout(r,25));await new Promise<void>((resolve,reject)=>server.close(e=>e?reject(e):resolve()));if(!gate.poisoned)await writeFresh(path.join(workRoot,'shutdown.json'),JSON.stringify({schema:RESTART_SCHEMA,instanceId,clean:true})+'\n');}};
}
async function main(){assert(process.argv.length===4&&process.argv[2]==='--config','usage','Usage: node tools/sme_web_editor/server.ts --config /absolute/launch.json');const file=await safeExisting(absolute(process.argv[3]),'file');const config=jsonParse((await readBounded(file,64*1024)).toString('utf8')) as unknown as ServerConfig;const running=await startServer(config);process.stdout.write(`Bugu local editor: ${running.origin}/#token=${running.token}\n`);process.stdout.write('Original inputs stay read-only. Save-as creates fresh branches. Keep this working directory for receipts.\n');let stopping=false;const stop=()=>{if(stopping)return;stopping=true;void running.close().then(()=>{process.exitCode=0;});};process.on('SIGINT',stop);process.on('SIGTERM',stop);}
if(process.argv[1]&&path.resolve(process.argv[1])===fileURLToPath(import.meta.url))void main().catch(e=>{process.stderr.write(`${e instanceof ApiError?e.code:'startup_failed'}: ${e instanceof Error?e.message:'Unable to start'}\n`);process.exitCode=1;});
