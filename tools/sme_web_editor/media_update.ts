/** One immutable upload intention; canonical property order is the retry identity. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {parseCurrentMediaLedger,MEDIA_LEDGER_NAME,MEDIA_LEDGER_LIMIT} from './media_source_ledger.ts';
import {isDeepStrictEqual} from 'node:util';
import type {IncomingMessage} from 'node:http';
import type {DraftV3,PlanV3} from './contracts.ts';
import {isConstantTempo} from './constant_tempo.ts';
import {assert,displayName,fields,hashString,identity,positive,readBounded,record,sha256} from './safety.ts';
import {manifestJson} from './stem_upload.ts';
import {stemUploadRequest,readStemUploadBody} from './stem_upload_transport.ts';
import {CHECKPOINT_SCHEMA,validateCheckpointReceipt} from './project_checkpoint.ts';
export const MEDIA_UPDATE_SCHEMA='bugu.sme.media-update-result/v1';
/** A separate native declaration, not inferred from edit/checkpoint support. */
export function supportsMediaUpdate(draft:DraftV3):boolean {
 if(draft.fixed_meter!==undefined||draft.fixed_meter_edit!==undefined||draft.stinger_overlay||draft.fixed_sidechain)return false;
 if(draft.constant_tempo===undefined&&draft.constant_tempo_media_update===undefined)return true;
 const cap=draft.constant_tempo_media_update;
 return isConstantTempo(draft.constant_tempo)&&!draft.cue_timing&&Boolean(cap&&typeof cap==='object'&&!Array.isArray(cap)&&Object.keys(cap).length===1&&cap.schema==='bugu.sme.constant-tempo-media-update/v1');
}
export const MEDIA_UPDATE_LIMITS=Object.freeze({manifestBytes:8192,wavBytes:1024*1024,uploadBytes:1024*1024+8192+12,reservation:80*1024*1024});
export function parseMediaManifest(value:unknown){
 const r=fields(value,['schema','requestId','name','expectedRevision','expectedDraftSha256','expectedPlanSha256','acknowledged','soundId','filename','bytes','sha256','license']);
 assert(r.schema==='bugu.sme.media-update-upload/v1','invalid_media_update','Unsupported media update schema.');
 assert(r.acknowledged===true,'media_update_acknowledgement','Acknowledge that the new copy starts a new undo/redo history.',409);
 const text=(v:unknown,n:number)=>typeof v==='string'&&Buffer.byteLength(v)>0&&Buffer.byteLength(v)<=n&&!/\p{Cc}/u.test(v)&&Buffer.from(v).toString()===v;
 assert(text(r.soundId,255),'invalid_media_update','Invalid sound identity.');
 assert(text(r.filename,255)&&!/[\\/]/.test(String(r.filename))&&/\.wav$/i.test(String(r.filename)),'invalid_media_update','Select a WAV basename.');
 assert(text(r.license,1024)&&r.license===String(r.license).trim(),'invalid_media_update','Provide a trimmed source/license declaration.');
 const bytes=positive(r.bytes);assert(bytes>=44&&bytes<=MEDIA_UPDATE_LIMITS.wavBytes,'media_update_limit','Replacement WAV exceeds the bounded size.',413);
 return {schema:'bugu.sme.media-update-upload/v1' as const,requestId:identity(r.requestId),name:displayName(r.name),expectedRevision:positive(r.expectedRevision),expectedDraftSha256:hashString(r.expectedDraftSha256),expectedPlanSha256:hashString(r.expectedPlanSha256),acknowledged:true as const,soundId:r.soundId as string,filename:r.filename as string,bytes,sha256:hashString(r.sha256),license:r.license as string};
}
export type MediaManifest=ReturnType<typeof parseMediaManifest>;
export function mediaUpdateHead(req:Pick<IncomingMessage,'headers'>,instanceId:string){
 const request=stemUploadRequest(req,instanceId),header=req.headers['x-bugu-media-manifest'];
 assert(typeof header==='string'&&header.length<=MEDIA_UPDATE_LIMITS.manifestBytes*3,'invalid_media_update','A bounded media manifest header is required.');
 let decoded:string;try{decoded=decodeURIComponent(header);}catch{assert(false,'invalid_media_update','Invalid media manifest encoding.');}
 assert(Buffer.byteLength(decoded)<=MEDIA_UPDATE_LIMITS.manifestBytes,'media_update_limit','Manifest exceeds its byte bound.',413);
 const manifest=parseMediaManifest(manifestJson(Buffer.from(decoded)));
 assert(manifest.requestId===request.requestId&&manifest.name===request.name&&request.archiveBytes<=MEDIA_UPDATE_LIMITS.uploadBytes,'invalid_media_update','Upload headers and manifest disagree.');
 return {request,manifest};
}
export async function readMediaUpdate(req:AsyncIterable<Buffer>,head:ReturnType<typeof mediaUpdateHead>){
 const upload=await readStemUploadBody(req,head.request);assert(upload.subarray(0,8).toString('ascii')==='BUGUMED1','invalid_media_update','Unsupported media frame.');
 const size=upload.readUInt32LE(8);assert(size>0&&size<=MEDIA_UPDATE_LIMITS.manifestBytes&&12+size<upload.length,'invalid_media_update','Invalid media manifest length.');
 const manifest=parseMediaManifest(manifestJson(upload.subarray(12,12+size)));assert(isDeepStrictEqual(manifest,head.manifest),'invalid_media_update','Header and body manifest disagree.');
 const wav=Buffer.from(upload.subarray(12+size));assert(wav.length===manifest.bytes&&sha256(wav)===manifest.sha256,'invalid_media_update','Replacement length or hash mismatch.');
 return {upload,wav,manifest};
}
export function nativeMediaRequest(m:MediaManifest,beforeMedia:string){return {schema:'bugu.sme.media-update-request/v1',sound:m.soundId,expected_source_sha256:m.expectedDraftSha256,expected_media_sha256:hashString(beforeMedia),input_bytes:m.bytes,input_sha256:m.sha256,original_filename:m.filename,license:m.license};}
export function validateMediaReceipt(value:unknown,draft:DraftV3,plan:PlanV3,planText:string,journal:string,history:number,request:ReturnType<typeof nativeMediaRequest>,requestText:string,mediaPath:string){
 const r=fields(value,['schema','original_modified','history_reset','old_history_migrated','project_published','before_project_sha256','before_policy_sha256','before_provenance_sha256','before_journal_sha256','plan_sha256','current_project_sha256','after_project_sha256','after_policy_sha256','after_provenance_sha256','after_journal_sha256','saved_revision','current_revision','source_generation','source_history_actions','plan_actions','final_revision','generation','history_actions','can_undo','can_redo','request_sha256','sound','media_path','before_media_sha256','after_media_sha256','media_bytes','ledger_sha256']);
 assert(r.schema===MEDIA_UPDATE_SCHEMA&&r.request_sha256===sha256(requestText)&&r.sound===request.sound&&r.media_path===mediaPath&&r.before_media_sha256===request.expected_media_sha256&&r.after_media_sha256===request.input_sha256&&r.media_bytes===request.input_bytes,'media_update_receipt_mismatch','Native media receipt differs from captured request.',422);
 hashString(r.ledger_sha256);hashString(r.after_project_sha256);
 const base={...r};for(const key of ['request_sha256','sound','media_path','before_media_sha256','after_media_sha256','media_bytes','ledger_sha256'])delete base[key];
 validateCheckpointReceipt({...base,schema:CHECKPOINT_SCHEMA,after_project_sha256:draft.draft_sha256},draft,plan,planText,journal,history);return r;
}
export function validateMediaReopened(next:DraftV3,previous:DraftV3,r:Record<string,unknown>){
 assert(next.schema==='bugu.sme.web-draft/v3'&&!next.dirty&&!next.source_dirty&&!next.history_dirty&&!next.can_undo&&!next.can_redo&&next.document_revision===1&&next.saved_revision===1&&next.generation===0&&next.base_project_sha256===r.after_project_sha256&&next.draft_sha256===r.after_project_sha256&&next.authority_sha256===r.after_provenance_sha256,'media_update_reopen_mismatch','Updated project did not reopen with fresh history.',422);
 // Source import changes the author source identity. Layout and all arrangement semantics must not change.
 for(const key of ['constant_tempo','constant_tempo_edit','constant_tempo_checkpoint','constant_tempo_media_update','initial_state_edit','policy_sha256','script_sha256','states','edges','initial_state','route','author_layout','cue_timing','layer_gain_edit','layer_sound_swap','layer_membership_edit','stinger_overlay','fixed_sidechain'] as const)assert(isDeepStrictEqual(next[key],previous[key]),'media_update_reopen_mismatch',`Media update changed ${key}.`,422);
}

/** Only the selected declaration may change, including on repeated updates. */
export async function validateMediaLedgerTransfer(before:string,after:string,m:MediaManifest){
 const next=parseCurrentMediaLedger(await readBounded(path.join(after,MEDIA_LEDGER_NAME),MEDIA_LEDGER_LIMIT));
 let previous:unknown[];try{await fs.lstat(path.join(before,MEDIA_LEDGER_NAME));previous=parseCurrentMediaLedger(await readBounded(path.join(before,MEDIA_LEDGER_NAME),MEDIA_LEDGER_LIMIT)).sources;}catch(e){if((e as NodeJS.ErrnoException).code!=='ENOENT')throw e;const authority=record(JSON.parse((await readBounded(path.join(before,'source-provenance-v3.json'),256*1024)).toString()));assert(Array.isArray(authority.sources),'invalid_media_ledger','Missing source inventory.');previous=authority.sources.map(v=>({...record(v),declaration:'existing_baseline'}));}
 assert(previous.length===16&&next.sources.length===16,'invalid_media_ledger','Expected sixteen retained declarations.');
 for(const value of previous){const prior=record(value);const row=next.sources.find(e=>e.sound===prior.sound);assert(row,'invalid_media_ledger','Lost retained media identity.');if(prior.sound===m.soundId)assert(isDeepStrictEqual(row,{sound:m.soundId,path:prior.path,bytes:m.bytes,sha256:m.sha256,declaration:'user_declared',original_filename:m.filename,license:m.license}),'invalid_media_ledger','Selected media declaration differs from acknowledged request.');else assert(isDeepStrictEqual(row,prior),'invalid_media_ledger','An unrelated media declaration changed.');}
}

export const MEDIA_CHECK_SCHEMA='bugu.sme.media-update-check-result/v1';
export function validateMediaCheckReceipt(value:unknown,draft:DraftV3,plan:PlanV3,planText:string,journal:string,history:number,request:ReturnType<typeof nativeMediaRequest>,requestText:string,mediaPath:string){
 const r=record(value);assert(r.schema===MEDIA_CHECK_SCHEMA&&r.project_published===false&&r.history_reset===false,'media_update_check_mismatch','Native check must be nonpublishing.',422);
 validateMediaReceipt({...r,schema:MEDIA_UPDATE_SCHEMA,project_published:true,history_reset:true},draft,plan,planText,journal,history,request,requestText,mediaPath);return r;
}
export function validateMediaCheckPublication(check:Record<string,unknown>,receipt:Record<string,unknown>){
 assert(isDeepStrictEqual({...check,schema:MEDIA_UPDATE_SCHEMA,project_published:true,history_reset:true},receipt),'media_update_check_mismatch','Native publication differs from the checked candidate.',422);
}
export const MEDIA_CHECK_RECORD_SCHEMA='bugu.sme.web-media-check/v1';
export type MediaCheckRecord={schema:typeof MEDIA_CHECK_RECORD_SCHEMA;mode:'check-only';operationId:string;instanceId:string;toolSha256:string;requestSha256:string;planSha256:string;inputSha256:string;capturedSeal:string;status:'passed'|'rejected';exitCode:0|1;signal:null;stdoutSha256:string;stderrSha256:string;receipt:Record<string,unknown>|null};
export function parseMediaCheckRecord(value:unknown):MediaCheckRecord{
 const r=fields(value,['schema','mode','operationId','instanceId','toolSha256','requestSha256','planSha256','inputSha256','capturedSeal','status','exitCode','signal','stdoutSha256','stderrSha256','receipt']);
 assert(r.schema===MEDIA_CHECK_RECORD_SCHEMA&&r.mode==='check-only'&&r.signal===null&&((r.status==='passed'&&r.exitCode===0&&r.receipt!==null)||(r.status==='rejected'&&r.exitCode===1&&r.receipt===null)),'invalid_media_update_check','Invalid nonpublishing check outcome.');identity(r.operationId);identity(r.instanceId);
 for(const key of ['toolSha256','requestSha256','planSha256','inputSha256','capturedSeal','stdoutSha256','stderrSha256'])hashString(r[key]);if(r.receipt!==null)record(r.receipt);return r as unknown as MediaCheckRecord;
}
