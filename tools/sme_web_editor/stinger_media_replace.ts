import * as fs from 'node:fs/promises';
import path from 'node:path';
import {readAuthorMetadata} from './author_metadata_source.ts';
/** Explicit resident WAV replacement into a fresh history-reset copy. Never mutates sources. */
import type {IncomingMessage} from 'node:http';
import {isDeepStrictEqual as equal} from 'node:util';
import type {DraftV3,PlanV3,SessionSnapshot} from './contracts.ts';
import {assert,fields,hashString,identity,displayName,positive,record,sha256,ApiError,readBounded} from './safety.ts';
import {parseOverlayDefinition,validateOverlayAudio} from './stinger_source.ts';
import {validateCheckpointReceipt} from './project_checkpoint.ts';
import {supportsConstantTempoStingerEdit} from './graph_v3.ts';
export const REPLACE_SCHEMA='bugu.sme.constant-tempo-stinger-media-replace-result/v1';
export const REPLACE_CHECK_SCHEMA='bugu.sme.constant-tempo-stinger-media-replace-check-result/v1';
export interface ReplaceManifest {schema:string;requestId:string;instanceId:string;name:string;expectedRevision:number;expectedDraftSha256:string;expectedPlanSha256:string;expectedOverlaySha256:string;expectedAudioSha256:string;acknowledged:true;license:'user-declared';filename:string;inputBytes:number;inputSha256:string}
export function parseReplaceManifest(value:unknown):ReplaceManifest {
 const r=fields(value,['schema','requestId','instanceId','name','expectedRevision','expectedDraftSha256','expectedPlanSha256','expectedOverlaySha256','expectedAudioSha256','acknowledged','license','filename','inputBytes','inputSha256']);
 assert(r.schema==='bugu.sme.constant-tempo-stinger-media-replace-upload/v1'&&r.acknowledged===true&&r.license==='user-declared','stinger_media_replace_acknowledgement','Acknowledge source rights and the new copy history reset.',409);
 assert(typeof r.filename==='string'&&Buffer.byteLength(r.filename)>0&&Buffer.byteLength(r.filename)<=255&&!/[\x00-\x1f\x7f]/.test(r.filename),'invalid_filename','Invalid display filename.');
 assert(Number.isSafeInteger(r.inputBytes)&&Number(r.inputBytes)>=46&&Number(r.inputBytes)<=96044&&(Number(r.inputBytes)-44)%2===0,'invalid_overlay_audio','Expected 1–48000 canonical PCM frames.');
 return {schema:r.schema,requestId:identity(r.requestId),instanceId:identity(r.instanceId),name:displayName(r.name),expectedRevision:positive(r.expectedRevision),expectedDraftSha256:hashString(r.expectedDraftSha256),expectedPlanSha256:hashString(r.expectedPlanSha256),expectedOverlaySha256:hashString(r.expectedOverlaySha256),expectedAudioSha256:hashString(r.expectedAudioSha256),acknowledged:true,license:'user-declared',filename:r.filename,inputBytes:Number(r.inputBytes),inputSha256:hashString(r.inputSha256)};
}
export function stingerMediaReplaceHead(req:Pick<IncomingMessage,'headers'>,instanceId:string):ReplaceManifest {
 assert(req.headers['content-type']==='application/octet-stream'&&!req.headers['content-encoding'],'content_type','Use unencoded canonical WAV bytes.',415);
 const header=req.headers['x-bugu-stinger-media-replace'];assert(typeof header==='string'&&header.length<=4096,'invalid_replacement_header','Missing or oversized Stinger replacement manifest.');
 let raw:unknown;try{const text=decodeURIComponent(header);const keyTokens=text.match(/\"(?:[^\"\\\x00-\x1f]|\\(?:[\"\\/bfnrt]|u[0-9a-fA-F]{4}))*\"\s*:/g)||[];const names=keyTokens.map(t=>JSON.parse(t.slice(0,t.lastIndexOf(':')).trim()));if(new Set(names).size!==names.length)throw Error('duplicate field');raw=JSON.parse(text);}catch{throw new ApiError(400,'invalid_replacement_header','Malformed or duplicate Stinger replacement manifest.');}
 const b=parseReplaceManifest(raw);assert(b.instanceId===instanceId,'instance_mismatch','Replacement belongs to another server instance.',409);
 assert(req.headers['content-length']===String(b.inputBytes)&&!req.headers['transfer-encoding'],'body_length','Replacement requires its exact bounded Content-Length.',400);return b;
}
export async function readStingerMediaReplaceBody(req:AsyncIterable<Buffer>,b:ReplaceManifest):Promise<Buffer>{let n=0;const chunks:Buffer[]=[];for await(const chunk of req){n+=chunk.length;assert(n<=b.inputBytes,'body_limit','Replacement upload exceeds its declared size.',413);chunks.push(chunk);}const wav=Buffer.concat(chunks);assert(wav.length===b.inputBytes&&sha256(wav)===b.inputSha256,'replacement_media_mismatch','Replacement bytes changed.',422);validateOverlayAudio({schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:'0000000000000001',source_path:'audio/validation.wav',audio_sha256:b.inputSha256,frames:(wav.length-44)/2,sync:'immediate'},wav);return wav;}
export function assertReplaceSource(s:SessionSnapshot,b:ReplaceManifest,plan:PlanV3):asserts s is SessionSnapshot&{draft:DraftV3}{
 assert(s.revision===b.expectedRevision,'stale_revision','The session changed. Reload its latest snapshot.',409);const d=s.draft;
 assert(d.schema==='bugu.sme.web-draft/v3'&&d.constant_tempo&&d.stinger_overlay&&supportsConstantTempoStingerEdit(d)&&!d.fixed_meter&&!d.fixed_meter_edit&&!d.fixed_sidechain&&!d.cue_timing&&!d.dirty&&!d.source_dirty&&!d.history_dirty&&s.actionCount===0&&s.saved&&plan.actions.length===0&&!Object.hasOwn(plan,'route'),'stinger_media_replace_unavailable','Resident WAV replacement requires a clean saved constant-BPM Stinger project.',409);
 const overlay=parseOverlayDefinition(d.stinger_overlay!.definition);assert(sha256(d.stinger_overlay!.definition)===b.expectedOverlaySha256&&overlay.audio_sha256===b.expectedAudioSha256&&b.inputSha256!==overlay.audio_sha256,'stale_overlay','Replacement must bind the current definition and change resident WAV bytes.',409);
 assert(d.draft_sha256===b.expectedDraftSha256&&d.plan_sha256===b.expectedPlanSha256&&sha256(JSON.stringify(plan)+'\n')===b.expectedPlanSha256,'stale_draft','The acknowledged source or complete plan changed.',409);
}
export function nativeReplaceRequest(b:ReplaceManifest,d:DraftV3){return {schema:'bugu.sme.constant-tempo-stinger-media-replace-request/v1',expected_project_sha256:d.base_project_sha256,expected_policy_sha256:d.policy_sha256,expected_provenance_sha256:d.authority_sha256,expected_overlay_sha256:b.expectedOverlaySha256,expected_audio_sha256:b.expectedAudioSha256,expected_revision:d.saved_revision,input_bytes:b.inputBytes,input_sha256:b.inputSha256,frames:(b.inputBytes-44)/2,acknowledge_history_reset:true};}
export function validateStingerMediaReplaceReceipt(value:unknown,draft:DraftV3,plan:PlanV3,planText:string,journalHash:string,historyActions:number,request:ReturnType<typeof nativeReplaceRequest>,wav:Buffer,published:boolean):Record<string,unknown>{
 const r=fields(value,['schema','compile_validation','runtime_qualified','lineage','request_sha256','media_path','before_overlay_sha256','after_overlay_sha256','before_audio_sha256','after_audio_sha256','before_frames','frames','input_bytes']),l=record(r.lineage),fail='stinger_media_replace_receipt_mismatch',old=parseOverlayDefinition(draft.stinger_overlay!.definition);
 assert(r.schema===(published?REPLACE_SCHEMA:REPLACE_CHECK_SCHEMA)&&r.compile_validation==='constant_tempo_stinger_inner'&&r.runtime_qualified===false&&l.project_published===published&&l.history_reset===published,fail,'Invalid replacement publication scope.',422);
 const nextDefinition=JSON.parse(draft.stinger_overlay!.definition);nextDefinition.audio_sha256=request.input_sha256;nextDefinition.frames=request.frames;assert(r.after_overlay_sha256===sha256(JSON.stringify(nextDefinition)),fail,'Proposed overlay must change only audio hash and frame count.',422);hashString(l.after_project_sha256);hashString(r.after_overlay_sha256);assert(l.after_project_sha256!==draft.draft_sha256,fail,'Replacement must change source metadata.',422);
 validateCheckpointReceipt({...l,project_published:true,history_reset:true,after_project_sha256:draft.draft_sha256},draft,plan,planText,journalHash,historyActions);
 assert(r.request_sha256===sha256(JSON.stringify(request)+'\n')&&r.before_overlay_sha256===sha256(draft.stinger_overlay!.definition)&&r.before_overlay_sha256===request.expected_overlay_sha256&&r.before_audio_sha256===old.audio_sha256&&r.before_audio_sha256===request.expected_audio_sha256&&r.before_frames===old.frames&&r.media_path===old.source_path&&r.after_audio_sha256===sha256(wav)&&r.after_audio_sha256===request.input_sha256&&r.after_audio_sha256!==r.before_audio_sha256&&r.input_bytes===wav.length&&r.input_bytes===request.input_bytes&&r.frames===request.frames,fail,'Replacement lost exact source, request or WAV binding.',422);
 validateOverlayAudio({...old,audio_sha256:request.input_sha256,frames:request.frames},wav);return r;
}
export function validateStingerMediaReplaceReopened(next:DraftV3,before:DraftV3,r:Record<string,unknown>):void{
 const l=record(r.lineage),fail='stinger_media_replace_reopen_mismatch';
 assert(supportsConstantTempoStingerEdit(next)&&!next.dirty&&!next.source_dirty&&!next.history_dirty&&!next.can_undo&&!next.can_redo&&next.document_revision===1&&next.saved_revision===1&&next.generation===0&&next.base_project_sha256===l.after_project_sha256&&next.draft_sha256===l.after_project_sha256&&next.authority_sha256===l.after_provenance_sha256,fail,'Replacement did not reopen as an independent clean baseline.',422);
 for(const key of ['constant_tempo','policy_sha256','script_sha256','states','edges','initial_state','route','cue_timing','layer_gain_edit','fixed_sidechain','author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit','constant_tempo_stinger_edit','constant_tempo_stinger_arrangement','constant_tempo_edit','constant_tempo_checkpoint','constant_tempo_media_update'] as const)assert(equal(next[key],before[key]),fail,`Replacement changed ${key}.`,422);
 const old=parseOverlayDefinition(before.stinger_overlay!.definition),overlay=parseOverlayDefinition(next.stinger_overlay!.definition);
 assert(sha256(next.stinger_overlay!.definition)===r.after_overlay_sha256&&equal(overlay,{...old,audio_sha256:r.after_audio_sha256,frames:r.frames}),fail,'Replacement changed protected overlay fields.',422);
 hashString(next.route_binding_sha256);hashString(next.provenance_sha256);
}
export function validateReplaceCheckPublication(check:Record<string,unknown>,result:Record<string,unknown>):void{assert(equal({...check,schema:REPLACE_SCHEMA,lineage:{...record(check.lineage),history_reset:true,project_published:true}},result),'stinger_media_replace_check_mismatch','Publishing output differs from the exact nonpublishing check.',422);}
/** Preserve every source byte outside the single existing overlay value literal. */
export function validateReplacedSource(before:Buffer,after:Buffer,oldDefinition:string,newDefinition:string):void{
 const fail='stinger_media_replace_source_changed',key='bugu.stinger-overlay.v1';
 const oldMeta=readAuthorMetadata(before),newMeta=readAuthorMetadata(after);assert(oldMeta.get(key)===oldDefinition&&newMeta.get(key)===newDefinition,fail,'Exact decoded source definition changed.',422);
 oldMeta.delete(key);newMeta.delete(key);assert(equal(oldMeta,newMeta),fail,'Other author metadata changed.',422);
 const mask=(bytes:Buffer,definition:string)=>{const text=bytes.toString('utf8');let count=0;const masked=text.replace(/^(\s*value[ \t]*=[ \t]*)("(?:[^"\\\r\n]|\\.)*"|'[^'\r\n]*')/gm,(whole,prefix,literal)=>{let decoded:string;try{decoded=literal[0]==="'"?literal.slice(1,-1):JSON.parse(literal);}catch{return whole;}if(decoded!==definition)return whole;count++;return prefix+'"__BUGU_REPLACED_OVERLAY__"';});assert(count===1,fail,'Cannot uniquely locate exact existing overlay value.',422);return masked;};
 assert(mask(before,oldDefinition)===mask(after,newDefinition),fail,'Replacement changed source bytes outside the overlay literal.',422);
}

/** Capture must not erase a target hardlink alias before native validation. */
export async function validateReplacementSourceTree(root:string,draft:DraftV3):Promise<void>{
 const definition=draft.stinger_overlay!.definition,overlay=parseOverlayDefinition(definition),target=path.join(root,overlay.source_path),st=await fs.lstat(target);
 assert(st.isFile()&&!st.isSymbolicLink()&&st.nlink===1,'aliased_overlay_media','Resident WAV must be an unaliased regular file.',409);
 const bytes=await readBounded(target,96044);validateOverlayAudio(overlay,bytes);assert(sha256(bytes)===overlay.audio_sha256,'stale_overlay','Resident WAV changed.',409);
 assert(readAuthorMetadata(await readBounded(path.join(root,'project.toml'),64*1024)).get('bugu.stinger-overlay.v1')===definition,'stale_overlay','Decoded overlay value differs from the acknowledged source.',409);
}
