import {isFixedMeter} from './fixed_meter.ts';
import {isConstantTempo,isConstantTempoBpm,type ConstantTempoBpm} from './constant_tempo.ts';
/** Fresh V3 creation wire guards. Native source ownership is never reimplemented. */
import type { CreateProfile, CreateStagePublication, DraftV3 } from './contracts.ts';
import { assert, displayName, fields, hashString, identity, record, sha256 } from './safety.ts';
import { initialV3Plan, V3_DRAFT, V3_SAVE_RECEIPT } from './graph_v3.ts';

export const CREATE_STAGE_SCHEMA = 'bugu.sme.web-create-stage/v1';
export const CREATE_STAGE_INTENT = 'recipe-stage-intent.json';
export const CREATE_STAGE_RECEIPT = 'recipe-stage-receipt.json';
export const GRAPH_CREATE_POLICY = 'graph-create-policy.json';
export const GRAPH_CREATE_RESERVATION = 96 * 1024 * 1024;
const UUID = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
function uuid(value:unknown):string { assert(typeof value==='string'&&UUID.test(value),'invalid_create_stage','Invalid creation stage identity.');return value; }
export function parseCreateRequest(value:unknown):{body:Record<string,unknown>;recipeId:string;name:string;profile:CreateProfile} {
  const body=fields(value,['recipeId','name','requestId'],['profile']);
  const profile=Object.hasOwn(body,'profile')?body.profile:'recipe';
  assert(profile==='recipe'||profile==='graph-v3'||profile==='graph-cue-v3','invalid_create_profile','Choose recipe, graph-v3 or graph-cue-v3.');
  identity(body.requestId);
  return {body,profile,recipeId:identity(body.recipeId),name:displayName(body.name)};
}
export function graphCreatePolicy(profile:Exclude<CreateProfile,'recipe'>,bpm?:ConstantTempoBpm):string {
  assert(profile==='graph-v3'||profile==='graph-cue-v3'||profile==='graph-constant-tempo-v3'||profile==='graph-fixed-meter-v3','invalid_create_profile','Explicit graph creation profile required.');
  if(profile==='graph-fixed-meter-v3'){assert(bpm===undefined||bpm===120,'invalid_create_profile','Fixed meter requires quarter-note 120 BPM.');return JSON.stringify({schema:'bugu.sme.scene-author/v3',profile:'bounded-directed-fixed-meter/v1',generator:'bugu.sme.graph-fixed-meter-preview/v1',default_route:'lowest-edge-id/v1',bpm:120,bpm_unit:'quarter',meter_numerator:6,meter_denominator:8,beat_groups:[3,3]})+'\n';}
  if(profile==='graph-constant-tempo-v3'){assert(isConstantTempoBpm(bpm),'invalid_create_profile','Choose a supported immutable BPM.');return JSON.stringify({schema:'bugu.sme.scene-author/v3',profile:'bounded-directed-constant-tempo/v1',generator:'bugu.sme.graph-constant-tempo-preview/v1',default_route:'lowest-edge-id/v1',bpm})+'\n';}
  assert(bpm===undefined,'invalid_create_profile','Legacy profile cannot carry BPM.');
  const cue=profile==='graph-cue-v3';
  return JSON.stringify({schema:'bugu.sme.scene-author/v3',profile:cue?'bounded-directed-cue-exit/v1':'bounded-directed-scene/v1',generator:cue?'bugu.sme.graph-cue-preview/v1':'bugu.sme.graph-preview/v1',default_route:'lowest-edge-id/v1'})+'\n';
}
export function nativeReceiptHash(value:unknown):string {
  return hashString(Array.isArray(value)&&value.length===64&&value.every(n=>Number.isInteger(n)&&n>=0&&n<=127)?String.fromCharCode(...value as number[]):value);
}
export function validateRecipeStageReceipt(receipt:Record<string,unknown>,expected:{recipe:string;project:string;spec:string;script:string;sourceBytes?:number;bpm?:ConstantTempoBpm;fixedMeter?:boolean}):void {
  fields(receipt,['schema','scope','source_count','source_bytes','recipe_sha256','project_sha256','spec_sha256','script_sha256'],['constant_tempo','fixed_meter']);
  assert(expected.fixedMeter?isFixedMeter(receipt.fixed_meter):receipt.fixed_meter===undefined,'create_receipt_mismatch','Creation meter differs from selected profile.',422);
  assert(expected.fixedMeter||expected.bpm===undefined?receipt.constant_tempo===undefined:isConstantTempo(receipt.constant_tempo)&&receipt.constant_tempo.bpm===expected.bpm,'create_receipt_mismatch','Creation timing differs from selected profile.',422);
  assert(receipt.schema===(expected.fixedMeter?'bugu.sme.create-scene-result/fixed-meter-v1':expected.bpm===undefined?'bugu.sme.create-scene-result/v1':'bugu.sme.create-scene-result/constant-tempo-v1')&&receipt.scope==='ordinary_project_not_runtime_qualified'&&receipt.source_count===16&&Number.isSafeInteger(receipt.source_bytes)&&Number(receipt.source_bytes)>0&&Number(receipt.source_bytes)<=16*1024*1024,'create_receipt_mismatch','Invalid private recipe creation receipt.',422);
  if(expected.sourceBytes!==undefined)assert(receipt.source_bytes===expected.sourceBytes,'create_receipt_mismatch','Native recipe creation did not account for the exact uploaded source bytes.',422);
  for(const key of ['recipe','project','spec','script'] as const)assert(nativeReceiptHash(receipt[`${key}_sha256`])===expected[key],'create_receipt_mismatch','Private recipe output differs from its native receipt.',422);
}
/** Native initialize serializes this exact empty Plan without a newline. Its
 * generation-zero authority is unchanged by publication. Web preview has its
 * own separately hashed, newline-terminated plan. */
export function nativeInitPlanHash(sourceHash:string,policyHash:string,authorityHash:string):string {
  return sha256(JSON.stringify(initialV3Plan(hashString(sourceHash),hashString(policyHash),hashString(authorityHash),1)));
}
export function validateGraphInitReceipt(receipt:Record<string,unknown>,sourceHash:string,policyHash:string,authorityHash:string):void {
  fields(receipt,['schema','original_modified','draft_saved','project_published','before_project_sha256','after_project_sha256','policy_sha256','plan_sha256','final_revision','generation']);
  assert(receipt.schema===V3_SAVE_RECEIPT&&receipt.original_modified===false&&receipt.draft_saved===true&&receipt.project_published===true&&receipt.final_revision===1&&receipt.generation===0&&nativeReceiptHash(receipt.before_project_sha256)===sourceHash&&nativeReceiptHash(receipt.after_project_sha256)===sourceHash&&nativeReceiptHash(receipt.policy_sha256)===policyHash&&nativeReceiptHash(receipt.plan_sha256)===nativeInitPlanHash(sourceHash,policyHash,authorityHash),'create_receipt_mismatch','V3 initialization did not preserve the source, fixed policy and empty generation-zero history.',422);
}
export function validateFreshGraphDraft(draft:DraftV3,profile:Exclude<CreateProfile,'recipe'>,sourceHash:string,policyHash:string,bpm?:ConstantTempoBpm):void {
  assert(profile==='graph-fixed-meter-v3'?isFixedMeter(draft.fixed_meter)&&draft.fixed_meter_edit?.schema==='bugu.sme.fixed-meter-edit/v1':draft.fixed_meter===undefined&&draft.fixed_meter_edit===undefined,'created_preview_mismatch','Created graph meter differs from selected profile.',422);
  assert(profile==='graph-constant-tempo-v3'?isConstantTempo(draft.constant_tempo)&&draft.constant_tempo.bpm===bpm:draft.constant_tempo===undefined,'created_preview_mismatch','Created graph timing differs from selected profile.',422);
  assert(draft.schema===V3_DRAFT&&draft.base_project_sha256===sourceHash&&draft.draft_sha256===sourceHash&&draft.policy_sha256===policyHash&&draft.document_revision===1&&draft.saved_revision===1&&draft.generation===0&&!draft.dirty&&!draft.source_dirty&&!draft.history_dirty&&!draft.can_undo&&!draft.can_redo&&(draft.cue_timing!==undefined)===(profile==='graph-cue-v3')&&draft.stinger_overlay===undefined&&draft.fixed_sidechain===undefined,'created_preview_mismatch','Created graph did not reopen with the selected profile and clean initial history.',422);
}
export function createStagePublication(operationId:string,outputId:string):CreateStagePublication {
  const prefix=`operations/${uuid(operationId)}/`;
  return {status:'unknown',outputId:uuid(outputId),outputRelativePath:prefix+'recipe-stage',intentRelativePath:prefix+CREATE_STAGE_INTENT,receiptRelativePath:prefix+CREATE_STAGE_RECEIPT};
}
export function parseCreateStagePublication(value:unknown,operationId:string):CreateStagePublication {
  const raw=fields(value,['status','outputId','outputRelativePath','intentRelativePath','receiptRelativePath']);
  const expected=createStagePublication(operationId,uuid(raw.outputId));
  assert(raw.status==='unknown'||raw.status==='observed','invalid_create_stage','Invalid creation stage publication status.');
  for(const key of ['outputRelativePath','intentRelativePath','receiptRelativePath'] as const)assert(raw[key]===expected[key],'invalid_create_stage','Creation stage escaped its fixed operation paths.');
  return {...expected,status:raw.status};
}
export function createStageRecord(operationId:string,stage:CreateStagePublication,receipt:Record<string,unknown>|null) {
  return {schema:CREATE_STAGE_SCHEMA,operationId:uuid(operationId),outputId:stage.outputId,status:(receipt?.schema==='bugu.sme.create-scene-result/v1'||receipt?.schema==='bugu.sme.create-scene-result/constant-tempo-v1'||receipt?.schema==='bugu.sme.create-scene-result/fixed-meter-v1')?'observed':'unknown',outputRelativePath:stage.outputRelativePath,receipt};
}
export function parseCreateStageRecord(value:unknown,operationId:string,stage:CreateStagePublication,intent:boolean):ReturnType<typeof createStageRecord> {
  const r=fields(value,['schema','operationId','outputId','status','outputRelativePath','receipt']);
  assert(r.schema===CREATE_STAGE_SCHEMA&&r.operationId===operationId&&r.outputId===stage.outputId&&r.outputRelativePath===stage.outputRelativePath,'invalid_create_stage','Creation stage receipt identity differs.');
  const receipt=r.receipt===null?null:record(r.receipt),expected=createStageRecord(operationId,stage,receipt);
  assert(r.status===expected.status&&(intent?receipt===null:receipt!==null),'invalid_create_stage','Invalid creation stage receipt state.');
  return expected;
}
