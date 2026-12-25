/** Read-only integrity admission. Hashes bind reviewed inputs, not publisher authenticity.
 * Cooperating local filesystem only; no native execution, downloads or tool discovery. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import { absolute, safeExisting, readBounded, fields, assert, sha256 } from './safety.ts';
import { parseQualityJson } from './build_quality.ts';
import { verifyWebAssets, WEB_MODULES } from './web_assets.mjs';
export const KIT_SCHEMA = 'bugu.sme.offline-authoring-kit/v1';
export const KIT_PROFILE = 'linux-x86_64-offline-authoring-development';
export const KIT_EMPTY_DIRECTORIES=Object.freeze(['examples/ordinary/markers','examples/cue/markers']);
export const KIT_LIMIT = 256 * 1024 * 1024;
export const KIT_ROLES = Object.freeze(['author','preview','runtime','projectV3','runtimeV3','stemCheckV1','prepareWavV1','checkpointV3','mediaUpdateV3']);
export const EDITOR_SOURCES = Object.freeze(('authored_runtime_export.ts authored_scene_bundle.ts authored_scene_http.ts authored_timing.ts authored_witness.ts author_metadata_source.ts build_quality.ts config.ts constant_tempo.ts constant_tempo_stinger_bundle.ts constant_tempo_stinger_draft.ts constant_tempo_stinger_portable_export.ts constant_tempo_stinger_portable_import.ts constant_tempo_stinger_runtime_handoff.ts constant_tempo_sidechain_bundle.ts fixed_meter.ts contracts.ts draft_audition.ts fixed_sidechain_source.ts graph_creation.ts graph_v3.ts http_guard.ts import_transport.ts launch_access.mjs launch_args.mjs live.ts graph_edge_live.ts live_admission.ts media_catalog.ts media_source_ledger.ts media_update.ts operation_guard.ts operation_receipt.ts portable_export.ts portable_import.ts project_checkpoint.ts quality_contract.ts recovery.ts restart.ts route_audition.ts runner.ts windows_runner.ts windows_supervisor.mjs runtime_handoff.ts runtime_export.ts runtime_timeline.ts runtime_timeline_contract.ts safety.ts server.ts sidechain_bundle.ts source_audition.ts stem_preflight.ts stem_upload.ts stem_upload_transport.ts stinger_attach.ts stinger_bundle.ts stinger_source.ts stinger_media_replace.ts stinger_checkpoint.ts stinger_sidechain_attach.ts wav_preparation.ts wav_preparation_transport.ts waveform.ts workspace.mjs workspace_core.mjs kit_manifest.mjs web_assets.mjs offline_authoring_kit.mjs offline_authoring_kit_core.mjs').split(' '));
export const WEB_INPUTS = Object.freeze(['index.html','style.css','source_waveform.css','graph_canvas.css','runtime_timeline.css',...WEB_MODULES.filter(n=>!['authored_timing','constant_tempo','fixed_meter','quality_contract','runtime_timeline_contract'].includes(n)).map(n=>`${n}.ts`)]);
const check = (ok,code='kit_invalid') => assert(ok,code,'Offline kit validation failed; preserve the kit and evidence.');
const hash = x => typeof x === 'string' && /^[a-f0-9]{64}$/.test(x);
const commit = x => typeof x === 'string' && /^[a-f0-9]{40}$/.test(x);
export function kitPath(value) { check(typeof value==='string' && value.length<240 && /^[A-Za-z0-9_.\/-]+$/.test(value) && !value.startsWith('/') && value.split('/').every(x=>x && x!=='.' && x!=='..'),'kit_path'); return value; }
export function allowedKitPath(p) {
  kitPath(p);
  return p==='kit.mjs' || EDITOR_SOURCES.some(n=>p===`editor/${n}`) || [...WEB_INPUTS,...WEB_MODULES.map(n=>`${n}.js`)].some(n=>p===`editor/web/${n}`) || /^bin\/sme-[a-z0-9-]+$/.test(p) || /^(docs|licenses)\/[A-Za-z0-9_-]+\.(md|txt|json)$/.test(p) || /^examples\/(ordinary|cue)\/(project.toml|author-spec.json|source-provenance(-v3)?.json|graph-create-policy.json|scene-author-v1.json|scene-script.json|README.md|\.gitignore|\.sme-v3-history\/(journal.json|origin.toml)|audio\/stem-[0-9]+-(harmony|bass|motif|percussion).wav)$/.test(p);
}
/** ELF64 LE x86_64 parsing only. No ldd, loader, shell or executable invocation. */
export function inspectElf(b) {
  check(b.length>=64 && b.subarray(0,4).equals(Buffer.from([127,69,76,70])) && b[4]===2 && b[5]===1 && b.readUInt16LE(18)===62 && [2,3].includes(b.readUInt16LE(16)),'kit_elf');
  const num = (offset) => { const n=Number(b.readBigUInt64LE(offset)); check(Number.isSafeInteger(n)); return n; };
  const range = (o,n) => { check(Number.isSafeInteger(o)&&Number.isSafeInteger(n)&&o>=0&&n>=0&&o+n<=b.length,'kit_elf_bounds'); return b.subarray(o,o+n); };
  const string = (buf,o) => { check(o>=0&&o<buf.length); const end=buf.indexOf(0,o); check(end>=o); const s=buf.subarray(o,end).toString('utf8'); check(s.length<256); return s; };
  const ph=num(32), phSize=b.readUInt16LE(54), phCount=b.readUInt16LE(56);
  check(phSize===56&&phCount>0&&phCount<=128); range(ph,phSize*phCount);
  let interpreter=null;const loads=[],dynamics=[];
  for(let i=0;i<phCount;i++){const p=ph+i*phSize,type=b.readUInt32LE(p);const entry={offset:num(p+8),address:num(p+16),size:num(p+32)};if(type===1){range(entry.offset,entry.size);loads.push(entry);}if(type===2)dynamics.push(entry);if(type===3){check(interpreter===null);interpreter=string(range(num(p+8),num(p+32)),0);}}
  const sh=num(40), shSize=b.readUInt16LE(58), shCount=b.readUInt16LE(60);
  check(shSize===64&&shCount>0&&shCount<=4096);range(sh,shSize*shCount);
  const sections=[];for(let i=0;i<shCount;i++){const p=sh+i*shSize;sections.push({type:b.readUInt32LE(p+4),offset:num(p+24),size:num(p+32),link:b.readUInt32LE(p+40)});}
  check(dynamics.length===1&&sections.filter(s=>s.type===6).length===1,'kit_elf_dynamic');
  const dynamic=dynamics[0],section=sections.find(s=>s.type===6);check(section.offset===dynamic.offset&&section.size===dynamic.size,'kit_elf_dynamic');
  function mapped(address,size){const matches=loads.filter(l=>address>=l.address&&address+size<=l.address+l.size);check(matches.length===1,'kit_elf_load_mapping');return matches[0].offset+address-matches[0].address;}
  check(mapped(dynamic.address,dynamic.size)===dynamic.offset,'kit_elf_dynamic');
  const tags=new Map();const dyn=range(dynamic.offset,dynamic.size);check(dyn.length%16===0);let terminated=false;
  for(let p=0;p<dyn.length;p+=16){const tag=Number(dyn.readBigUInt64LE(p)),value=Number(dyn.readBigUInt64LE(p+8));check(Number.isSafeInteger(value));if(tag===0){terminated=true;break;}if([5,10,0x6ffffffe,0x6fffffff].includes(tag)){check(!tags.has(tag));tags.set(tag,value);}}
  check(terminated&&[5,10,0x6ffffffe,0x6fffffff].every(t=>tags.has(t)),'kit_elf_dynamic');
  check(section.link<sections.length);const linkedStrings=sections[section.link];check(linkedStrings.type===3&&linkedStrings.offset===mapped(tags.get(5),tags.get(10))&&linkedStrings.size===tags.get(10),'kit_elf_string_mapping');
  const versionSections=sections.filter(s=>s.type===0x6ffffffe);check(versionSections.length===1&&versionSections[0].link===section.link&&versionSections[0].offset===mapped(tags.get(0x6ffffffe),versionSections[0].size),'kit_elf_version_mapping');
  const needed=[],versions=[];let versionCount=0;

  for(const s of sections){if(s.type!==6&&s.type!==0x6ffffffe)continue;check(s.link<sections.length);const linked=sections[s.link],strings=range(linked.offset,linked.size),data=range(s.offset,s.size);
    if(s.type===6){check(data.length%16===0);for(let p=0;p<data.length;p+=16){const tag=Number(data.readBigUInt64LE(p));if(tag===0)break;if(tag===1)needed.push(string(strings,Number(data.readBigUInt64LE(p+8))));check(tag!==15&&tag!==29,'kit_elf_search_path');}}
    else {let p=0,count=0;while(p<data.length){check(++count<=128&&p+16<=data.length);versionCount++;const n=data.readUInt16LE(p+2);let a=p+data.readUInt32LE(p+8);check(n<=128);for(let j=0;j<n;j++){check(a+16<=data.length);versions.push(string(strings,data.readUInt32LE(a+8)));const next=data.readUInt32LE(a+12);if(j+1<n)check(next>=16);a+=next;}const next=data.readUInt32LE(p+12);if(next===0)break;check(next>=16);p+=next;}}
  }
  check(versionCount===tags.get(0x6fffffff),'kit_elf_version_mapping');
  check(interpreter==='/lib64/ld-linux-x86-64.so.2'&&needed.length>0&&needed.every(n=>['libc.so.6','ld-linux-x86-64.so.2'].includes(n)),'kit_elf_dependencies');
  check(versions.length>0&&versions.every(v=>/^GLIBC_[0-9]+\.[0-9]+(\.[0-9]+)?$/.test(v)),'kit_elf_versions');
  return {interpreter,needed:[...new Set(needed)].sort(),glibcVersions:[...new Set(versions)].sort()};
}
export function validateKitManifest(m) {
  fields(m,['schema','profile','sourceCommit','nodeVersion','platform','executables','projects','files','licenses','directories']);
  check(JSON.stringify(m.directories)===JSON.stringify(KIT_EMPTY_DIRECTORIES),'kit_directories');
  check(m.schema===KIT_SCHEMA&&m.profile===KIT_PROFILE&&commit(m.sourceCommit));
  check(typeof m.nodeVersion==='string'&&/^24\.(?:[3-9]|[1-9][0-9]+)\.[0-9]+$/.test(m.nodeVersion),'kit_node_version');
  fields(m.platform,['os','arch','libc','minimumGlibc','interpreter','sharedLibraries']);
  check(m.platform.os==='linux'&&m.platform.arch==='x64'&&m.platform.libc==='glibc'&&m.platform.minimumGlibc==='2.36'&&m.platform.interpreter==='/lib64/ld-linux-x86-64.so.2'&&JSON.stringify(m.platform.sharedLibraries)===JSON.stringify(['ld-linux-x86-64.so.2','libc.so.6']),'kit_platform');
  fields(m.executables,KIT_ROLES);
  check(Array.isArray(m.files)&&m.files.length>0&&m.files.length<=512);
  const entries=new Map();let total=0;
  for(const f of m.files){fields(f,['path','sha256','bytes','executable']);check(allowedKitPath(f.path)&&!entries.has(f.path)&&hash(f.sha256)&&Number.isSafeInteger(f.bytes)&&f.bytes>=0&&typeof f.executable==='boolean');check(f.executable===f.path.startsWith('bin/'));entries.set(f.path,f);total+=f.bytes;}
  check(total<=KIT_LIMIT,'kit_size');
  for(const p of ['kit.mjs',...EDITOR_SOURCES.map(n=>`editor/${n}`),...WEB_INPUTS.map(n=>`editor/web/${n}`),...WEB_MODULES.map(n=>`editor/web/${n}.js`)])check(entries.has(p),'kit_missing');
  const binaries=new Set();for(const role of KIT_ROLES){const e=m.executables[role];fields(e,['path','sha256','sourceCommit','buildEvidenceSha256','elf']);check(e.path.startsWith('bin/')&&entries.get(e.path)?.sha256===e.sha256&&commit(e.sourceCommit)&&hash(e.buildEvidenceSha256));fields(e.elf,['interpreter','needed','glibcVersions']);check(m.files.some(f=>f.path.startsWith('docs/')&&f.sha256===e.buildEvidenceSha256),'kit_build_evidence');binaries.add(e.path);}
  check(binaries.size===8&&m.executables.author.path===m.executables.stemCheckV1.path,'kit_role_alias');
  check([...entries.keys()].filter(p=>p.startsWith('bin/')).every(p=>binaries.has(p)),'kit_unregistered_binary');
  check(Array.isArray(m.projects)&&m.projects.length===2);const ids=new Set();for(const p of m.projects){fields(p,['id','name','path']);check(['ordinary','cue'].includes(p.id)&&!ids.has(p.id)&&p.path===`examples/${p.id}`&&typeof p.name==='string'&&p.name===p.name.trim()&&/^[A-Za-z0-9][A-Za-z0-9 _-]{0,47}$/.test(p.name));ids.add(p.id);for(const n of ['project.toml','author-spec.json','source-provenance-v3.json'])check(entries.has(`${p.path}/${n}`));
    const audio=m.files.filter(f=>f.path.startsWith(`${p.path}/audio/`));check(audio.length===16,'kit_stems');
    for(let i=0;i<16;i++)check(entries.has(`${p.path}/audio/stem-${i}-${['harmony','bass','motif','percussion'][i%4]}.wav`),'kit_stems');
    check(m.files.filter(f=>f.path.startsWith(`${p.path}/`)).reduce((n,f)=>n+f.bytes,0)<=20*1024*1024,'kit_example_size');}
  check(Array.isArray(m.licenses)&&m.licenses.length>0&&new Set(m.licenses).size===m.licenses.length&&m.licenses.every(p=>typeof p==='string'&&p.startsWith('licenses/')&&entries.has(p)),'kit_license');return m;
}
export function validateNativeEvidence(e,m,digest) {
  fields(e,['schema','sourceCommit','compiler','target','optimize','sourceEvidenceSha256','dependencyEvidenceSha256','tools']);
  check(e.schema==='bugu.sme.offline-native-provenance/v1'&&commit(e.sourceCommit)&&e.target==='x86_64-linux-gnu'&&e.optimize==='ReleaseSafe'&&hash(e.sourceEvidenceSha256)&&hash(e.dependencyEvidenceSha256),'kit_native_evidence');
  fields(e.compiler,['name','version','sha256']);check(e.compiler.name==='zig'&&e.compiler.version==='0.16.0'&&hash(e.compiler.sha256),'kit_native_compiler');
  check(Array.isArray(e.tools)&&e.tools.length>0&&e.tools.length<=9);const roles=new Set();
  for(const t of e.tools){fields(t,['role','path','sha256','buildLogSha256','elf']);check(KIT_ROLES.includes(t.role)&&!roles.has(t.role)&&hash(t.buildLogSha256),'kit_native_evidence');roles.add(t.role);const pin=m.executables[t.role];check(pin.buildEvidenceSha256===digest&&pin.sourceCommit===e.sourceCommit&&pin.path===t.path&&pin.sha256===t.sha256&&JSON.stringify(pin.elf)===JSON.stringify(t.elf),'kit_native_evidence_mismatch');}
  check(KIT_ROLES.filter(r=>m.executables[r].buildEvidenceSha256===digest).every(r=>roles.has(r)),'kit_native_evidence_missing');return e;
}
export async function readKit(root,{checkRuntime=true}={}) {
  absolute(root);await safeExisting(root,'directory');
  const m=validateKitManifest(parseQualityJson(await readBounded(path.join(root,'manifest.json'),1024*1024)));
  if(checkRuntime){check(process.platform==='linux'&&process.arch==='x64'&&process.versions.node===m.nodeVersion,'kit_runtime');const glibc=process.report.getReport().header.glibcVersionRuntime;check(typeof glibc==='string'&&(Number(glibc.split('.')[0])>2||Number(glibc.split('.')[0])===2&&Number(glibc.split('.')[1])>=36),'kit_glibc');}
  const expected=new Map(m.files.map(f=>[f.path,f]));expected.set('manifest.json',null);
  const dirs=new Set(['',...KIT_EMPTY_DIRECTORIES]);for(const p of expected.keys()){let d=path.posix.dirname(p);while(d!=='.'){dirs.add(d);d=path.posix.dirname(d);}}
  const seen=new Set();let count=0,total=0;
  async function walk(rel){const directory=await fs.opendir(path.join(root,rel));for await(const entry of directory){const name=entry.name;check(++count<=1024);const p=rel?`${rel}/${name}`:name;kitPath(p);const full=path.join(root,p),st=await fs.lstat(full);check(!st.isSymbolicLink(),'kit_link');if(st.isDirectory()){check(dirs.has(p),'kit_extra');await walk(p);continue;}check(st.isFile()&&st.nlink===1,'kit_file_type');check(expected.has(p),'kit_extra');total+=st.size;check(total<=KIT_LIMIT+1024*1024,'kit_size');const f=expected.get(p);const bytes=await readBounded(full,f?.bytes??1024*1024);if(f)check(bytes.length===f.bytes&&sha256(bytes)===f.sha256&&Boolean(st.mode&0o111)===f.executable,'kit_integrity');seen.add(p);}}
  await walk('');for(const d of KIT_EMPTY_DIRECTORIES)await safeExisting(path.join(root,d),'directory');check(seen.size===expected.size,'kit_missing');
  for(const digest of new Set(Object.values(m.executables).map(e=>e.buildEvidenceSha256))){const file=m.files.find(f=>f.path.startsWith('docs/')&&f.sha256===digest);check(file?.path.endsWith('.json'),'kit_native_evidence');validateNativeEvidence(parseQualityJson(await readBounded(path.join(root,file.path),64*1024)),m,digest);}
  for(const e of Object.values(m.executables)){const actual=inspectElf(await readBounded(path.join(root,e.path),KIT_LIMIT));check(JSON.stringify(actual)===JSON.stringify(e.elf),'kit_elf_provenance');check(actual.glibcVersions.every(v=>{const [a,b]=v.slice(6).split('.').map(Number);return a<2||a===2&&b<=36;}),'kit_glibc_floor');}
  await validateKitLicenses(root,m);
  await verifyWebAssets(path.join(root,'editor'));return m;
}

async function validateKitLicenses(root,m) {
  const inventory=new Map(m.files.map(f=>[f.path,f]));
  const proofPath='docs/license-provenance.json';check(inventory.has(proofPath),'kit_license_proof');
  const proof=fields(parseQualityJson(await readBounded(path.join(root,proofPath),64*1024)),['schema','nativeComponents','starters']);
  check(proof.schema==='bugu.sme.offline-license-provenance/v1'&&Array.isArray(proof.nativeComponents)&&proof.nativeComponents.length<=32&&Array.isArray(proof.starters)&&proof.starters.length===2,'kit_license_proof');
  const names=new Set();for(const c of proof.nativeComponents){fields(c,['name','licensePath','scope','roles']);check(typeof c.name==='string'&&/^[A-Za-z0-9][A-Za-z0-9 _-]{0,47}$/.test(c.name)&&!names.has(c.name));names.add(c.name);check(m.licenses.includes(c.licensePath)&&['project-source','linked-component','source-notice','runtime-notice'].includes(c.scope)&&Array.isArray(c.roles)&&c.roles.length>0&&new Set(c.roles).size===c.roles.length&&c.roles.every(r=>KIT_ROLES.includes(r)),'kit_license_component');if(c.name==='Bugu')check(c.scope==='project-source'&&c.roles.length===KIT_ROLES.length,'kit_license_bugu');}
  check(['Bugu','Miniaudio','Ogg','Opus','Freetype','Zig'].every(n=>names.has(n)),'kit_license_notices');
  const ids=new Set();for(const p of proof.starters){fields(p,['id','sourceManifestSha256','declarationPaths','licensePaths','licenseGrantVerified']);check(['ordinary','cue'].includes(p.id)&&!ids.has(p.id)&&p.licenseGrantVerified===false,'kit_starter_proof');ids.add(p.id);const prefix=`examples/${p.id}/`,receiptPath=`docs/${p.id}-starter-manifest.json`;check(inventory.get(receiptPath)?.sha256===p.sourceManifestSha256,'kit_starter_receipt');check(Array.isArray(p.licensePaths)&&p.licensePaths.length>0&&p.licensePaths.every(l=>m.licenses.includes(l))&&Array.isArray(p.declarationPaths)&&p.declarationPaths.length===2&&new Set(p.declarationPaths).size===2&&['source-provenance.json','source-provenance-v3.json'].every(n=>p.declarationPaths.includes(prefix+n)),'kit_starter_declarations');
    const receipt=parseQualityJson(await readBounded(path.join(root,receiptPath),256*1024));check(receipt.schema==='bugu.sme.portable-project/v1'&&Array.isArray(receipt.inventory)&&receipt.inventory.length<=512,'kit_starter_receipt');
    const original=new Map();for(const f of receipt.inventory){kitPath(f.path);check(!original.has(f.path),'kit_starter_receipt');original.set(f.path,f);}
    const captured=m.files.filter(f=>f.path.startsWith(prefix));for(const f of captured){const old=original.get(`project/${f.path.slice(prefix.length)}`);check(old?.kind==='file'&&old.sha256===f.sha256&&old.bytes===f.bytes,'kit_starter_content');}
    check([...original.values()].filter(f=>f.kind==='file'&&f.path.startsWith('project/')).length===captured.length,'kit_starter_content');
    check(receipt.project?.sourceSha256===inventory.get(prefix+'project.toml')?.sha256&&receipt.project?.policySha256===inventory.get(prefix+'author-spec.json')?.sha256&&receipt.project?.authoritySha256===inventory.get(prefix+'source-provenance-v3.json')?.sha256,'kit_starter_bindings');
    for(const declaration of p.declarationPaths){const d=parseQualityJson(await readBounded(path.join(root,declaration),256*1024));check(Array.isArray(d.sources)&&d.sources.length===16,'kit_starter_declarations');const media=new Set();for(const source of d.sources){kitPath(source.path);check(source.path.startsWith('audio/')&&!media.has(source.path));media.add(source.path);const file=inventory.get(prefix+source.path);check(file&&file.sha256===source.sha256&&file.bytes===source.bytes,'kit_starter_media');if(declaration.endsWith('/source-provenance.json'))check(d.license_scope==='user_declarations_not_independently_verified'&&typeof source.license==='string'&&source.license.length>0&&source.license.length<=1024,'kit_starter_license');}}
  }
}

export function resolveKitSeed(root,m){absolute(root);validateKitManifest(m);return {executables:Object.fromEntries(KIT_ROLES.map(role=>[role,{path:path.join(root,m.executables[role].path),sha256:m.executables[role].sha256}])),projects:m.projects.map(p=>({...p,path:path.join(root,p.path)})),port:0,recipes:[]};}
export { sha256 };
