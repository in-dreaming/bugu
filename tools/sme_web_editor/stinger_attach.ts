/** Explicit first attachment into a fresh history-reset copy. Never mutates sources. */
import type {IncomingMessage} from 'node:http';
import {isDeepStrictEqual as equal} from 'node:util';
import type {DraftV3,PlanV3,SessionSnapshot} from './contracts.ts';
import {assert,fields,hashString,identity,displayName,positive,record,sha256,ApiError} from './safety.ts';
import {overlayId,overlaySync,parseOverlayDefinition,validateOverlayAudio} from './stinger_source.ts';
import {validateCheckpointReceipt} from './project_checkpoint.ts';
import {supportsConstantTempoStingerEdit,supportsConstantTempoStingerArrangement} from './graph_v3.ts';
export const ATTACH_PATH='audio/stinger-attached-v1.wav';
export const ATTACH_SCHEMA='bugu.sme.constant-tempo-stinger-attach-result/v1';
export const ATTACH_CHECK_SCHEMA='bugu.sme.constant-tempo-stinger-attach-check-result/v1';
export interface AttachManifest {schema:string;requestId:string;instanceId:string;name:string;expectedRevision:number;expectedDraftSha256:string;expectedPlanSha256:string;stingerId:string;sync:'immediate'|'next_beat'|'next_bar';acknowledged:true;license:'user-declared';filename:string;inputBytes:number;inputSha256:string}
export function parseAttachManifest(value:unknown):AttachManifest {
 const r=fields(value,['schema','requestId','instanceId','name','expectedRevision','expectedDraftSha256','expectedPlanSha256','stingerId','sync','acknowledged','license','filename','inputBytes','inputSha256']);
 assert(r.schema==='bugu.sme.constant-tempo-stinger-attach-upload/v1'&&r.acknowledged===true&&r.license==='user-declared','stinger_attach_acknowledgement','Acknowledge source rights and the new copy history reset.',409);
 assert(typeof r.filename==='string'&&Buffer.byteLength(r.filename)>0&&Buffer.byteLength(r.filename)<=255&&!/[\x00-\x1f\x7f]/.test(r.filename),'invalid_filename','Invalid display filename.');
 assert(Number.isSafeInteger(r.inputBytes)&&Number(r.inputBytes)>=46&&Number(r.inputBytes)<=96044&&(Number(r.inputBytes)-44)%2===0,'invalid_overlay_audio','Expected 1–48000 canonical PCM frames.');
 return {schema:r.schema,requestId:identity(r.requestId),instanceId:identity(r.instanceId),name:displayName(r.name),expectedRevision:positive(r.expectedRevision),expectedDraftSha256:hashString(r.expectedDraftSha256),expectedPlanSha256:hashString(r.expectedPlanSha256),stingerId:overlayId(r.stingerId),sync:overlaySync(r.sync),acknowledged:true,license:'user-declared',filename:r.filename,inputBytes:Number(r.inputBytes),inputSha256:hashString(r.inputSha256)};
}
export function stingerAttachHead(req:Pick<IncomingMessage,'headers'>,instanceId:string):AttachManifest {
 assert(req.headers['content-type']==='application/octet-stream'&&!req.headers['content-encoding'],'content_type','Use unencoded canonical WAV bytes.',415);
 const header=req.headers['x-bugu-stinger-attach'];assert(typeof header==='string'&&header.length<=4096,'invalid_attach_header','Missing or oversized Stinger attachment manifest.');
 let raw:unknown;try{const text=decodeURIComponent(header);const keyTokens=text.match(/\"(?:[^\"\\\x00-\x1f]|\\(?:[\"\\/bfnrt]|u[0-9a-fA-F]{4}))*\"\s*:/g)||[];const names=keyTokens.map(t=>JSON.parse(t.slice(0,t.lastIndexOf(':')).trim()));if(new Set(names).size!==names.length)throw Error('duplicate field');raw=JSON.parse(text);}catch{throw new ApiError(400,'invalid_attach_header','Malformed or duplicate Stinger attachment manifest.');}
 const b=parseAttachManifest(raw);assert(b.instanceId===instanceId,'instance_mismatch','Attachment belongs to another server instance.',409);
 assert(req.headers['content-length']===String(b.inputBytes)&&!req.headers['transfer-encoding'],'body_length','Attachment requires its exact bounded Content-Length.',400);return b;
}
export async function readStingerAttachBody(req:AsyncIterable<Buffer>,b:AttachManifest):Promise<Buffer>{let n=0;const chunks:Buffer[]=[];for await(const chunk of req){n+=chunk.length;assert(n<=b.inputBytes,'body_limit','Attachment upload exceeds its declared size.',413);chunks.push(chunk);}const wav=Buffer.concat(chunks);assert(wav.length===b.inputBytes&&sha256(wav)===b.inputSha256,'attachment_media_mismatch','Attachment bytes changed.',422);validateOverlayAudio({schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:b.stingerId,source_path:ATTACH_PATH,audio_sha256:b.inputSha256,frames:(wav.length-44)/2,sync:b.sync},wav);return wav;}
export function assertAttachSource(s:SessionSnapshot,b:AttachManifest,plan:PlanV3):asserts s is SessionSnapshot&{draft:DraftV3}{
 assert(s.revision===b.expectedRevision,'stale_revision','The session changed. Reload its latest snapshot.',409);const d=s.draft;
 assert(d.schema==='bugu.sme.web-draft/v3'&&d.constant_tempo&&!d.stinger_overlay&&!d.fixed_sidechain&&!d.cue_timing&&!d.dirty&&!d.source_dirty&&!d.history_dirty&&s.actionCount===0&&s.saved&&plan.actions.length===0,'stinger_attach_unavailable','First attachment requires a clean saved ordinary constant-BPM project.',409);
 assert(d.draft_sha256===b.expectedDraftSha256&&d.plan_sha256===b.expectedPlanSha256&&sha256(JSON.stringify(plan)+'\n')===b.expectedPlanSha256,'stale_draft','The acknowledged source or complete plan changed.',409);
}
export function nativeAttachRequest(b:AttachManifest,d:DraftV3){return {schema:'bugu.sme.constant-tempo-stinger-attach-request/v1',expected_project_sha256:d.base_project_sha256,expected_policy_sha256:d.policy_sha256,expected_provenance_sha256:d.authority_sha256,expected_revision:d.saved_revision,input_bytes:b.inputBytes,input_sha256:b.inputSha256,frames:(b.inputBytes-44)/2,stinger_id:b.stingerId,sync:b.sync,acknowledge_history_reset:true};}
export function validateStingerAttachReceipt(value:unknown,draft:DraftV3,plan:PlanV3,planText:string,journalHash:string,historyActions:number,request:ReturnType<typeof nativeAttachRequest>,wav:Buffer,published:boolean):Record<string,unknown>{
 const r=fields(value,['schema','source_author_role','output_author_role','compile_validation','runtime_qualified','lineage','request_sha256','media_path','overlay_sha256','audio_sha256','frames','input_bytes','stinger_id','sync']),l=record(r.lineage),fail='stinger_attach_receipt_mismatch';
 assert(r.schema===(published?ATTACH_SCHEMA:ATTACH_CHECK_SCHEMA)&&r.source_author_role==='ordinary_constant_tempo'&&r.output_author_role==='constant_tempo_stinger_v1'&&r.compile_validation==='constant_tempo_stinger_inner'&&r.runtime_qualified===false,fail,'Attachment changed its explicit author/validation scope.',422);
 assert(l.project_published===published&&l.history_reset===published,fail,'Invalid attachment publication boundary.',422);
 // Checkpoint validates every history field; attachment alone is permitted to add source metadata.
 hashString(l.after_project_sha256);assert(l.after_project_sha256!==draft.draft_sha256,fail,'Attachment must add its Stinger metadata.',422);
 validateCheckpointReceipt({...l,project_published:true,history_reset:true,after_project_sha256:draft.draft_sha256},draft,plan,planText,journalHash,historyActions);
 const definition={schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:request.stinger_id,source_path:ATTACH_PATH,audio_sha256:request.input_sha256,frames:request.frames,sync:request.sync};
 assert(hashString(r.request_sha256)===sha256(JSON.stringify(request)+'\n')&&r.media_path===ATTACH_PATH&&r.audio_sha256===sha256(wav)&&r.audio_sha256===request.input_sha256&&r.input_bytes===wav.length&&r.frames===request.frames&&r.input_bytes===request.input_bytes&&r.stinger_id===request.stinger_id&&r.sync===request.sync&&r.overlay_sha256===sha256(JSON.stringify(definition)),fail,'Attachment receipt lost exact request, WAV, ID or synchronization binding.',422);
 validateOverlayAudio(parseOverlayDefinition(JSON.stringify(definition)),wav);return r;
}
export function validateStingerAttachReopened(next:DraftV3,before:DraftV3,r:Record<string,unknown>):void{
 const l=record(r.lineage),fail='stinger_attach_reopen_mismatch';
 assert(supportsConstantTempoStingerEdit(next)&&!next.dirty&&!next.source_dirty&&!next.history_dirty&&!next.can_undo&&!next.can_redo&&next.document_revision===1&&next.saved_revision===1&&next.generation===0&&next.base_project_sha256===l.after_project_sha256&&next.draft_sha256===l.after_project_sha256&&next.authority_sha256===l.after_provenance_sha256,fail,'Attachment did not reopen as a clean independently versioned copy.',422);
 for(const key of ['constant_tempo','policy_sha256','script_sha256','states','edges','initial_state','route','cue_timing','layer_gain_edit','fixed_sidechain'] as const)assert(equal(next[key],before[key]),fail,`Attachment changed ${key}.`,422);
 // Adding source metadata legitimately rebinds route/provenance hashes and narrows the versioned author capabilities.
 for(const key of ['constant_tempo_edit','constant_tempo_checkpoint','constant_tempo_media_update'] as const)assert(next[key]===undefined,fail,'Versioned attachment exposed unsupported ordinary editing.',422);
 for(const key of ['author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit'] as const){
  if(supportsConstantTempoStingerArrangement(next))assert(equal(next[key],before[key]),fail,`Attachment lost ${key}.`,422);
  else assert(next[key]===undefined,fail,'Legacy versioned attachment exposed unsupported arrangement.',422);
 }
 hashString(next.route_binding_sha256);hashString(next.provenance_sha256);
 const overlay=parseOverlayDefinition(next.stinger_overlay!.definition);assert(sha256(next.stinger_overlay!.definition)===r.overlay_sha256&&overlay.source_path===ATTACH_PATH&&overlay.audio_sha256===r.audio_sha256&&overlay.stinger_id===r.stinger_id&&overlay.sync===r.sync&&overlay.frames===r.frames,fail,'Reopened Stinger differs from the native receipt.',422);
}
export function validateAttachCheckPublication(check:Record<string,unknown>,result:Record<string,unknown>):void{assert(equal({...check,schema:ATTACH_SCHEMA,lineage:{...record(check.lineage),history_reset:true,project_published:true}},result),'stinger_attach_check_mismatch','Publishing output differs from the exact nonpublishing check.',422);}
/** Independent append-only oracle: existing authored source, including hidden layout, stays byte-exact. */
export function validateAttachedSource(before:Buffer,after:Buffer,definition:string):void {
 parseOverlayDefinition(definition);const newline=before.includes(Buffer.from('\r\n'))?'\r\n':'\n';
 const suffix=(before.length&&before[before.length-1]!==10?newline:'')+'[[author_metadata]]'+newline+'id = "bugu.stinger-overlay.v1"'+newline+'optional = true'+newline+'value = '+JSON.stringify(definition)+newline;
 assert(after.equals(Buffer.concat([before,Buffer.from(suffix)])),'stinger_attach_source_changed','Attachment must append exactly one metadata entry and retain every original source byte.',422);
}
