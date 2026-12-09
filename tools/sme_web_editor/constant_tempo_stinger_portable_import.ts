import {MEDIA_LEDGER_NAME,MEDIA_LEDGER_LIMIT,validateMediaLedgerInventory,validateCurrentMediaLedger} from './media_source_ledger.ts';
/** Import only the bounded, stored ZIP dialect emitted by portable_export. No archive code runs. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {isDeepStrictEqual} from 'node:util';
import {absolute,assert,fields,hashString,safeExisting,scanTree,sha256,writeFresh} from './safety.ts';
import {EXPORT_LIMITS,storedZip,validateExportNames} from './portable_export.ts';
import type {ZipEntry} from './portable_export.ts';
import {parseV3PolicyFacts} from './graph_v3.ts';
import type {DraftV3} from './contracts.ts';
import {isConstantTempo} from './constant_tempo.ts';
import {parseOverlayDefinition,validateOverlayAudio} from './stinger_source.ts';
import {CONSTANT_TEMPO_STINGER_PORTABLE_SCHEMA,CONSTANT_TEMPO_STINGER_TOOL_ROLES,supportsConstantTempoStingerPortable,validateConstantTempoStingerOverlayArtifact,type ConstantTempoStingerPortableTools} from './constant_tempo_stinger_portable_export.ts';
export type PortableTools=ConstantTempoStingerPortableTools;
export type PortableManifest={schema:string;constantTempo:unknown;stingerOverlay:unknown;authorCapability:unknown;arrangementCapability?:unknown;project:{root:string;sourceSha256:string;policySha256:string;authoritySha256:string;savedRevision:number;documentRevision:number;generation:number;treeSha256:string};sessionRevision:number;artifact:Record<string,unknown>;savedDefaultRoute:Record<string,unknown>;tools:PortableTools;inventoryScope:string;inventory:unknown[]};
export type ParsedPortableProject={entries:ZipEntry[];manifest:PortableManifest;project:PortableManifest['project'];sha256:string;bytes:number};
const snapshots=new WeakMap<ParsedPortableProject,{entries:ZipEntry[];tree:string;manifest:PortableManifest}>();
// Match native graph_project_v3 and the editor's existing source/policy readers.
export const IMPORT_LIMITS=Object.freeze({manifestBytes:1024*1024,sourceBytes:64*1024,policyBytes:16*1024,authorityBytes:256*1024,journalBytes:1024*1024,generations:8,jsonNodes:65536});
const METADATA_LIMITS:Readonly<Record<string,number>>=Object.freeze({'project/media-source-ledger.json':MEDIA_LEDGER_LIMIT,'manifest.json':IMPORT_LIMITS.manifestBytes,'project/project.toml':IMPORT_LIMITS.sourceBytes,'project/author-spec.json':IMPORT_LIMITS.policyBytes,'project/source-provenance-v3.json':IMPORT_LIMITS.authorityBytes,'project/.sme-v3-history/origin.toml':IMPORT_LIMITS.sourceBytes,'project/.sme-v3-history/journal.json':IMPORT_LIMITS.journalBytes});
const AUTH=['project.toml','author-spec.json','source-provenance-v3.json','.sme-v3-history/origin.toml','.sme-v3-history/journal.json'];
function valid(ok:unknown,message:string):asserts ok {assert(ok,'invalid_portable_import',message);}
function json(bytes:Buffer,budget:{nodes:number}):unknown {
 // JSON.parse alone silently accepts duplicate keys, including escaped aliases.
 const text=new TextDecoder('utf-8',{fatal:true}).decode(bytes);let i=0;
 const node=()=>valid(++budget.nodes<=IMPORT_LIMITS.jsonNodes,'Portable JSON node limit exceeded.');
 const ws=()=>{while(/[\x20\t\r\n]/.test(text[i]||'!'))i++;};
 function string():string {const start=i++;while(i<text.length){if(text[i]==='\\'){i+=2;continue;}if(text[i++]==='"')return JSON.parse(text.slice(start,i));}throw Error('Unterminated JSON string');}
 function value(depth:number):void {node();valid(depth<=32,'JSON nesting limit exceeded.');ws();if(text[i]==='{'){i++;ws();const keys=new Set<string>();if(text[i]==='}'){i++;return;}for(;;){ws();valid(text[i]==='"','Invalid JSON key.');node();const k=string();valid(!keys.has(k),'Duplicate JSON key.');keys.add(k);ws();valid(text[i++]===':','Invalid JSON object.');value(depth+1);ws();if(text[i]==='}'){i++;return;}valid(text[i++]===',','Invalid JSON object.');}}else if(text[i]==='['){i++;ws();if(text[i]===']'){i++;return;}for(;;){value(depth+1);ws();if(text[i]===']'){i++;return;}valid(text[i++]===',','Invalid JSON array.');}}else if(text[i]==='"')string();else{const m=/^(?:true|false|null|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?)/.exec(text.slice(i));valid(m,'Invalid JSON value.');i+=m[0].length;}}
 value(0);ws();valid(i===text.length,'Trailing JSON data.');return JSON.parse(text);
}
function retainedAllowed(name:string,directory:boolean,overlayPath:string):boolean {
 if(name.split('/').some(part=>/(^|[._-])(launch|config|token|credential|secret|recovery|operation|session|evidence|backup|receipt|quarantine|password)([._-]|$)/i.test(part)))return false;
 if(name===overlayPath)return !directory;
 if(directory&&overlayPath.startsWith(name+'/'))return true;
 if(AUTH.includes(name))return !directory;if(name==='.sme-v3-history')return directory;
 if(directory)return /^(audio|markers|profiles|\.sme-edit-history)(\/|$)/.test(name);
 if(/^audio\//.test(name))return /\.(wav|f32le|pcm)$/i.test(name);
 if(/^(markers|profiles|\.sme-edit-history)\//.test(name))return /\.(json|toml|sme|txt)$/.test(name)||name.endsWith('/.gitkeep');
 return [MEDIA_LEDGER_NAME,'.gitignore','graph-create-policy.json','constant-tempo-author.json','scene-script.json','source-provenance.json','scene-author-v1.json','scene-author-v2.json','LICENSES.toml','README.md','README.txt'].includes(name);
}
function integer(v:unknown,min=0):void {valid(Number.isSafeInteger(v)&&Number(v)>=min,'Invalid portable integer.');}
function route(value:unknown,audition=false):Record<string,unknown>{
 const r=fields(value,audition?['schema','mode','stateIds','edgeIds','sourceSha256','policySha256','scriptSha256','provenanceSha256','routeBindingSha256','planSha256','stopAtFrame']:['stateIds','edgeIds','scriptSha256','provenanceSha256','routeBindingSha256']);
 for(const k of ['stateIds','edgeIds'])valid(Array.isArray(r[k])&&(r[k] as unknown[]).length<=1024&&(r[k] as unknown[]).every(x=>typeof x==='string'&&x.length>0&&x.length<=255&&!/[\x00-\x1f\x7f]/.test(x)),'Invalid route identities.');
 valid((r.stateIds as unknown[]).length>0&&(r.edgeIds as unknown[]).length===(r.stateIds as unknown[]).length-1,'Invalid route shape.');
 for(const k of ['scriptSha256','provenanceSha256','routeBindingSha256',...(audition?['sourceSha256','policySha256','planSha256']:[])])hashString(r[k]);
 if(audition){valid(r.schema==='bugu.sme.route-audition/v1'&&(r.mode==='default'||r.mode==='custom'),'Unsupported audition.');integer(r.stopAtFrame,1);}return r;
}
export function parseConstantTempoStingerProject(zip:Buffer,tools:PortableTools):ParsedPortableProject {
 valid(Buffer.isBuffer(zip)&&zip.length>=22&&zip.length<=EXPORT_LIMITS.zipBytes,'Portable ZIP byte limit exceeded.');
 const end=zip.length-22;valid(zip.readUInt32LE(end)===0x06054b50,'Missing canonical ZIP end.');
 const count=zip.readUInt16LE(end+10),start=zip.readUInt32LE(end+16),size=zip.readUInt32LE(end+12);
 valid(count>0&&count<=EXPORT_LIMITS.entries&&start+size===end,'Invalid ZIP directory bounds.');
 const entries:ZipEntry[]=[],jsonBudget={nodes:0};let cursor=start,totalBytes=0;
 for(let n=0;n<count;n++){
  valid(cursor+46<=end&&zip.readUInt32LE(cursor)===0x02014b50,'Invalid ZIP directory.');
  const length=zip.readUInt16LE(cursor+28),offset=zip.readUInt32LE(cursor+42),bytes=zip.readUInt32LE(cursor+24);
  valid(length>0&&length<=241&&cursor+46+length<=end&&offset+30<=start,'Invalid ZIP entry bounds.');
  const raw=zip.subarray(cursor+46,cursor+46+length);valid(raw.every(b=>b>=0x20&&b<=0x7e),'Non-ASCII ZIP path.');const name=raw.toString('ascii'),directory=name.endsWith('/');
  // Bound metadata before copying or decoding it, even if its JSON/UTF-8 is malformed.
  if(Object.hasOwn(METADATA_LIMITS,name))valid(bytes<=METADATA_LIMITS[name],`Portable metadata byte limit exceeded: ${name}.`);
  const dataStart=offset+30+zip.readUInt16LE(offset+26);totalBytes+=bytes;valid(dataStart+bytes<=start&&totalBytes<=EXPORT_LIMITS.zipBytes,'Invalid ZIP payload bounds.');
  entries.push({path:directory?name.slice(0,-1):name,directory,data:Buffer.from(zip.subarray(dataStart,dataStart+bytes))});cursor+=46+length;
 }
 valid(cursor===end,'Unexpected central directory data.');validateExportNames(entries);
 // Exact reconstruction verifies every header field, CRC, offsets, local/central
 // agreement, versions, attributes, flags, timestamps and absence of extras/gaps.
 valid(storedZip(entries).equals(zip),'Noncanonical, corrupted or unsupported ZIP.');
 const map=new Map(entries.map(e=>[e.path,e]));
 const get=(p:string):Buffer=>{const e=map.get(p);valid(e&&!e.directory,'Required portable file missing.');return e.data;};
 const rawManifest=json(get('manifest.json'),jsonBudget);valid(rawManifest!==null&&typeof rawManifest==='object'&&!Array.isArray(rawManifest),'Invalid portable manifest.');const early=rawManifest as Record<string,unknown>;valid(early.schema===CONSTANT_TEMPO_STINGER_PORTABLE_SCHEMA,'Unsupported portable manifest.');const earlyOverlay=fields(early.stingerOverlay,['definition','runtime_qualified','requires_explicit_overlay_bundle']);const overlayPath=parseOverlayDefinition(earlyOverlay.definition).source_path;
 for(const e of entries){const root=['project','audio'].includes(e.path);valid(root?!!e.directory:e.path.startsWith('project/')?retainedAllowed(e.path.slice(8),!!e.directory,overlayPath):['audio/preview.wav','README.txt','manifest.json'].includes(e.path)&&!e.directory,'Unsupported archive entry.');for(let p=path.posix.dirname(e.path);p!=='.';p=path.posix.dirname(p))valid(map.get(p)?.directory,'Missing explicit parent directory.');valid(e.path.split('/').length<=26,'Archive depth limit exceeded.');}

 valid(map.get('project')?.directory&&map.get('audio')?.directory,'Missing portable roots.');get('README.txt');
 const m=fields(rawManifest,['schema','constantTempo','stingerOverlay','authorCapability','project','sessionRevision','artifact','savedDefaultRoute','tools','inventoryScope','inventory'],['arrangementCapability']);
 valid(m.schema===CONSTANT_TEMPO_STINGER_PORTABLE_SCHEMA&&m.inventoryScope==='all entries except manifest.json','Unsupported portable manifest.');
 const inventory=entries.filter(e=>e.path!=='manifest.json').map(e=>({path:e.path,kind:e.directory?'directory':'file',bytes:e.data.length,sha256:sha256(e.data)}));valid(isDeepStrictEqual(m.inventory,inventory),'Manifest inventory mismatch.');
 const p=fields(m.project,['root','sourceSha256','policySha256','authoritySha256','savedRevision','documentRevision','generation','treeSha256']);valid(p.root==='project/','Invalid project root.');for(const k of ['sourceSha256','policySha256','authoritySha256','treeSha256'])hashString(p[k]);for(const k of ['savedRevision','documentRevision'])integer(p[k],1);integer(p.generation);valid(Number(p.generation)<=IMPORT_LIMITS.generations,'Portable generation limit exceeded.');integer(m.sessionRevision,1);valid(p.savedRevision===p.documentRevision,'Unsaved portable document.');
 const pinned=fields(m.tools,[...CONSTANT_TEMPO_STINGER_TOOL_ROLES]);for(const k of CONSTANT_TEMPO_STINGER_TOOL_ROLES){const t=fields(pinned[k],['sha256']);valid(hashString(t.sha256)===hashString(tools[k].sha256),'Portable tool identity mismatch.');}
 for(const [file,key] of [['project.toml','sourceSha256'],['author-spec.json','policySha256'],['source-provenance-v3.json','authoritySha256']])valid(sha256(get('project/'+file))===p[key],'Project identity mismatch.');
 const policy=parseV3PolicyFacts(get('project/author-spec.json').toString('utf8'));valid(isConstantTempo(m.constantTempo)&&policy.mode==='constant'&&policy.bpm===m.constantTempo.bpm,'Immutable tempo differs from policy.');
 valid(isDeepStrictEqual(m.authorCapability,{schema:'bugu.sme.constant-tempo-stinger-edit/v1'}),'Explicit author capability missing.');
 if(m.arrangementCapability!==undefined)valid(isDeepStrictEqual(m.arrangementCapability,{schema:'bugu.sme.constant-tempo-stinger-arrangement/v1'}),'Invalid explicit arrangement capability.');
 const overlay=fields(m.stingerOverlay,['definition','runtime_qualified','requires_explicit_overlay_bundle']);valid(overlay.runtime_qualified===false&&overlay.requires_explicit_overlay_bundle===true,'Invalid source-only overlay.');const definition=parseOverlayDefinition(overlay.definition),audio=get('project/'+definition.source_path);validateOverlayAudio(definition,audio);valid(sha256(audio)===definition.audio_sha256,'Retained Stinger media mismatch.');
 if(map.has('project/.gitignore'))valid(['.sme-recovery/\n','/.sme-recovery/\n'].includes(get('project/.gitignore').toString('utf8')),'Unsupported ignore configuration.');
 const a=fields(json(get('project/source-provenance-v3.json'),jsonBudget),['schema','scope','project_sha256','origin_source_sha256','policy_sha256','journal_sha256','saved_revision','generation','sources','retained_files','retained_directories']);
 valid(a.schema==='bugu.sme.graph-project/v3'&&a.scope==='content_binding_and_complete_replay_not_signed_ancestry'&&a.project_sha256===p.sourceSha256&&a.policy_sha256===p.policySha256&&a.saved_revision===p.savedRevision&&a.generation===p.generation&&a.origin_source_sha256===sha256(get('project/.sme-v3-history/origin.toml'))&&a.journal_sha256===sha256(get('project/.sme-v3-history/journal.json')),'Native authority mismatch.');
 const project=entries.filter(e=>e.path.startsWith('project/')),retained=project.filter(e=>!AUTH.includes(e.path.slice(8))&&e.path!=='project/.sme-v3-history');
 valid(project.reduce((n,e)=>n+e.data.length,0)<=EXPORT_LIMITS.projectBytes,'Project byte limit exceeded.');
 valid(isDeepStrictEqual(a.retained_files,retained.filter(e=>!e.directory).sort((a,b)=>a.path<b.path?-1:1).map(e=>({path:e.path.slice(8),bytes:e.data.length,sha256:sha256(e.data)})))&&isDeepStrictEqual(a.retained_directories,retained.filter(e=>e.directory).map(e=>e.path.slice(8)).sort()),'Native retained inventory mismatch.');
 valid(Array.isArray(a.sources)&&a.sources.length<=EXPORT_LIMITS.entries,'Invalid native sources.');const sounds=new Set<string>();for(const source of a.sources){const s=fields(source,['sound','path','bytes','sha256']);valid(typeof s.sound==='string'&&s.sound.length>0&&!sounds.has(s.sound)&&typeof s.path==='string'&&s.path.startsWith('audio/'),'Invalid native media identity.');sounds.add(s.sound);const b=get('project/'+s.path);valid(s.bytes===b.length&&s.sha256===sha256(b),'Native media mismatch.');}
 validateMediaLedgerInventory(map.get('project/'+MEDIA_LEDGER_NAME)?.data,a,name=>get('project/'+name));
 const j=fields(json(get('project/.sme-v3-history/journal.json'),jsonBudget),['schema','origin_source_sha256','policy_sha256','generations']);valid(j.schema==='bugu.sme.graph-project-history/v3'&&j.origin_source_sha256===a.origin_source_sha256&&j.policy_sha256===a.policy_sha256&&Array.isArray(j.generations)&&j.generations.length===p.generation,'Native history identity mismatch.');
 if(j.generations.length){const last=fields(j.generations[j.generations.length-1],['plan','after_project_sha256','after_revision']);valid(typeof last.plan==='string'&&last.after_project_sha256===p.sourceSha256&&last.after_revision===p.savedRevision,'Native final history binding mismatch.');}
 const digest=createHash('sha256');function walk(prefix:string){for(const e of project.filter(e=>path.posix.dirname(e.path)===prefix).sort((a,b)=>a.path<b.path?-1:1)){digest.update(JSON.stringify([e.path.slice(8),e.directory?'directory':'file'])+'\n');if(e.directory)walk(e.path);else digest.update(sha256(e.data));}}walk('project');valid(digest.digest('hex')===p.treeSha256,'Project tree mismatch.');
 const artifact=fields(m.artifact,['id','sha256','bytes','path','overlay','constantTempoStinger']);valid(typeof artifact.id==='string'&&/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/.test(artifact.id)&&artifact.path==='audio/preview.wav','Invalid retained preview identity.');const wav=get('audio/preview.wav');valid(wav.length<=8*1024*1024&&wav.length>=12&&wav.length===artifact.bytes&&sha256(wav)===artifact.sha256&&wav.subarray(0,4).toString()==='RIFF'&&wav.subarray(8,12).toString()==='WAVE','Retained preview mismatch.');
 valid(isDeepStrictEqual(artifact.constantTempoStinger,{schema:'bugu.sme.constant-tempo-stinger-artifact/v1',bpm:m.constantTempo.bpm}),'Saved artifact profile differs.');validateConstantTempoStingerOverlayArtifact(artifact.overlay,overlay.definition as string);route(m.savedDefaultRoute);
 const manifest=m as PortableManifest,result={entries:entries.map(e=>({...e,data:Buffer.from(e.data)})),manifest,project:manifest.project,sha256:sha256(zip),bytes:zip.length};snapshots.set(result,{entries:project,tree:String(p.treeSha256),manifest:structuredClone(manifest)});return result;
}
/** Creates the destination, never overwrites or deletes anything; cancellation leaves owned partial output. */
export async function extractConstantTempoStingerProject(parsed:ParsedPortableProject,freshOutput:string,check=()=>{}):Promise<void>{
 const snapshot=snapshots.get(parsed);valid(snapshot,'Only a validated portable object can be extracted.');const root=absolute(freshOutput);check();await safeExisting(path.dirname(root),'directory');await fs.mkdir(root,{mode:0o700});
 for(const e of snapshot.entries){check();const target=path.join(root,e.path.slice(8));await safeExisting(path.dirname(target),'directory');if(e.directory)await fs.mkdir(target,{mode:0o700});else await writeFresh(target,e.data);}
 check();valid((await scanTree(root,EXPORT_LIMITS.projectBytes)).hash===snapshot.tree,'Extracted project integrity mismatch.');await validateCurrentMediaLedger(root);check();
}

/** Required after native preview, before registering the extracted project. */
export function validateConstantTempoStingerImportedDraft(parsed:ParsedPortableProject,draft:DraftV3):void {
 const snapshot=snapshots.get(parsed);valid(snapshot,'Import was not parsed by the explicit versioned reader.');const m=snapshot.manifest,p=m.project;
 valid(supportsConstantTempoStingerPortable(draft)&&!draft.dirty&&!draft.source_dirty&&!draft.history_dirty,'Imported project is not a clean explicitly qualified Stinger project.');
 valid(draft.draft_sha256===p.sourceSha256&&draft.policy_sha256===p.policySha256&&draft.authority_sha256===p.authoritySha256&&draft.saved_revision===p.savedRevision&&draft.document_revision===p.documentRevision&&draft.generation===p.generation,'Native imported identity mismatch.');
 valid(isDeepStrictEqual(draft.constant_tempo_stinger_arrangement,m.arrangementCapability),'Native imported arrangement capability differs.');
 valid(isDeepStrictEqual(draft.constant_tempo,m.constantTempo)&&isDeepStrictEqual(draft.stinger_overlay,m.stingerOverlay),'Native imported tempo or Stinger differs.');
 valid(isDeepStrictEqual(m.savedDefaultRoute,{stateIds:draft.route.state_ids,edgeIds:draft.route.edge_ids,scriptSha256:draft.script_sha256,provenanceSha256:draft.provenance_sha256,routeBindingSha256:draft.route_binding_sha256}),'Native default route differs from archive.');
}

/** Canonical bounded ZIP/schema preflight only. Never extracts or chooses a fallback parser. */
export function inspectPortableProjectSchema(zip:Buffer):string {
 valid(Buffer.isBuffer(zip)&&zip.length>=22&&zip.length<=EXPORT_LIMITS.zipBytes,'Portable ZIP byte limit exceeded.');
 const end=zip.length-22;valid(zip.readUInt32LE(end)===0x06054b50,'Missing canonical ZIP end.');
 const count=zip.readUInt16LE(end+10),start=zip.readUInt32LE(end+16),size=zip.readUInt32LE(end+12);
 valid(count>0&&count<=EXPORT_LIMITS.entries&&start+size===end,'Invalid ZIP directory bounds.');
 const entries:ZipEntry[]=[],jsonBudget={nodes:0};let cursor=start,totalBytes=0;
 for(let n=0;n<count;n++){
  valid(cursor+46<=end&&zip.readUInt32LE(cursor)===0x02014b50,'Invalid ZIP directory.');
  const length=zip.readUInt16LE(cursor+28),offset=zip.readUInt32LE(cursor+42),bytes=zip.readUInt32LE(cursor+24);
  valid(length>0&&length<=241&&cursor+46+length<=end&&offset+30<=start,'Invalid ZIP entry bounds.');
  const raw=zip.subarray(cursor+46,cursor+46+length);valid(raw.every(b=>b>=0x20&&b<=0x7e),'Non-ASCII ZIP path.');const name=raw.toString('ascii'),directory=name.endsWith('/');
  // Bound metadata before copying or decoding it, even if its JSON/UTF-8 is malformed.
  if(Object.hasOwn(METADATA_LIMITS,name))valid(bytes<=METADATA_LIMITS[name],`Portable metadata byte limit exceeded: ${name}.`);
  const dataStart=offset+30+zip.readUInt16LE(offset+26);totalBytes+=bytes;valid(dataStart+bytes<=start&&totalBytes<=EXPORT_LIMITS.zipBytes,'Invalid ZIP payload bounds.');
  entries.push({path:directory?name.slice(0,-1):name,directory,data:Buffer.from(zip.subarray(dataStart,dataStart+bytes))});cursor+=46+length;
 }
 valid(cursor===end,'Unexpected central directory data.');validateExportNames(entries);
 // Exact reconstruction verifies every header field, CRC, offsets, local/central
 // agreement, versions, attributes, flags, timestamps and absence of extras/gaps.
 valid(storedZip(entries).equals(zip),'Noncanonical, corrupted or unsupported ZIP.');
 const map=new Map(entries.map(e=>[e.path,e]));
 for(const e of entries){const root=['project','audio'].includes(e.path);valid(root?!!e.directory:e.path.startsWith('project/')?true:['audio/preview.wav','README.txt','manifest.json'].includes(e.path)&&!e.directory,'Unsupported archive entry.');for(let p=path.posix.dirname(e.path);p!=='.';p=path.posix.dirname(p))valid(map.get(p)?.directory,'Missing explicit parent directory.');valid(e.path.split('/').length<=26,'Archive depth limit exceeded.');}
 const get=(p:string):Buffer=>{const e=map.get(p);valid(e&&!e.directory,'Required portable file missing.');return e.data;};
 valid(map.get('project')?.directory&&map.get('audio')?.directory,'Missing portable roots.');get('README.txt');
 const m=json(get('manifest.json'),jsonBudget);valid(m!==null&&typeof m==='object'&&!Array.isArray(m),'Invalid portable manifest.');const schema=(m as Record<string,unknown>).schema;valid(typeof schema==='string'&&schema.length>0&&schema.length<=128,'Invalid portable schema.');return schema;
}
