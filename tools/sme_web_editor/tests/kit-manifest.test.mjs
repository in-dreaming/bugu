import test from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
import { WEB_MODULES,webSource } from '../web_assets.mjs';
import { spawnSync } from 'node:child_process';
import { KIT_ROLES,EDITOR_SOURCES,WEB_INPUTS,readKit,inspectElf,sha256,validateKitManifest,validateNativeEvidence,resolveKitSeed } from '../kit_manifest.mjs';
import { assembleAuthoringKit,INPUT_SCHEMA } from '../../sme/package_authoring_kit.mjs';

// Minimal parse-only ELF fixture. It is never executable code and never launched.
function elfFixture(){
 const b=Buffer.alloc(2048);Buffer.from([127,69,76,70,2,1]).copy(b);b.writeUInt16LE(2,16);b.writeUInt16LE(62,18);b.writeBigUInt64LE(64n,32);b.writeBigUInt64LE(1024n,40);b.writeUInt16LE(56,54);b.writeUInt16LE(3,56);b.writeUInt16LE(64,58);b.writeUInt16LE(4,60);
 const ph=(i,type,off,size)=>{const p=64+i*56;b.writeUInt32LE(type,p);b.writeBigUInt64LE(BigInt(off),p+8);b.writeBigUInt64LE(BigInt(0x1000000+off),p+16);b.writeBigUInt64LE(BigInt(size),p+32);};
 ph(0,3,256,28);ph(1,1,0,b.length);ph(2,2,512,112);b.write('/lib64/ld-linux-x86-64.so.2\0',256);
 const strings=Buffer.from('\0libc.so.6\0ld-linux-x86-64.so.2\0GLIBC_2.36\0');strings.copy(b,384);
 const section=(i,type,off,size,link=0)=>{const p=1024+i*64;b.writeUInt32LE(type,p+4);b.writeBigUInt64LE(BigInt(off),p+24);b.writeBigUInt64LE(BigInt(size),p+32);b.writeUInt32LE(link,p+40);};
 section(1,3,384,strings.length);section(2,6,512,112,1);section(3,0x6ffffffe,640,32,1);
 for(const [i,[tag,val]] of [[1,1],[1,11],[5,0x1000180],[10,strings.length],[0x6ffffffe,0x1000280],[0x6fffffff,1],[0,0]].entries()){b.writeBigUInt64LE(BigInt(tag),512+i*16);b.writeBigUInt64LE(BigInt(val),520+i*16);}
 b.writeUInt16LE(1,640);b.writeUInt16LE(1,642);b.writeUInt32LE(16,648);b.writeUInt32LE(32,664);
 return b;
}
async function fixture(t){
 const base=await fs.mkdtemp(path.join(os.tmpdir(),'kit-schema-'));t.after(async()=>{async function writable(p){for(const x of await fs.readdir(p,{withFileTypes:true})){if(x.isDirectory())await writable(path.join(p,x.name));}await fs.chmod(p,0o700);}await writable(base);await fs.rm(base,{recursive:true});});
 const input=path.join(base,'inputs');await fs.mkdir(input);let index=0;const files=[];
 async function add(p,bytes,executable=false){const file=path.join(input,String(index++));await fs.writeFile(file,bytes);files.push({path:p,input:file,sha256:sha256(bytes),bytes:bytes.length,executable});}
 for(const p of EDITOR_SOURCES)await add(`editor/${p}`,Buffer.from('// fixture\n'));
 for(const p of WEB_INPUTS)await add(`editor/web/${p}`,Buffer.from(p.endsWith('.ts')?'// fixture\n':'fixture\n'));
 await add('licenses/project.txt',Buffer.from('Test license input\n'));
 const executables={},elf=inspectElf(elfFixture());
 for(const role of KIT_ROLES){const p=role==='stemCheckV1'?'bin/sme-author':`bin/sme-${role.toLowerCase()}`;if(!files.some(f=>f.path===p))await add(p,elfFixture(),true);executables[role]={path:p,sha256:sha256(elfFixture()),sourceCommit:'a'.repeat(40),buildEvidenceSha256:sha256(Buffer.from('{}\n')),elf};}
 const evidence={schema:'bugu.sme.offline-native-provenance/v1',sourceCommit:'a'.repeat(40),compiler:{name:'zig',version:'0.16.0',sha256:'c'.repeat(64)},target:'x86_64-linux-gnu',optimize:'ReleaseSafe',sourceEvidenceSha256:'d'.repeat(64),dependencyEvidenceSha256:'e'.repeat(64),tools:KIT_ROLES.map(role=>({role,path:executables[role].path,sha256:executables[role].sha256,buildLogSha256:'f'.repeat(64),elf}))};
 const evidenceBytes=Buffer.from(JSON.stringify(evidence));await add('docs/native-provenance.json',evidenceBytes);for(const e of Object.values(executables))e.buildEvidenceSha256=sha256(evidenceBytes);
 const starters=[];
 for(const id of ['ordinary','cue']){
   const prefix=`examples/${id}/`;for(const n of ['project.toml','author-spec.json'])await add(prefix+n,Buffer.from('{}\n'));
   for(let i=0;i<16;i++)await add(`${prefix}audio/stem-${i}-${['harmony','bass','motif','percussion'][i%4]}.wav`,Buffer.from('fixture'));
   const sources=files.filter(f=>f.path.startsWith(prefix+'audio/')).map(f=>({path:f.path.slice(prefix.length),sha256:f.sha256,bytes:f.bytes,license:'Synthetic test declaration'}));
   for(const n of ['source-provenance.json','source-provenance-v3.json'])await add(prefix+n,Buffer.from(JSON.stringify({sources,license_scope:'user_declarations_not_independently_verified'})));
   const projectFiles=files.filter(f=>f.path.startsWith(prefix));const receipt={schema:'bugu.sme.portable-project/v1',project:{sourceSha256:projectFiles.find(f=>f.path===prefix+'project.toml').sha256,policySha256:projectFiles.find(f=>f.path===prefix+'author-spec.json').sha256,authoritySha256:projectFiles.find(f=>f.path===prefix+'source-provenance-v3.json').sha256},inventory:projectFiles.map(f=>({path:'project/'+f.path.slice(prefix.length),kind:'file',bytes:f.bytes,sha256:f.sha256}))};const bytes=Buffer.from(JSON.stringify(receipt));await add(`docs/${id}-starter-manifest.json`,bytes);
   starters.push({id,sourceManifestSha256:sha256(bytes),declarationPaths:['source-provenance.json','source-provenance-v3.json'].map(n=>prefix+n),licensePaths:['licenses/project.txt'],licenseGrantVerified:false});
 }
 await add('docs/license-provenance.json',Buffer.from(JSON.stringify({schema:'bugu.sme.offline-license-provenance/v1',nativeComponents:['Bugu','Miniaudio','Ogg','Opus','Freetype','Zig'].map(name=>({name,licensePath:'licenses/project.txt',scope:name==='Bugu'?'project-source':'source-notice',roles:KIT_ROLES})),starters})));
 const adapter={schema:INPUT_SCHEMA,sourceCommit:'b'.repeat(40),nodeVersion:process.versions.node,files,executables,projects:['ordinary','cue'].map(id=>({id,name:id,path:`examples/${id}`})),licenses:['licenses/project.txt']};
 const adapterFile=path.join(base,'adapter.json');await fs.writeFile(adapterFile,JSON.stringify(adapter));return {base,adapter,adapterFile,output:path.join(base,'kit')};
}
test('assemble exact pinned inputs; relocate and validate read-only, distinct profile',async t=>{const f=await fixture(t);await assembleAuthoringKit(f.adapterFile,f.output);const moved=path.join(f.base,'relocated kit');await fs.rename(f.output,moved);const m=await readKit(moved);assert.equal(m.profile,'linux-x86_64-offline-authoring-development');assert.equal(Object.keys(m.executables).length,9);assert.equal(resolveKitSeed(moved,m).executables.author.path,path.join(moved,'bin/sme-author'));assert.equal((await fs.stat(moved)).mode&0o222,0);await assert.rejects(assembleAuthoringKit(f.adapterFile,moved),{code:'EEXIST'});});
test('adapter mismatch refuses before output creation',async t=>{const f=await fixture(t);f.adapter.files[0].sha256='0'.repeat(64);await fs.writeFile(f.adapterFile,JSON.stringify(f.adapter));await assert.rejects(assembleAuthoringKit(f.adapterFile,f.output),{code:'kit_input_integrity'});await assert.rejects(fs.stat(f.output),{code:'ENOENT'});});
test('no arbitrary path, live role, omitted license or hidden evidence digest',async t=>{const f=await fixture(t);await assembleAuthoringKit(f.adapterFile,f.output);const m=await readKit(f.output);for(const mutate of [m=>m.files[0].path='../escape',m=>m.executables.initialLive=m.executables.author,m=>m.licenses=[],m=>m.executables.author.buildEvidenceSha256='0'.repeat(64),m=>m.projects.pop(),m=>m.files.push({...m.files[0]})]){const c=structuredClone(m);mutate(c);assert.throws(()=>validateKitManifest(c));}});
test('extra, missing, changed, symlink, hardlink and extra directory rejected',async t=>{const f=await fixture(t);await assembleAuthoringKit(f.adapterFile,f.output);await fs.chmod(f.output,0o700);const extra=path.join(f.output,'extra');await fs.writeFile(extra,'x');await assert.rejects(readKit(f.output));await fs.unlink(extra);await fs.mkdir(extra);await assert.rejects(readKit(f.output));await fs.rmdir(extra);
 const target=path.join(f.output,'licenses/project.txt');await fs.chmod(path.dirname(target),0o700);const bytes=await fs.readFile(target);await fs.unlink(target);await assert.rejects(readKit(f.output));await fs.writeFile(target,'wrong');await assert.rejects(readKit(f.output));await fs.unlink(target);await fs.symlink(f.adapterFile,target);await assert.rejects(readKit(f.output));await fs.unlink(target);await fs.writeFile(target,bytes,{mode:0o444});await fs.link(target,extra);await assert.rejects(readKit(f.output));await fs.unlink(extra);
 const result=spawnSync('mkfifo',[extra]);assert.equal(result.status,0);await assert.rejects(readKit(f.output));await fs.unlink(extra);await readKit(f.output);
});
test('ELF rejects wrong architecture and runtime search paths',()=>{const b=elfFixture();const e=inspectElf(b);assert.deepEqual(e.needed,['ld-linux-x86-64.so.2','libc.so.6']);assert.deepEqual(e.glibcVersions,['GLIBC_2.36']);b.writeUInt16LE(183,18);assert.throws(()=>inspectElf(b));b.writeUInt16LE(62,18);b.writeBigUInt64LE(29n,512);assert.throws(()=>inspectElf(b));});

test('libm-bearing development binaries cannot silently widen the kit platform',()=>{
 const b=elfFixture();b.write('libm.so.6',385);
 assert.throws(()=>inspectElf(b),{code:'kit_elf_dependencies'});
});

test('native provenance requires explicit ReleaseSafe identity for every role',async t=>{
 const f=await fixture(t);await assembleAuthoringKit(f.adapterFile,f.output);
 const m=await readKit(f.output),row=f.adapter.files.find(x=>x.path==='docs/native-provenance.json');
 const evidence=JSON.parse(await fs.readFile(row.input,'utf8'));
 for(const optimize of ['Debug','ReleaseFast','ReleaseSmall',null])
  assert.throws(()=>validateNativeEvidence({...evidence,optimize},m,row.sha256),{code:'kit_native_evidence'});
 const mismatched=structuredClone(evidence);mismatched.tools[0].sha256='0'.repeat(64);
 assert.throws(()=>validateNativeEvidence(mismatched,m,row.sha256),{code:'kit_native_evidence_mismatch'});
 const omitted=structuredClone(evidence);omitted.tools.pop();
 assert.throws(()=>validateNativeEvidence(omitted,m,row.sha256),{code:'kit_native_evidence_missing'});
});

test('duplicate adapter keys rejected before publication',async t=>{const f=await fixture(t);const text=JSON.stringify(f.adapter);await fs.writeFile(f.adapterFile,text.replace('{','{\"schema\":\"duplicate\",'));await assert.rejects(assembleAuthoringKit(f.adapterFile,f.output));await assert.rejects(fs.stat(f.output),{code:'ENOENT'});});
test('ELF refuses detached loader tables and undeclared dependencies',()=>{for(const mutate of [b=>b.writeBigUInt64LE(528n,1024+2*64+24),b=>b.writeBigUInt64LE(0x1000190n,520+2*16),b=>b.writeBigUInt64LE(2n,520+5*16),b=>b.write('libx.so.6',385)]){const b=elfFixture();mutate(b);assert.throws(()=>inspectElf(b));}});
test('duplicate manifest fields and stale production assets fail closed',async t=>{const f=await fixture(t);await assembleAuthoringKit(f.adapterFile,f.output);const file=path.join(f.output,'manifest.json'),original=await fs.readFile(file,'utf8');await fs.chmod(file,0o600);await fs.writeFile(file,original.replace('{','{"schema":"duplicate",'));await assert.rejects(readKit(f.output));await fs.writeFile(file,original);await fs.chmod(file,0o444);const script=path.join(f.output,'editor/web/app.js');await fs.chmod(script,0o600);await fs.writeFile(script,'changed');await assert.rejects(readKit(f.output));});
test('input symlinks and hardlinked aliases refuse before output',async t=>{const f=await fixture(t),first=f.adapter.files[0].input,alias=path.join(f.base,'alias');await fs.link(first,alias);await assert.rejects(assembleAuthoringKit(f.adapterFile,f.output));await fs.unlink(alias);await fs.rename(first,alias);await fs.symlink(alias,first);await assert.rejects(assembleAuthoringKit(f.adapterFile,f.output));await assert.rejects(fs.stat(f.output),{code:'ENOENT'});});

test('ELF dynamic parsing stops at first DT_NULL, like the loader',()=>{
 const expected=inspectElf(elfFixture());
 for(const tag of [1n,15n,29n]){
  const b=elfFixture();
  // Expand PT_DYNAMIC and its bound section by one ignored trailing record.
  b.writeBigUInt64LE(128n,64+2*56+32);
  b.writeBigUInt64LE(128n,1024+2*64+32);
  b.writeBigUInt64LE(tag,624);b.writeBigUInt64LE(32n,632);
  assert.deepEqual(inspectElf(b),expected);
 }
});

// Read real shipped source, not the parse-only assembly fixtures above. Keep
// the package allowlist explicit while detecting newly introduced dependencies.
test('explicit kit sources close real editor static relative imports',async()=>{
 const root=fileURLToPath(new URL('../',import.meta.url));
 const inventory=new Set([...EDITOR_SOURCES,...WEB_INPUTS.map(n=>`web/${n}`)]);
 const packaged=new Set([...inventory,...WEB_MODULES.map(n=>`web/${n}.js`)]);
 const sources={};
 for(const name of inventory){
  if(/\.(?:ts|mjs)$/.test(name))sources[name]=await fs.readFile(path.join(root,name),'utf8');
 }
 // Same parse-only Node VM technique as web-assets.unit.test.mjs. No linking,
 // evaluation, external parser dependency, or application execution occurs.
 const parsed=spawnSync(process.execPath,['--experimental-vm-modules','--input-type=module','-e',
  `import vm from 'node:vm';import fs from 'node:fs';import {stripTypeScriptTypes} from 'node:module';const sources=JSON.parse(fs.readFileSync(0,'utf8'));process.stdout.write(JSON.stringify(Object.fromEntries(Object.entries(sources).map(([name,code])=>[name,new vm.SourceTextModule(name.endsWith('.ts')?stripTypeScriptTypes(code,{mode:'strip'}):code).dependencySpecifiers]))));`],
  {input:JSON.stringify(sources),encoding:'utf8',timeout:30000,maxBuffer:4*1024*1024});
 assert.equal(parsed.error,undefined);
 assert.equal(parsed.signal,null);
 assert.equal(parsed.status,0,parsed.stderr);
 const dependencies=JSON.parse(parsed.stdout);
 assert.deepEqual(Object.keys(dependencies).sort(),Object.keys(sources).sort());
 let localImports=0;
 for(const [name,specifiers] of Object.entries(dependencies)){
  for(const specifier of specifiers){
   if(!specifier.startsWith('./')&&!specifier.startsWith('../'))continue;
   const dependency=path.relative(root,path.resolve(root,path.dirname(name),specifier));
   assert.ok(packaged.has(dependency),`${name} imports unpackaged ${dependency}`);
   localImports++;
  }
 }
 assert.ok(localImports>0);

});
test('browser transform inputs use their production locations and shared root mapping',()=>{
 const root=path.resolve('/kit-editor-inventory');
 const inventory=new Set([...EDITOR_SOURCES,...WEB_INPUTS.map(n=>`web/${n}`)]);
 for(const name of WEB_MODULES){
  const actual=path.relative(root,webSource(root,name));
  assert.ok(inventory.has(actual),`missing transform input ${actual}`);
  // A distinct backend module may legitimately share a web module's basename.
  // Only shared root modules must not also be requested as web source inputs.
  if(!actual.startsWith('web/')){
   assert.ok(EDITOR_SOURCES.includes(actual));
   assert.ok(!WEB_INPUTS.includes(`${name}.ts`),`shared root module incorrectly requested under web/: ${name}`);
  }
 }
 assert.ok(EDITOR_SOURCES.includes('authored_timing.ts'));
 assert.ok(!WEB_INPUTS.includes('authored_timing.ts'));
});
