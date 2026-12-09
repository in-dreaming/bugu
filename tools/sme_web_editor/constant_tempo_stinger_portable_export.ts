/** Explicit constant-tempo Stinger portable format. Legacy export remains isolated. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {isDeepStrictEqual} from 'node:util';
import {MEDIA_LEDGER_NAME,validateMediaLedgerInventory,validateCurrentMediaLedger} from './media_source_ledger.ts';
import {assert,fields,hashString,readBounded,scanTree,sha256,writeFresh} from './safety.ts';
import {parseV3PolicyFacts,supportsConstantTempoStingerArrangement} from './graph_v3.ts';
import {isConstantTempo} from './constant_tempo.ts';
import {parseOverlayDefinition,validateOverlayAudio,triggerFrame} from './stinger_source.ts';
import {EXPORT_LIMITS,safeArchiveName,validateExportNames,storedZip,type ZipEntry} from './portable_export.ts';
import type {Artifact,DraftV3,OperationSnapshot,SessionSnapshot,PortableExport} from './contracts.ts';
const AUTH=['project.toml','author-spec.json','source-provenance-v3.json','.sme-v3-history/origin.toml','.sme-v3-history/journal.json'];
export const CONSTANT_TEMPO_STINGER_PORTABLE_SCHEMA='bugu.sme.constant-tempo-stinger-portable-project/v1';
export const CONSTANT_TEMPO_STINGER_TOOL_ROLES=['constantTempoStingerProjectV1','constantTempoStingerPublisherV1','constantTempoStingerRuntimeV1'] as const;
export type ConstantTempoStingerPortableTools=Record<typeof CONSTANT_TEMPO_STINGER_TOOL_ROLES[number],{sha256:string}>;
export function supportsConstantTempoStingerPortable(draft:unknown):draft is DraftV3 {
 if(!draft||typeof draft!=='object')return false;const d=draft as DraftV3 & {constant_tempo_stinger_edit?:unknown};
 return d.schema==='bugu.sme.web-draft/v3'&&isConstantTempo(d.constant_tempo)&&!!d.stinger_overlay&&d.stinger_overlay.runtime_qualified===false&&d.stinger_overlay.requires_explicit_overlay_bundle===true&&!d.cue_timing&&!d.fixed_sidechain&&isDeepStrictEqual(d.constant_tempo_stinger_edit,{schema:'bugu.sme.constant-tempo-stinger-edit/v1'})&&(d.constant_tempo_stinger_arrangement===undefined||supportsConstantTempoStingerArrangement(d));
}
export function validateConstantTempoStingerOverlayArtifact(value:unknown,definition:string):void {
 const d=parseOverlayDefinition(definition),a=fields(value,['eventId','sync','requestedFrame','effectiveFrame','boundaryFrame','drainedFrame','acknowledged']);
 triggerFrame(a.requestedFrame);
 assert(a.eventId===d.stinger_id&&a.sync===d.sync&&a.acknowledged===true&&Number.isSafeInteger(a.effectiveFrame)&&Number(a.effectiveFrame)>=Number(a.requestedFrame)&&a.boundaryFrame===Number(a.effectiveFrame)+d.frames&&Number.isSafeInteger(a.drainedFrame)&&Number(a.drainedFrame)>=Number(a.boundaryFrame),'invalid_overlay_artifact','Invalid completed Stinger observation.',422);
}
export function assertConstantTempoStingerExportBinding(s:SessionSnapshot,a:Artifact,op:OperationSnapshot|undefined,request:Record<string,unknown>):asserts s is SessionSnapshot&{draft:DraftV3} {
 assert(!a.draftAudition&&!a.constantTempoStingerDraft&&op?.kind!=='draft-audition','draft_audition_not_exportable','Save and build before exporting.',409);
 assert(supportsConstantTempoStingerPortable(s.draft)&&!a.sidechain&&!a.routeAudition,'unsupported_export','An explicitly qualified constant-tempo Stinger saved Build is required.',409);
 assert(!s.draft.dirty&&!s.draft.source_dirty&&!s.draft.history_dirty&&s.actionCount===0&&s.saved,'unsaved_draft','Save source and history before exporting.',409);
 assert(request.expectedRevision===s.revision&&request.artifactId===a.id&&hashString(request.expectedSourceSha256)===s.draft.draft_sha256&&hashString(request.expectedPolicySha256)===s.draft.policy_sha256,'stale_export','Export binding changed.',409);
 assert(op?.kind==='build'&&op.status==='succeeded'&&op.receiptStatus==='persisted'&&op.sessionId===s.id&&a.revision===s.revision&&isDeepStrictEqual(a,op.artifact)&&isDeepStrictEqual(a,s.artifact),'stale_artifact','Saved Build completion is not current and persisted.',409);
 assert(isDeepStrictEqual(a.constantTempoStinger,{schema:'bugu.sme.constant-tempo-stinger-artifact/v1',bpm:s.draft.constant_tempo!.bpm}),'unsupported_export','Explicit saved artifact marker is required.',409);
 validateConstantTempoStingerOverlayArtifact(a.overlay,s.draft.stinger_overlay!.definition);
}
function retainedAllowed(name:string,directory:boolean,overlayPath:string):boolean {
 if(name.split('/').some(part=>/(^|[._-])(launch|config|token|credential|secret|recovery|operation|session|evidence|backup|receipt|quarantine|password)([._-]|$)/i.test(part)))return false;
 if(name===overlayPath)return !directory;
 if(directory&&overlayPath.startsWith(name+'/'))return true;
 if(AUTH.includes(name)||name==='.sme-v3-history')return true;
 if(directory)return /^(audio|markers|profiles|\.sme-edit-history)(\/|$)/.test(name);
 if(/^(audio)\//.test(name))return /\.(wav|f32le|pcm)$/i.test(name);
 if(/^(markers|profiles|\.sme-edit-history)\//.test(name))return /\.(json|toml|sme|txt)$/.test(name)||name.endsWith('/.gitkeep');
 return [MEDIA_LEDGER_NAME,'.gitignore','graph-create-policy.json','constant-tempo-author.json','scene-script.json','source-provenance.json','scene-author-v1.json','scene-author-v2.json','LICENSES.toml','README.md','README.txt'].includes(name);
}
export async function packageConstantTempoStingerProject(input:{root:string;seal:string;draft:DraftV3;revision:number;artifact:Artifact;wavPath:string;output:string;tools:ConstantTempoStingerPortableTools;check?:()=>void}):Promise<{sha256:string;bytes:number;manifest:Record<string,unknown>}> {
 assert(input.artifact.draftAudition===undefined&&input.artifact.constantTempoStingerDraft===undefined,'draft_audition_not_exportable','Current-draft audition cannot enter a portable package.',409);
 await validateCurrentMediaLedger(input.root,input.draft);
 const check=input.check||(()=>{});check();assert(!input.draft.dirty&&!input.draft.source_dirty&&!input.draft.history_dirty&&supportsConstantTempoStingerPortable(input.draft),'unsupported_export','A clean explicitly qualified constant-tempo Stinger project is required.',409);
 const overlayPath=parseOverlayDefinition(input.draft.stinger_overlay!.definition).source_path;
 assert((await scanTree(input.root,EXPORT_LIMITS.projectBytes)).hash===input.seal,'source_changed','Project inventory changed before export.',409);
 const entries:ZipEntry[]=[{path:'project',data:Buffer.alloc(0),directory:true}],local=new Map<string,ZipEntry>();
 async function walk(dir:string,prefix=''){check();for(const name of (await fs.readdir(dir)).sort()){check();const rel=prefix+name;safeArchiveName(rel);const file=path.join(dir,name),st=await fs.lstat(file);assert(st.isDirectory()||st.isFile(),'unsafe_path','Only regular files and directories can be exported.',409);assert(retainedAllowed(rel,st.isDirectory(),overlayPath),'unsupported_export_entry','Unexpected retained entry cannot be safely exported. The entire project was left unchanged.',409);const e={path:'project/'+rel,data:st.isDirectory()?Buffer.alloc(0):await readBounded(file,EXPORT_LIMITS.projectBytes),directory:st.isDirectory()};entries.push(e);local.set(rel,e);assert(entries.length<EXPORT_LIMITS.entries,'export_limit','Too many portable entries.',409);if(st.isDirectory())await walk(file,rel+'/');}}
 await walk(input.root);validateExportNames(entries);const get=(name:string)=>{const e=local.get(name);assert(e&&!e.directory,'invalid_export_inventory','Required native project file is missing.',409);return e.data;};
 if(local.has('.gitignore'))assert(['.sme-recovery/\n','/.sme-recovery/\n'].includes(get('.gitignore').toString('utf8')),'unsupported_export_entry','Unexpected retained ignore configuration.',409);
 for(const name of AUTH)get(name);const policy=parseV3PolicyFacts(get('author-spec.json').toString('utf8'));assert(policy.mode==='constant'&&policy.bpm===input.draft.constant_tempo!.bpm,'unsupported_export','Constant-tempo policy mismatch.',409);
 const overlayDefinition=parseOverlayDefinition(input.draft.stinger_overlay!.definition),overlayAudio=get(overlayDefinition.source_path);validateOverlayAudio(overlayDefinition,overlayAudio);assert(sha256(overlayAudio)===overlayDefinition.audio_sha256,'source_changed','Stinger retained audio changed.',409);
 assert(isDeepStrictEqual(input.artifact.constantTempoStinger,{schema:'bugu.sme.constant-tempo-stinger-artifact/v1',bpm:input.draft.constant_tempo!.bpm})&&!input.artifact.routeAudition&&!input.artifact.sidechain,'unsupported_export','Unrelated artifact mode.',409);validateConstantTempoStingerOverlayArtifact(input.artifact.overlay,input.draft.stinger_overlay!.definition);
 const d=input.draft;assert(sha256(get('project.toml'))===d.draft_sha256&&sha256(get('author-spec.json'))===d.policy_sha256&&sha256(get('source-provenance-v3.json'))===d.authority_sha256,'source_changed','Source, policy or native authority changed.',409);
 const authority=fields(JSON.parse(get('source-provenance-v3.json').toString('utf8')),['schema','scope','project_sha256','origin_source_sha256','policy_sha256','journal_sha256','saved_revision','generation','sources','retained_files','retained_directories']);
 assert(authority.schema==='bugu.sme.graph-project/v3'&&authority.project_sha256===d.draft_sha256&&authority.policy_sha256===d.policy_sha256&&authority.origin_source_sha256===sha256(get('.sme-v3-history/origin.toml'))&&authority.journal_sha256===sha256(get('.sme-v3-history/journal.json'))&&authority.saved_revision===d.saved_revision&&authority.generation===d.generation,'invalid_export_inventory','Native authority does not bind the complete saved project.',409);
 assert(Array.isArray(authority.retained_files)&&Array.isArray(authority.retained_directories)&&Array.isArray(authority.sources),'invalid_export_inventory','Invalid retained inventory.',409);
 const retained=entries.filter(e=>e.path!=='project'&&!AUTH.includes(e.path.slice(8))&&e.path!=='project/.sme-v3-history');
 const files=retained.filter(e=>!e.directory).sort((a,b)=>a.path<b.path?-1:1).map(e=>({path:e.path.slice(8),bytes:e.data.length,sha256:sha256(e.data)}));const dirs=retained.filter(e=>e.directory).map(e=>e.path.slice(8)).sort();
 assert(isDeepStrictEqual(authority.retained_files,files)&&isDeepStrictEqual(authority.retained_directories,dirs),'invalid_export_inventory','Retained files or directories differ from native authority.',409);
 for(const value of authority.sources){const r=fields(value,['sound','path','bytes','sha256']);assert(typeof r.path==='string'&&local.has(r.path)&&r.bytes===get(r.path).length&&r.sha256===sha256(get(r.path)),'invalid_export_inventory','Retained media identity changed.',409);}
 validateMediaLedgerInventory(local.get(MEDIA_LEDGER_NAME)?.data,authority,get);
 check();const wav=await readBounded(input.wavPath,8*1024*1024);assert(wav.length===input.artifact.bytes&&sha256(wav)===input.artifact.sha256&&wav.subarray(0,4).toString()==='RIFF'&&wav.subarray(8,12).toString()==='WAVE','artifact_changed','Matching WAV integrity failed.',409);
 entries.push({path:'audio',directory:true,data:Buffer.alloc(0)},{path:'audio/preview.wav',data:wav},{path:'README.txt',data:Buffer.from('Bugu explicit constant-tempo Stinger editable project. Project source, policy, retained WAVs and saved history are preserved byte-for-byte. Import only with the three matching explicitly versioned tool pins. The preview is an offline completed saved Build, not Live or device playback. Archive contains no executable. Reopening never restores preview authority. Verify the complete ZIP SHA-256 independently.\n')});
 const manifest={schema:CONSTANT_TEMPO_STINGER_PORTABLE_SCHEMA,constantTempo:d.constant_tempo,stingerOverlay:d.stinger_overlay,authorCapability:{schema:'bugu.sme.constant-tempo-stinger-edit/v1'},...(d.constant_tempo_stinger_arrangement?{arrangementCapability:d.constant_tempo_stinger_arrangement}:{}),project:{root:'project/',sourceSha256:d.draft_sha256,policySha256:d.policy_sha256,authoritySha256:d.authority_sha256,savedRevision:d.saved_revision,documentRevision:d.document_revision,generation:d.generation,treeSha256:input.seal},sessionRevision:input.revision,artifact:{id:input.artifact.id,sha256:input.artifact.sha256,bytes:input.artifact.bytes,path:'audio/preview.wav',overlay:input.artifact.overlay,constantTempoStinger:input.artifact.constantTempoStinger},savedDefaultRoute:{stateIds:d.route.state_ids,edgeIds:d.route.edge_ids,scriptSha256:d.script_sha256,provenanceSha256:d.provenance_sha256,routeBindingSha256:d.route_binding_sha256},tools:Object.fromEntries(CONSTANT_TEMPO_STINGER_TOOL_ROLES.map(role=>[role,{sha256:hashString(input.tools[role]?.sha256)}])),inventoryScope:'all entries except manifest.json',inventory:entries.map(e=>({path:e.path,kind:e.directory?'directory':'file',bytes:e.data.length,sha256:sha256(e.data)}))};
 entries.push({path:'manifest.json',data:Buffer.from(JSON.stringify(manifest,null,2)+'\n')});check();assert((await scanTree(input.root,EXPORT_LIMITS.projectBytes)).hash===input.seal,'source_changed','Project changed during export.',409);const zip=storedZip(entries,check);await writeFresh(input.output,zip);check();assert(sha256(await readBounded(input.output,EXPORT_LIMITS.zipBytes))===sha256(zip),'export_changed','Written ZIP failed integrity verification.',409);return {sha256:sha256(zip),bytes:zip.length,manifest};
}

export function assertCurrentConstantTempoStingerExport(value:PortableExport,s:SessionSnapshot,op:OperationSnapshot|undefined):void {
 assert(op?.kind==='export'&&op.status==='succeeded'&&op.receiptStatus==='persisted'&&op.sessionId===s.id&&isDeepStrictEqual(op.portableExport,value)&&supportsConstantTempoStingerPortable(s.draft)&&s.saved&&s.actionCount===0&&!s.draft.dirty&&!s.draft.source_dirty&&!s.draft.history_dirty&&s.revision===value.revision&&s.draft.draft_sha256===value.sourceSha256&&s.artifact?.id===value.artifactId&&!s.artifact.draftAudition&&!s.artifact.constantTempoStingerDraft&&!s.artifact.routeAudition&&!s.artifact.sidechain,'stale_export','Versioned portable package is no longer current or persisted.',409);
 assert(isDeepStrictEqual(s.artifact.constantTempoStinger,{schema:'bugu.sme.constant-tempo-stinger-artifact/v1',bpm:s.draft.constant_tempo!.bpm}),'stale_export','Saved artifact profile changed.',409);
 validateConstantTempoStingerOverlayArtifact(s.artifact.overlay,s.draft.stinger_overlay!.definition);
}
