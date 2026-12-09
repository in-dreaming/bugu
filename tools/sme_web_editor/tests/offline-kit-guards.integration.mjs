/** Zero-native actual kit CLI admission guards. PREPARED, not execution evidence.
 * node THIS FRESH_EVIDENCE_ROOT QUALIFIED_KIT_ROOT
 * Derivatives and each rejected input/console record are retained outside the kit.
 */
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {spawn} from 'node:child_process';
import {createHash} from 'node:crypto';
assert.equal(process.argv.length,4);process.umask(0o077);
const root=path.resolve(process.argv[2]),kit=path.resolve(process.argv[3]);assert.ok(root!==kit&&!root.startsWith(kit+'/')&&!kit.startsWith(root+'/'));await fs.mkdir(root,{mode:0o700});
await fs.copyFile(new URL(import.meta.url),path.join(root,'frozen-guard.mjs'));
const derivative=path.join(root,'derivative-kit');await fs.cp(kit,derivative,{recursive:true,errorOnExist:true});
// Only the private fault-injection copy is writable. Never chmod the source kit.
async function makeDerivativeWritable(directory){
 const info=await fs.lstat(directory);assert.ok(info.isDirectory()&&!info.isSymbolicLink());
 await fs.chmod(directory,0o700);
 for(const name of await fs.readdir(directory)){
  const file=path.join(directory,name),st=await fs.lstat(file);
  assert.ok(!st.isSymbolicLink());
  if(st.isDirectory())await makeDerivativeWritable(file);
  else{assert.ok(st.isFile()&&st.nlink===1);await fs.chmod(file,st.mode&0o111?0o700:0o600);}
 }
}
await makeDerivativeWritable(derivative);
const manifestPath=path.join(derivative,'manifest.json'),original=await fs.readFile(manifestPath),manifest=JSON.parse(original),hash=b=>createHash('sha256').update(b).digest('hex');
const observer=path.join(root,'deny-native.mjs');await fs.writeFile(observer,"import cp from 'node:child_process';import {syncBuiltinESMExports} from 'node:module';import fs from 'node:fs';cp.spawn=function(){fs.appendFileSync(process.env.KIT_GUARD_TRACE,'native-spawn-attempt\\n');throw Error('Guard attempted native spawn');};syncBuiltinESMExports();\n");
const reports=[];
async function command(label,args,success=false,entry=path.join(derivative,'kit.mjs')){const dir=path.join(root,label);await fs.mkdir(dir);const trace=path.join(dir,'native-attempts.log');const c=spawn(process.execPath,['--import',observer,entry,...args],{cwd:root,env:{...process.env,KIT_GUARD_TRACE:trace},stdio:['ignore','pipe','pipe']});let out='',err='';c.stdout.on('data',b=>out+=b);c.stderr.on('data',b=>err+=b);let timer;const result=await Promise.race([new Promise((resolve,reject)=>{c.once('error',reject);c.once('close',(code,signal)=>resolve({code,signal}));}),new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error('Guard timeout; preserve owner and evidence')),30000);})]).finally(()=>clearTimeout(timer));await fs.writeFile(path.join(dir,'stdout.log'),out);await fs.writeFile(path.join(dir,'stderr.log'),err);await fs.writeFile(path.join(dir,'attempt.json'),JSON.stringify({args,entry,...result},null,2)+'\n');await assert.rejects(fs.stat(trace),{code:'ENOENT'});assert.equal(result.code===0,success,label+': '+err);reports.push({label,...result,nativeInvocations:0});await fs.writeFile(path.join(root,'progress.json'),JSON.stringify(reports,null,2)+'\n');}
async function manifestFault(label,change){const m=structuredClone(manifest);change(m);const altered=JSON.stringify(m,null,2)+'\n';await fs.writeFile(path.join(root,label+'-manifest-input.json'),altered);await fs.writeFile(manifestPath,altered);try{await command(label,['verify']);}finally{await fs.writeFile(manifestPath,original);}}
try{
 await command('positive-verify',['verify'],true);
 await manifestFault('wrong-platform',m=>{m.platform.arch='arm64';});
 await manifestFault('wrong-node',m=>{m.nodeVersion='24.3.0';});
 await manifestFault('escaping-inventory',m=>{m.files[0].path='../escape';});
 await manifestFault('corrupt-pin',m=>{m.executables.author.sha256='0'.repeat(64);});
 const target=manifest.files.find(f=>f.path.startsWith('examples/')&&f.path.endsWith('project.toml')),file=path.join(derivative,target.path),bytes=await fs.readFile(file);
 await fs.writeFile(path.join(root,'target-original.bin'),bytes);
 await fs.appendFile(file,'\n# changed derivative\n');await fs.copyFile(file,path.join(root,'target-changed.bin'));try{await command('changed-file',['verify']);}finally{await fs.writeFile(file,bytes);}
 const missing=path.join(root,'missing-retained.bin');await fs.rename(file,missing);try{await command('missing-file',['verify']);}finally{await fs.rename(missing,file);}
 const extra=path.join(derivative,'extra.txt');await fs.writeFile(extra,'extra derivative\n');try{await command('extra-file',['verify']);}finally{await fs.rename(extra,path.join(root,'extra-retained.txt'));}
 await fs.rename(file,missing);await fs.symlink(missing,file);try{await command('symlink-file',['verify']);}finally{await fs.unlink(file);await fs.rename(missing,file);}
 await fs.mkdir(path.join(derivative,'extra-directory'));try{await command('extra-directory',['verify']);}finally{await fs.rename(path.join(derivative,'extra-directory'),path.join(root,'extra-directory-retained'));}
 const workspace=path.join(root,'bound-workspace');await command('init-original',['init',workspace],true,path.join(kit,'kit.mjs'));await command('moved-binding',['check',workspace],false);await command('original-binding',['check',workspace],true,path.join(kit,'kit.mjs'));
 assert.equal(hash(await fs.readFile(manifestPath)),hash(original));await command('restored-verify',['verify'],true);
 await fs.writeFile(path.join(root,'report.json'),JSON.stringify({status:'passed',nativeInvocations:0,reports,qualifiedKitUnmodified:true,derivativeRestored:true,limitations:['Cooperating filesystem integrity and command admission, not hostile writer race or publisher authenticity.']},null,2)+'\n');
}catch(e){await fs.writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(e),stack:e.stack,reports},null,2)+'\n');throw e;}
