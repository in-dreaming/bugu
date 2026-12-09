/** Independent current-draft Stinger checkpoint. No generic admission widening. */
import path from 'node:path';
import {isDeepStrictEqual as equal} from 'node:util';
import type {DraftV3,PlanV3,SessionSnapshot} from './contracts.ts';
import {assert,fields,hashString,identity,displayName,positive,record,sha256,readBounded} from './safety.ts';
import {supportsConstantTempoStingerEdit} from './graph_v3.ts';
import {readAuthorMetadata} from './author_metadata_source.ts';
import {parseOverlayDefinition,validateOverlayAudio} from './stinger_source.ts';
import {validateCheckpointReceipt,validateCheckpointReopened} from './project_checkpoint.ts';
export const STINGER_CHECKPOINT_SCHEMA='bugu.sme.constant-tempo-stinger-checkpoint-result/v1';
export const STINGER_CHECKPOINT_CHECK_SCHEMA='bugu.sme.constant-tempo-stinger-checkpoint-check-result/v1';
export interface StingerCheckpointRequest {requestId:string;instanceId:string;name:string;expectedRevision:number;expectedDraftSha256:string;expectedPlanSha256:string;acknowledged:true}
export function parseStingerCheckpointRequest(value:unknown):StingerCheckpointRequest {
 const r=fields(value,['requestId','instanceId','name','expectedRevision','expectedDraftSha256','expectedPlanSha256','acknowledged']);
 assert(r.acknowledged===true,'stinger_checkpoint_acknowledgement','Acknowledge that the new copy preserves the current draft, not its old undo/redo history.',409);
 return {requestId:identity(r.requestId),instanceId:identity(r.instanceId),name:displayName(r.name),expectedRevision:positive(r.expectedRevision),expectedDraftSha256:hashString(r.expectedDraftSha256),expectedPlanSha256:hashString(r.expectedPlanSha256),acknowledged:true};
}
export function assertStingerCheckpointSource(s:SessionSnapshot,b:StingerCheckpointRequest,plan:PlanV3):asserts s is SessionSnapshot&{draft:DraftV3}{
 assert(s.revision===b.expectedRevision,'stale_revision','The session changed.',409);const d=s.draft;
 assert(d.schema==='bugu.sme.web-draft/v3'&&supportsConstantTempoStingerEdit(d)&&!d.fixed_meter&&!d.fixed_meter_edit&&!d.cue_timing&&!d.fixed_sidechain&&!Object.hasOwn(plan,'route'),'stinger_checkpoint_unavailable','Checkpoint requires the opted-in constant-BPM Stinger author role and no explicit route.',409);
 assert(d.draft_sha256===b.expectedDraftSha256&&d.plan_sha256===b.expectedPlanSha256&&sha256(JSON.stringify(plan)+'\n')===b.expectedPlanSha256&&s.actionCount===plan.actions.length,'stale_draft','The current draft or complete pending plan changed.',409);
}
export function nativeStingerCheckpointRequest(d:DraftV3,planText:string,journalHash:string){return {schema:'bugu.sme.constant-tempo-stinger-checkpoint-request/v1',expected_project_sha256:d.base_project_sha256,expected_policy_sha256:d.policy_sha256,expected_provenance_sha256:d.authority_sha256,expected_journal_sha256:journalHash,expected_revision:d.saved_revision,expected_plan_sha256:sha256(planText),expected_current_project_sha256:d.draft_sha256,expected_current_revision:d.document_revision,acknowledge_history_reset:true};}
export function validateStingerCheckpointReceipt(value:unknown,d:DraftV3,plan:PlanV3,planText:string,journalHash:string,historyActions:number,request:ReturnType<typeof nativeStingerCheckpointRequest>,published:boolean):Record<string,unknown>{
 assert(Number.isSafeInteger(historyActions)&&historyActions>=0&&historyActions+plan.actions.length<=64,'stinger_checkpoint_history_limit','Checkpoint cannot accept a plan beyond the existing total history-action budget.',422);
 const r=fields(value,['schema','compile_validation','runtime_qualified','lineage','request_sha256']),l=record(r.lineage),fail='stinger_checkpoint_receipt_mismatch';
 assert(r.schema===(published?STINGER_CHECKPOINT_SCHEMA:STINGER_CHECKPOINT_CHECK_SCHEMA)&&r.compile_validation==='constant_tempo_stinger_inner'&&r.runtime_qualified===false&&l.project_published===published&&l.history_reset===published,fail,'Invalid independent checkpoint publication scope.',422);
 assert(equal(request,nativeStingerCheckpointRequest(d,planText,journalHash))&&r.request_sha256===sha256(JSON.stringify(request)+'\n'),fail,'Checkpoint receipt lost its exact request binding.',422);
 validateCheckpointReceipt({...l,project_published:true,history_reset:true},d,plan,planText,journalHash,historyActions);return r;
}
export function validateStingerCheckpointCheckPublication(check:Record<string,unknown>,result:Record<string,unknown>):void{assert(equal({...check,schema:STINGER_CHECKPOINT_SCHEMA,lineage:{...record(check.lineage),history_reset:true,project_published:true}},result),'stinger_checkpoint_check_mismatch','Publication differs from its exact check-only prediction.',422);}
export function validateStingerCheckpointReopened(next:DraftV3,before:DraftV3,result:Record<string,unknown>):void{
 assert(supportsConstantTempoStingerEdit(next),'stinger_checkpoint_reopen_mismatch','Checkpoint lost the existing Stinger author capability.',422);
 validateCheckpointReopened(next,before,record(result.lineage));
 for(const key of ['constant_tempo_stinger_edit','constant_tempo_stinger_arrangement'] as const)assert(equal(next[key],before[key]),'stinger_checkpoint_reopen_mismatch','Checkpoint changed existing Stinger capabilities.',422);
}
/** Metadata ID/sync may be edited, resident media identity may not. */
export async function validateStingerCheckpointMedia(root:string,draft:DraftV3):Promise<void>{
 const source=await readBounded(path.join(root,'project.toml'),64*1024),old=parseOverlayDefinition(readAuthorMetadata(source).get('bugu.stinger-overlay.v1')),current=parseOverlayDefinition(draft.stinger_overlay!.definition);
 assert(sha256(source)===draft.base_project_sha256&&old.source_path===current.source_path&&old.audio_sha256===current.audio_sha256&&old.frames===current.frames,'stinger_checkpoint_media_changed','Checkpoint cannot replace resident media.',409);
 const wav=await readBounded(path.join(root,current.source_path),96044);validateOverlayAudio(current,wav);assert(sha256(wav)===current.audio_sha256,'stinger_checkpoint_media_changed','Resident WAV changed.',409);
}
