import {MEDIA_LEDGER_NAME,validateMediaLedgerInventory,validateCurrentMediaLedger} from './media_source_ledger.ts';
/** Dependency-free bounded ZIP (stored entries). Never edits or sanitizes source. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {isDeepStrictEqual} from 'node:util';
import {assert, fields, hashString, readBounded, scanTree, sha256, writeFresh} from './safety.ts';
import {assertCurrentArtifact} from './operation_guard.ts';
import {parseSupportedV3Policy} from './graph_v3.ts';
import type {Artifact, DraftV3, OperationSnapshot, PortableExport, SessionSnapshot} from './contracts.ts';
export const EXPORT_LIMITS=Object.freeze({projectBytes:20*1024*1024,zipBytes:32*1024*1024,entries:1024});
const AUTH=['project.toml','author-spec.json','source-provenance-v3.json','.sme-v3-history/origin.toml','.sme-v3-history/journal.json'];
export type ZipEntry={path:string;data:Buffer;directory?:boolean};
export function safeArchiveName(name:string):void {
 assert(name.length<=240&&name===name.normalize('NFC')&&!/[^\x20-\x7e]|[\\:<>"|?*]/.test(name)&&!name.startsWith('/')&&!name.endsWith('/'),'unsafe_export_name','Unsafe portable archive name.',409);
 for(const part of name.split('/'))assert(part!=='.'&&part!=='..'&&part.length>0&&!/[ .]$/.test(part)&&!/^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(part),'unsafe_export_name','Unsafe portable archive component.',409);
}
export function validateExportNames(entries:ZipEntry[]):void {
 assert(entries.length<=EXPORT_LIMITS.entries,'export_limit','Too many portable entries.',409);const seen=new Set<string>();
 for(const e of entries){safeArchiveName(e.path);const k=e.path.toLowerCase();assert(!seen.has(k),'unsafe_export_name','Duplicate or case-colliding portable entries.',409);seen.add(k);}
 for(const e of entries)for(let p=path.posix.dirname(e.path);p!=='.';p=path.posix.dirname(p))assert(!entries.some(x=>x.path.toLowerCase()===p.toLowerCase()&&!x.directory),'unsafe_export_name','Archive file conflicts with a directory.',409);
}
export function crc32(bytes:Buffer):number {let crc=0xffffffff;for(const b of bytes){crc^=b;for(let i=0;i<8;i++)crc=(crc>>>1)^((crc&1)?0xedb88320:0);}return (crc^0xffffffff)>>>0;}
export function storedZip(entries:ZipEntry[],check=()=>{}):Buffer {
 validateExportNames(entries);const chunks:Buffer[]=[],central:Buffer[]=[];let offset=0;
 for(const e of entries){check();const name=Buffer.from(e.path+(e.directory?'/':'')),data=e.data,crc=crc32(data);assert(!e.directory||data.length===0,'invalid_export','Directory contains bytes.');const h=Buffer.alloc(30);h.writeUInt32LE(0x04034b50);h.writeUInt16LE(20,4);h.writeUInt16LE(0x800,6);h.writeUInt16LE(0x21,12);h.writeUInt32LE(crc,14);h.writeUInt32LE(data.length,18);h.writeUInt32LE(data.length,22);h.writeUInt16LE(name.length,26);
 const c=Buffer.alloc(46);c.writeUInt32LE(0x02014b50);c.writeUInt16LE(20,4);c.writeUInt16LE(20,6);c.writeUInt16LE(0x800,8);c.writeUInt16LE(0x21,14);c.writeUInt32LE(crc,16);c.writeUInt32LE(data.length,20);c.writeUInt32LE(data.length,24);c.writeUInt16LE(name.length,28);c.writeUInt32LE(e.directory?16:0,38);c.writeUInt32LE(offset,42);chunks.push(h,name,data);central.push(c,name);offset+=h.length+name.length+data.length;assert(offset<=EXPORT_LIMITS.zipBytes,'export_limit','Portable ZIP exceeds byte limit.',409);}
 const size=central.reduce((n,b)=>n+b.length,0),end=Buffer.alloc(22);end.writeUInt32LE(0x06054b50);end.writeUInt16LE(entries.length,8);end.writeUInt16LE(entries.length,10);end.writeUInt32LE(size,12);end.writeUInt32LE(offset,16);assert(offset+size+22<=EXPORT_LIMITS.zipBytes,'export_limit','Portable ZIP exceeds byte limit.',409);check();return Buffer.concat([...chunks,...central,end]);
}
export function assertExportBinding(s:SessionSnapshot,a:Artifact,op:OperationSnapshot|undefined,request:Record<string,unknown>):asserts s is SessionSnapshot&{draft:DraftV3} {
 assert(a.draftAudition===undefined&&op?.kind!=='draft-audition','draft_audition_not_exportable','Current-draft audio is not portable. Save As and run saved Build before export.',409);
 assert(s.draft.schema==='bugu.sme.web-draft/v3'&&s.draft.authored_timing_edit===undefined&&s.draft.fixed_meter===undefined&&s.draft.fixed_meter_edit===undefined&&!s.draft.stinger_overlay&&!s.draft.fixed_sidechain,'unsupported_export','Portable export supports ordinary and exit-Cue V3 projects only.',409);
 assert(!s.draft.dirty&&!s.draft.source_dirty&&!s.draft.history_dirty&&s.actionCount===0&&s.saved,'unsaved_draft','Save source and history before export.',409);
 assert(request.expectedRevision===s.revision&&request.artifactId===a.id&&hashString(request.expectedSourceSha256)===s.draft.draft_sha256&&hashString(request.expectedPolicySha256)===s.draft.policy_sha256,'stale_export','Export binding is not current.',409);
 assert(op?.receiptStatus==='persisted','stale_artifact','Build receipt must be persisted before export.',409);assertCurrentArtifact(a,s,op);
}
function retainedAllowed(name:string,directory:boolean):boolean {
 if(name.split('/').some(part=>/(^|[._-])(launch|config|token|credential|secret|recovery|operation|session|evidence|backup|receipt|quarantine|password)([._-]|$)/i.test(part)))return false;
 if(AUTH.includes(name)||name==='.sme-v3-history')return true;
 if(directory)return /^(audio|markers|profiles|\.sme-edit-history)(\/|$)/.test(name);
 if(/^(audio)\//.test(name))return /\.(wav|f32le|pcm)$/i.test(name);
 if(/^(markers|profiles|\.sme-edit-history)\//.test(name))return /\.(json|toml|sme|txt)$/.test(name)||name.endsWith('/.gitkeep');
 return [MEDIA_LEDGER_NAME,'.gitignore','graph-create-policy.json','constant-tempo-author.json','scene-script.json','source-provenance.json','scene-author-v1.json','scene-author-v2.json','LICENSES.toml','README.md','README.txt'].includes(name);
}
export async function packagePortableProject(input:{root:string;seal:string;draft:DraftV3;revision:number;artifact:Artifact;wavPath:string;output:string;tools:{projectV3:{sha256:string};runtimeV3:{sha256:string}};check?:()=>void}):Promise<{sha256:string;bytes:number;manifest:Record<string,unknown>}> {
 assert(input.draft.fixed_meter===undefined&&input.draft.fixed_meter_edit===undefined,'unsupported_export','Fixed-meter portable export is not supported.',409);
 assert(input.artifact.draftAudition===undefined,'draft_audition_not_exportable','Current-draft audition cannot enter a portable package.',409);
 await validateCurrentMediaLedger(input.root,input.draft);
 const check=input.check||(()=>{});check();assert(!input.draft.dirty&&!input.draft.source_dirty&&!input.draft.history_dirty&&!input.draft.stinger_overlay&&!input.draft.fixed_sidechain,'unsupported_export','A clean ordinary or Cue V3 project is required.',409);
 assert((await scanTree(input.root,EXPORT_LIMITS.projectBytes)).hash===input.seal,'source_changed','Project inventory changed before export.',409);
 const entries:ZipEntry[]=[{path:'project',data:Buffer.alloc(0),directory:true}],local=new Map<string,ZipEntry>();
 async function walk(dir:string,prefix=''){check();for(const name of (await fs.readdir(dir)).sort()){check();const rel=prefix+name;safeArchiveName(rel);const file=path.join(dir,name),st=await fs.lstat(file);assert(st.isDirectory()||st.isFile(),'unsafe_path','Only regular files and directories can be exported.',409);assert(retainedAllowed(rel,st.isDirectory()),'unsupported_export_entry','Unexpected retained entry cannot be safely exported. The entire project was left unchanged.',409);const e={path:'project/'+rel,data:st.isDirectory()?Buffer.alloc(0):await readBounded(file,EXPORT_LIMITS.projectBytes),directory:st.isDirectory()};entries.push(e);local.set(rel,e);assert(entries.length<EXPORT_LIMITS.entries,'export_limit','Too many portable entries.',409);if(st.isDirectory())await walk(file,rel+'/');}}
 await walk(input.root);validateExportNames(entries);const get=(name:string)=>{const e=local.get(name);assert(e&&!e.directory,'invalid_export_inventory','Required native project file is missing.',409);return e.data;};
 if(local.has('.gitignore'))assert(['.sme-recovery/\n','/.sme-recovery/\n'].includes(get('.gitignore').toString('utf8')),'unsupported_export_entry','Unexpected retained ignore configuration.',409);
 for(const name of AUTH)get(name);parseSupportedV3Policy(get('author-spec.json').toString('utf8'));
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
 entries.push({path:'audio',directory:true,data:Buffer.alloc(0)},{path:'audio/preview.wav',data:wav},{path:'README.txt',data:Buffer.from('Bugu editable V3 project export\n\nExtract the complete archive into a fresh directory. Register the extracted project/ directory in a trusted Bugu local-editor launch configuration with the matching V3 authoring and runtime tool identities listed in manifest.json. Do not open audio/ or a compiled bundle as a project. Launch configuration, credentials and executables are deliberately not included.\n\nproject/ preserves the complete accepted source, retained media, policy, provenance and native undo/redo history byte-for-byte. The saved default route is unchanged. audio/preview.wav is the successful offline render identified by artifact.routeAudition, which may be a temporary custom route. Reopening uses savedDefaultRoute, not that temporary route. Verify manifest inventory SHA-256 values before reopening. Manifest inventory excludes manifest.json itself; the download receipt binds the complete ZIP.\n')});
 const manifest={schema:'bugu.sme.portable-project/v1',project:{root:'project/',sourceSha256:d.draft_sha256,policySha256:d.policy_sha256,authoritySha256:d.authority_sha256,savedRevision:d.saved_revision,documentRevision:d.document_revision,generation:d.generation,treeSha256:input.seal},sessionRevision:input.revision,artifact:{id:input.artifact.id,sha256:input.artifact.sha256,bytes:input.artifact.bytes,path:'audio/preview.wav',routeAudition:input.artifact.routeAudition},savedDefaultRoute:{stateIds:d.route.state_ids,edgeIds:d.route.edge_ids,scriptSha256:d.script_sha256,provenanceSha256:d.provenance_sha256,routeBindingSha256:d.route_binding_sha256},tools:{projectV3:{sha256:hashString(input.tools.projectV3.sha256)},runtimeV3:{sha256:hashString(input.tools.runtimeV3.sha256)}},inventoryScope:'all entries except manifest.json',inventory:entries.map(e=>({path:e.path,kind:e.directory?'directory':'file',bytes:e.data.length,sha256:sha256(e.data)}))};
 entries.push({path:'manifest.json',data:Buffer.from(JSON.stringify(manifest,null,2)+'\n')});check();assert((await scanTree(input.root,EXPORT_LIMITS.projectBytes)).hash===input.seal,'source_changed','Project changed during export.',409);const zip=storedZip(entries,check);await writeFresh(input.output,zip);check();assert(sha256(await readBounded(input.output,EXPORT_LIMITS.zipBytes))===sha256(zip),'export_changed','Written ZIP failed integrity verification.',409);return {sha256:sha256(zip),bytes:zip.length,manifest};
}
export function assertCurrentExport(value:PortableExport,s:SessionSnapshot,operation:OperationSnapshot|undefined):void {
 assert(operation?.kind==='export'&&operation.status==='succeeded'&&operation.receiptStatus==='persisted'&&operation.sessionId===s.id&&isDeepStrictEqual(operation.portableExport,value)&&s.revision===value.revision&&!s.draft.dirty&&s.draft.draft_sha256===value.sourceSha256&&s.artifact?.id===value.artifactId,'stale_export','This portable package is no longer current or its receipt is unconfirmed.',409);
}
