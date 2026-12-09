/** Test-only passive owner for genuine browser acceptance. No HTTP clients or fixtures injected. */
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';
import cp from 'node:child_process';
import { syncBuiltinESMExports } from 'node:module';
import assert from 'node:assert/strict';
import { createLaunchAccess } from '../launch_access.mjs';
const [rootArg,pinsArg,fixtureArg]=process.argv.slice(2);
assert(rootArg&&pinsArg,'Usage: authoring-journey-owner.mjs FRESH_EVIDENCE_ROOT PINS_JSON [REGISTERED_FIXTURE_JSON]');
process.umask(0o077);
const root=path.resolve(rootArg),repo=fileURLToPath(new URL('../../../',import.meta.url));
await fsp.mkdir(root,{mode:0o700}); // Deliberately fails if any evidence already exists.
const workRoot=path.join(root,'work');
const hash=b=>createHash('sha256').update(b).digest('hex');
const write=(name,value)=>fsp.writeFile(path.join(root,name),JSON.stringify(value,null,2)+'\n',{flag:'wx',mode:0o600});
const log=(name,value)=>fs.appendFileSync(path.join(root,name),JSON.stringify({time:new Date().toISOString(),...value})+'\n',{mode:0o600});
let running,release,stopping=false,sourceBefore,pins,sourceFiles;
async function auditToken(){
 const hits=[];if(!running)return {checked:false,hits};
 async function walk(dir){for(const entry of await fsp.readdir(dir,{withFileTypes:true})){const file=path.join(dir,entry.name);if(file===path.join(workRoot,'launch-access.json'))continue;if(entry.isDirectory())await walk(file);else if(entry.isFile()&&(await fsp.readFile(file)).includes(Buffer.from(running.token)))hits.push(path.relative(root,file));}}
 await walk(root);return {checked:true,hits,passed:hits.length===0};
}
const native=[];
async function identities(){const out={};for(const relative of sourceFiles)out[relative]=hash(await fsp.readFile(path.join(repo,relative)));return out;}
function alive(pid){try{process.kill(pid,0);return true;}catch(e){if(e.code==='ESRCH')return false;throw e;}}
async function shutdown(reason){
 if(stopping)return;stopping=true;
 const errors=[];
 try{if(running)await running.close();}catch(e){errors.push({stage:'close',code:e.code||e.name});}
 let tokenAudit={checked:false,passed:false};try{tokenAudit=await auditToken();}catch(e){errors.push({stage:'token-audit',code:e.code||e.name});}
 let launchReleased=null;try{if(release)launchReleased=await release();}catch(e){errors.push({stage:'release',code:e.code||e.name});}
 const processes=native.map(n=>({...n,pidAbsent:!alive(n.pid),groupAbsent:!alive(-n.pid)}));
 let unchanged=false;try{unchanged=JSON.stringify(sourceBefore)===JSON.stringify(await identities());}catch(e){errors.push({stage:'source-recheck',code:e.code||e.name});}
 let pinsUnchanged=false;try{pinsUnchanged=(await Promise.all(Object.values(pins).map(async p=>hash(await fsp.readFile(p.path))===p.sha256))).every(Boolean);}catch(e){errors.push({stage:'pin-recheck',code:e.code||e.name});}
 const clean=Boolean(running)&&tokenAudit.passed&&launchReleased===true&&unchanged&&pinsUnchanged&&processes.every(p=>p.pidAbsent&&p.groupAbsent)&&errors.length===0;
 await write('cleanup.json',{reason,clean,tokenAudit,launchReleased,productionSourcesUnchanged:unchanged,pinsUnchanged,processes,errors});
 process.exitCode=clean?0:1;
}
try{
 const tracked=cp.execFileSync('git',['ls-files','-z'],{cwd:repo,encoding:'utf8'}).split('\0').filter(Boolean);
 sourceFiles=tracked.filter(p=>!p.includes('/tests/')&&!p.startsWith('tests/')&&fs.lstatSync(path.join(repo,p)).isFile());
 sourceBefore=await identities();
 await write('production-source-identities.json',sourceBefore);
 const head=cp.execFileSync('git',['rev-parse','HEAD'],{cwd:repo,encoding:'utf8'}).trim();
 const pinBytes=await fsp.readFile(path.resolve(pinsArg));pins=JSON.parse(pinBytes).executables;
 assert(pins&&typeof pins==='object');
 const pinEvidence={};
 for(const [kind,pin] of Object.entries(pins)){
  const bytes=await fsp.readFile(pin.path),actual=hash(bytes);
  assert.equal(actual,pin.sha256,`Pin SHA mismatch: ${kind}`);
  assert.equal(bytes.subarray(0,4).toString('hex'),'7f454c46',`Not ELF: ${kind}`);
  await fsp.access(pin.path,fs.constants.X_OK);
  pinEvidence[kind]={path:pin.path,sha256:actual,bytes:bytes.length,elf:true};
 }
 await write('verified-native-pins.json',{inputSha256:hash(pinBytes),executables:pinEvidence});
 const fixture=fixtureArg?JSON.parse(await fsp.readFile(path.resolve(fixtureArg),'utf8')):{projects:[],recipes:[]};
 assert.deepEqual(Object.keys(fixture).filter(k=>!['projects','recipes'].includes(k)),[]);
 const originalSpawn=cp.spawn;
 cp.spawn=function(...args){
  const child=Reflect.apply(originalSpawn,this,args);
  const kind=Object.keys(pins).find(k=>pins[k].path===args[0])||'unregistered';
  child.once('spawn',()=>{native.push({pid:child.pid,kind,detached:args[2]?.detached===true});log('native-events.jsonl',{event:'spawn',pid:child.pid,kind,executableSha256:pins[kind]?.sha256||null,detached:args[2]?.detached===true});});
  child.once('close',(code,signal)=>log('native-events.jsonl',{event:'close',pid:child.pid||null,kind,code,signal}));
  child.once('error',e=>log('native-events.jsonl',{event:'error',pid:child.pid||null,kind,code:e.code||e.name}));
  return child;
 };
 syncBuiltinESMExports();
 const {startServer}=await import('../server.ts');
 running=await startServer({workRoot,projects:fixture.projects||[],recipes:fixture.recipes||[],executables:pins,port:0});
 running.server.on('request',(req,res)=>{
  // Never retain query strings, headers, bodies, fragments, or credentials.
  let pathname='invalid';try{pathname=new URL(req.url,'http://127.0.0.1').pathname;}catch{}
  res.once('finish',()=>log('requests.jsonl',{method:req.method,path:pathname,status:res.statusCode}));
 });
 release=await createLaunchAccess({workRoot,origin:running.origin,token:running.token});
 assert.equal((await fsp.stat(workRoot)).mode&0o777,0o700);
 await write('owner-ready.json',{schema:'bugu.browser-journey-owner/v1',origin:running.origin,pid:process.pid,workRoot,head,sourceIdentitiesSha256:hash(Buffer.from(JSON.stringify(sourceBefore))),sourceFileCount:sourceFiles.length,pinsInputSha256:hash(pinBytes),projects:(fixture.projects||[]).map(p=>({id:p.id,name:p.name})),recipes:(fixture.recipes||[]).map(p=>({id:p.id,name:p.name})),launcherSha256:hash(await fsp.readFile(fileURLToPath(import.meta.url))),testIntentionsSha256:hash(await fsp.readFile(path.join(repo,'../browser-journey-evidence/test-intentions.json'))),privateHandoffExcludedFromDeliverables:true});
 process.stdout.write('Browser journey owner ready. See owner-ready.json; private handoff remains local.\n');
 for(const signal of ['SIGINT','SIGTERM'])process.on(signal,()=>void shutdown(signal).catch(e=>{log('owner-failures.jsonl',{stage:'shutdown',code:e.code||e.name});process.exitCode=1;}));
}catch(e){
 log('owner-failures.jsonl',{stage:'startup',code:e.code||e.name,message:String(e.message).replace(/[0-9a-f]{64}/g,'[sha-or-token-redacted]')});
 await shutdown('startup-failure');
}
