#!/usr/bin/env node
/** Separate offline authoring development profile. Never changes product packaging.
 * Only explicitly reviewed, hash-pinned adapter inputs are copied. No Git, PATH,
 * compiler, native tools, downloads, stripping, or execution of packaged code. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { absolute, safeExisting, readBounded, fields, assert, sha256, within } from '../sme_web_editor/safety.ts';
import { KIT_SCHEMA,KIT_PROFILE,KIT_LIMIT,KIT_EMPTY_DIRECTORIES,allowedKitPath,readKit,validateKitManifest,inspectElf } from '../sme_web_editor/kit_manifest.mjs';
import { parseQualityJson } from '../sme_web_editor/build_quality.ts';
import { WEB_MODULES,transformWebSource,webSource } from '../sme_web_editor/web_assets.mjs';
export const INPUT_SCHEMA='bugu.sme.offline-authoring-inputs/v1';
export const KIT_PLATFORM=Object.freeze({os:'linux',arch:'x64',libc:'glibc',minimumGlibc:'2.36',interpreter:'/lib64/ld-linux-x86-64.so.2',sharedLibraries:['ld-linux-x86-64.so.2','libc.so.6']});
export const KIT_WRAPPER="import path from 'node:path';\nimport { fileURLToPath } from 'node:url';\nimport { runKitCli } from './editor/offline_authoring_kit.mjs';\nawait runKitCli(path.dirname(fileURLToPath(import.meta.url)));\n";
const check=(ok,code='kit_input')=>assert(ok,code,'Kit assembly refused; existing and partial artifacts are retained.');
export async function assembleAuthoringKit(adapterFile,output) {
  absolute(adapterFile);absolute(output);await safeExisting(path.dirname(output),'directory');
  const a=fields(parseQualityJson(await readBounded(adapterFile,1024*1024)),['schema','sourceCommit','nodeVersion','files','executables','projects','licenses']);
  check(a.schema===INPUT_SCHEMA&&a.nodeVersion===process.versions.node,'kit_input_runtime');
  check(Array.isArray(a.files)&&a.files.length<=512);
  const inputs=new Map(),identities=new Set();let total=0;
  const generated=new Set(['kit.mjs',...WEB_MODULES.map(n=>`editor/web/${n}.js`)]);
  for(const row of a.files){fields(row,['path','input','sha256','bytes','executable']);check(allowedKitPath(row.path)&&!generated.has(row.path)&&!inputs.has(row.path));absolute(row.input);await safeExisting(row.input,'file');check(!within(output,row.input)&&!within(row.input,output),'kit_input_conflict');const st=await fs.lstat(row.input);check(st.nlink===1&&Number.isSafeInteger(row.bytes)&&row.bytes>=0&&st.size===row.bytes,'kit_input_identity');const key=`${st.dev}:${st.ino}`;check(!identities.has(key),'kit_input_alias');identities.add(key);total+=row.bytes;check(total<=KIT_LIMIT,'kit_size');check(/^[a-f0-9]{64}$/.test(row.sha256)&&typeof row.executable==='boolean'&&row.executable===row.path.startsWith('bin/'));inputs.set(row.path,row);}
  // Refuse before publication when any supplied bytes/provenance do not match.
  for(const row of inputs.values()){const b=await readBounded(row.input,row.bytes);check(sha256(b)===row.sha256,'kit_input_integrity');if(row.executable){const roles=Object.values(a.executables).filter(e=>e.path===row.path);check(roles.length>0);const elf=inspectElf(b);for(const e of roles)check(e.sha256===row.sha256&&JSON.stringify(e.elf)===JSON.stringify(elf),'kit_input_elf');}}
  await fs.mkdir(output,{mode:0o700}); // Never overwrite, clean up or resume a partial output.
  for(const d of KIT_EMPTY_DIRECTORIES)await fs.mkdir(path.join(output,d),{recursive:true,mode:0o700});
  const files=[];
  async function put(relative,b,executable=false){const target=path.join(output,relative);await fs.mkdir(path.dirname(target),{recursive:true,mode:0o700});await fs.writeFile(target,b,{flag:'wx',mode:executable?0o555:0o444});files.push({path:relative,sha256:sha256(b),bytes:b.length,executable});}
  for(const row of inputs.values()){const b=await readBounded(row.input,row.bytes);check(sha256(b)===row.sha256,'kit_input_changed');await put(row.path,b,row.executable);}
  await put('kit.mjs',Buffer.from(KIT_WRAPPER));
  for(const name of WEB_MODULES){const input=(await readBounded(webSource(path.join(output,'editor'),name),1024*1024)).toString('utf8');await put(`editor/web/${name}.js`,Buffer.from(transformWebSource(input)));}
  files.sort((a,b)=>a.path.localeCompare(b.path,'en'));
  const manifest=validateKitManifest({schema:KIT_SCHEMA,profile:KIT_PROFILE,sourceCommit:a.sourceCommit,nodeVersion:a.nodeVersion,platform:KIT_PLATFORM,executables:a.executables,projects:a.projects,files,licenses:a.licenses,directories:KIT_EMPTY_DIRECTORIES});
  await fs.writeFile(path.join(output,'manifest.json'),JSON.stringify(manifest,null,2)+'\n',{flag:'wx',mode:0o444});
  await readKit(output);
  async function seal(dir){for(const entry of await fs.readdir(dir,{withFileTypes:true}))if(entry.isDirectory())await seal(path.join(dir,entry.name));await fs.chmod(dir,0o555);}
  await seal(output);
  return {output,manifestSha256:sha256(await readBounded(path.join(output,'manifest.json'),1024*1024)),files:files.length,bytes:files.reduce((n,f)=>n+f.bytes,0)};
}
if(process.argv[1]&&path.resolve(process.argv[1])===fileURLToPath(import.meta.url)){
  try{check(process.argv.length===4,'kit_usage');process.stdout.write(JSON.stringify(await assembleAuthoringKit(process.argv[2],process.argv[3]))+'\n');}
  catch(error){process.stderr.write(`${error.code??'kit_assembly_failed'}: Assembly refused; preserve inputs and any partial output.\n`);process.exitCode=1;}
}
