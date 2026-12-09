/** Explicit first sidechain attachment to a new editable copy; no media upload. */
import {isDeepStrictEqual as equal} from 'node:util';
import type {DraftV3,PlanV3,SessionSnapshot} from './contracts.ts';
import {assert,fields,hashString,identity,displayName,positive,record,sha256} from './safety.ts';
import {supportsConstantTempoStingerEdit,supportsConstantTempoStingerSidechainEdit} from './graph_v3.ts';
import {validateCheckpointReceipt} from './project_checkpoint.ts';
import {musicGainDb,sidechainEnabled,parseFixedSidechainDefinition} from './fixed_sidechain_source.ts';
import {nativeStingerCheckpointRequest,validateStingerCheckpointMedia} from './stinger_checkpoint.ts';
export {validateStingerCheckpointMedia as validateStingerSidechainAttachMedia};
export const STINGER_SIDECHAIN_ATTACH_SCHEMA='bugu.sme.constant-tempo-stinger-sidechain-attach-result/v1';
export const STINGER_SIDECHAIN_ATTACH_CHECK_SCHEMA='bugu.sme.constant-tempo-stinger-sidechain-attach-check-result/v1';
export interface StingerSidechainAttachRequest {requestId:string;instanceId:string;name:string;expectedRevision:number;expectedDraftSha256:string;expectedPlanSha256:string;musicGainDb:number;sidechainEnabled:boolean;acknowledged:true}
export function parseStingerSidechainAttachRequest(value:unknown):StingerSidechainAttachRequest {
 const r=fields(value,['requestId','instanceId','name','expectedRevision','expectedDraftSha256','expectedPlanSha256','musicGainDb','sidechainEnabled','acknowledged']);
 assert(r.acknowledged===true,'stinger_sidechain_attach_acknowledgement','Acknowledge the independent copy and history reset.',409);
 return {requestId:identity(r.requestId),instanceId:identity(r.instanceId),name:displayName(r.name),expectedRevision:positive(r.expectedRevision),expectedDraftSha256:hashString(r.expectedDraftSha256),expectedPlanSha256:hashString(r.expectedPlanSha256),musicGainDb:musicGainDb(r.musicGainDb),sidechainEnabled:sidechainEnabled(r.sidechainEnabled),acknowledged:true};
}
export function assertStingerSidechainAttachSource(s:SessionSnapshot,b:StingerSidechainAttachRequest,plan:PlanV3):asserts s is SessionSnapshot&{draft:DraftV3}{
 const d=s.draft;assert(s.revision===b.expectedRevision,'stale_revision','Session changed.',409);
 assert(d.schema==='bugu.sme.web-draft/v3'&&supportsConstantTempoStingerEdit(d)&&!d.fixed_sidechain&&!d.fixed_meter&&!d.cue_timing&&!d.dirty&&!d.source_dirty&&!d.history_dirty&&s.saved&&s.actionCount===0&&plan.actions.length===0&&!Object.hasOwn(plan,'route'),'stinger_sidechain_attach_unavailable','A clean saved Stinger project without pending actions or route is required.',409);
 assert(d.draft_sha256===b.expectedDraftSha256&&d.plan_sha256===b.expectedPlanSha256&&sha256(JSON.stringify(plan)+'\n')===b.expectedPlanSha256,'stale_draft','Source or plan changed.',409);
}
export function sidechainAttachDefinition(b:StingerSidechainAttachRequest):string{return JSON.stringify({schema:'bugu.sme.fixed-sidechain-author/v1',profile:'v3_stinger_fixed_bus_sidechain_v1',music_gain_db:b.musicGainDb,sidechain_enabled:b.sidechainEnabled});}
export function nativeStingerSidechainAttachRequest(b:StingerSidechainAttachRequest,d:DraftV3,planText:string,journalHash:string){return {...nativeStingerCheckpointRequest(d,planText,journalHash),schema:'bugu.sme.constant-tempo-stinger-sidechain-attach-request/v1',sidechain_definition:sidechainAttachDefinition(b)};}
export function validateStingerSidechainAttachReceipt(value:unknown,d:DraftV3,plan:PlanV3,planText:string,journalHash:string,historyActions:number,request:ReturnType<typeof nativeStingerSidechainAttachRequest>,published:boolean):Record<string,unknown>{
 const r=fields(value,['schema','compile_validation','runtime_qualified','lineage','request_sha256','sidechain_sha256','sidechain_definition']),l=record(r.lineage),fail='stinger_sidechain_attach_receipt_mismatch';
 assert(r.schema===(published?STINGER_SIDECHAIN_ATTACH_SCHEMA:STINGER_SIDECHAIN_ATTACH_CHECK_SCHEMA)&&r.compile_validation==='constant_tempo_stinger_sidechain_inner'&&r.runtime_qualified===false&&l.project_published===published&&l.history_reset===published,fail,'Incorrect attachment scope.',422);
 assert(hashString(l.after_project_sha256)!==d.draft_sha256,fail,'Attachment must add sidechain metadata.',422);
 validateCheckpointReceipt({...l,project_published:true,history_reset:true,after_project_sha256:d.draft_sha256},d,plan,planText,journalHash,historyActions);
 parseFixedSidechainDefinition(request.sidechain_definition);
 assert(equal(request,{...nativeStingerCheckpointRequest(d,planText,journalHash),schema:'bugu.sme.constant-tempo-stinger-sidechain-attach-request/v1',sidechain_definition:request.sidechain_definition}),fail,'Native request does not match the acknowledged source.',422);
 assert(r.request_sha256===sha256(JSON.stringify(request)+'\n')&&r.sidechain_definition===request.sidechain_definition&&r.sidechain_sha256===sha256(request.sidechain_definition),fail,'Request or raw definition binding changed.',422);return r;
}
export function validateStingerSidechainAttachCheckPublication(check:Record<string,unknown>,result:Record<string,unknown>):void{assert(equal({...check,schema:STINGER_SIDECHAIN_ATTACH_SCHEMA,lineage:{...record(check.lineage),history_reset:true,project_published:true}},result),'stinger_sidechain_attach_check_mismatch','Publication differs from check prediction.',422);}
export function validateStingerSidechainAttachReopened(next:DraftV3,before:DraftV3,r:Record<string,unknown>):void{
 const l=record(r.lineage),fail='stinger_sidechain_attach_reopen_mismatch';
 assert(supportsConstantTempoStingerSidechainEdit(next)&&!next.dirty&&!next.source_dirty&&!next.history_dirty&&!next.can_undo&&!next.can_redo&&next.document_revision===1&&next.saved_revision===1&&next.generation===0&&next.base_project_sha256===l.after_project_sha256&&next.draft_sha256===l.after_project_sha256&&next.authority_sha256===l.after_provenance_sha256,fail,'New role or reset identity changed.',422);
 for(const key of ['constant_tempo','policy_sha256','script_sha256','states','edges','initial_state','route','author_layout','stinger_overlay'] as const)assert(equal(next[key],before[key]),fail,`Attachment changed ${key}.`,422);
 const sidechain=next.fixed_sidechain;assert(sidechain,fail,'Reopened sidechain is missing.',422);
 assert(sidechain.definition===r.sidechain_definition&&sha256(sidechain.definition)===r.sidechain_sha256,fail,'Reopened sidechain differs.',422);
}
export function validateSidechainAttachedSource(before:Buffer,after:Buffer,definition:string):void{
 parseFixedSidechainDefinition(definition);const nl=before.includes(Buffer.from('\r\n'))?'\r\n':'\n';const suffix=(before.length&&before[before.length-1]!==10?nl:'')+'[[author_metadata]]'+nl+'id = "bugu.fixed-sidechain.v1"'+nl+'optional = true'+nl+'value = '+JSON.stringify(definition)+nl;
 assert(after.equals(Buffer.concat([before,Buffer.from(suffix)])),'stinger_sidechain_attach_source_changed','Original source must remain byte-exact with one appended declaration.',422);
}
