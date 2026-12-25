// Independent production runner.ts actual native operations on Windows.
// No HTTP or other roles enabled, no new music, only prior authorized fixtures.
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {createHash} from 'node:crypto';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {runChild} from '../tools/sme_web_editor/runner.ts';
import {WindowsRunnerContext,windowsPublicationUnknown} from '../tools/sme_web_editor/windows_runner.ts';
import {startWindowsSupervisor} from '../tools/sme_web_editor/windows_supervisor.mjs';

const [supervisorPath,workerPath,binDir,buildDir,hostDir,work]=process.argv.slice(2);
assert.equal(process.platform,'win32');await fs.mkdir(work);
const sha=b=>createHash('sha256').update(b).digest('hex');
const pin=async p=>({path:p,sha256:sha(await fs.readFile(p))});
const supervisor=await pin(supervisorPath),worker=await pin(workerPath);
const graph=await pin(path.join(binDir,'sme-author-graph-project-v3.exe'));
const runtime=await pin(path.join(binDir,'sme-scene-graph-project-v3.exe'));
const fault=await pin(path.join(binDir,'sme-scene-graph-windows-host-fault-probe.exe'));
const fixture=JSON.parse(await fs.readFile(path.join(buildDir,'result.json'),'utf8'));
const host=JSON.parse(await fs.readFile(path.join(hostDir,'result.json'),'utf8'));
assert.equal(fixture.status,'PASS');assert.equal(host.status,'PASS');
const input=path.join(buildDir,'私有 projects','saved edited');
const planA=path.join(buildDir,'明确 route A.json'),planB=path.join(buildDir,'明确 route B.json'),gain=path.join(buildDir,'增益 plan.json');
async function inventory(root){
  const result={};
  async function walk(dir){for(const name of (await fs.readdir(dir)).sort()){
    const f=path.join(dir,name),st=await fs.lstat(f),rel=path.relative(root,f);
    assert(!st.isSymbolicLink());if(st.isDirectory()){result[rel]='dir';await walk(f);}else{assert(st.isFile());result[rel]=sha(await fs.readFile(f));}
  }}await walk(root);return result;
}
const before=await inventory(input),planHashes=await Promise.all([planA,planB,gain].map(async f=>sha(await fs.readFile(f))));
const root=path.join(work,'私有 Web 工作区');
const ctx=await WindowsRunnerContext.create({workRoot:root,supervisor,projectV3:graph,runtimeV3:runtime,inputRoots:[buildDir]});
const operation=await ctx.provisionOperation('ordinary');
const cases=[];
const makeControl=()=>({cancelRequested:false,logBytes:0});
const control=makeControl();
const existingLogs=[];
async function unchanged(){
  assert.deepEqual(await inventory(input),before);
  assert.deepEqual(await Promise.all([planA,planB,gain].map(async f=>sha(await fs.readFile(f)))),planHashes);
  for(const p of [supervisor,worker,graph,runtime,fault])assert.deepEqual(await pin(p.path),p);
}
async function invoke(label,p,args,options={}){
  const c=options.control??control,dir=options.dir??operation,context=options.ctx??ctx;
  const r=await runChild(p,args,dir,label,options.timeout??180000,c,context.workRoot,context);
  assert.equal(r.stderr,'');assert.equal(r.stdout,await fs.readFile(path.join(dir,label+'.stdout.log'),'utf8'));
  assert.equal((await fs.readFile(path.join(dir,label+'.stderr.log'))).length,0);
  cases.push(label);existingLogs.push([path.join(dir,label+'.stdout.log'),sha(Buffer.from(r.stdout))]);
  console.log(JSON.stringify({case:label,status:'success',stdoutBytes:Buffer.byteLength(r.stdout),stdoutSha256:sha(Buffer.from(r.stdout)),custodyUnknown:Boolean(c.custodyUnknown),publicationUnknown:Boolean(c.publicationUnknown),logBytes:c.logBytes}));
  assert.equal(c.terminate,undefined);return r;
}
function failure(e,code){assert.equal(e.code,code,String(e));return true;}
async function rejects(label,fn,code,c=control,check=()=>{}){
  let found;
  await assert.rejects(fn(),e=>{found=e;return failure(e,code);});
  check(found);cases.push(label);
  console.log(JSON.stringify({case:label,status:'rejected',code:found.code,details:found.details??null,custodyUnknown:Boolean(c.custodyUnknown),publicationUnknown:Boolean(c.publicationUnknown),logBytes:c.logBytes}));
  assert.equal(c.terminate,undefined);
}
const read=await invoke('read',graph,['--operation','read','--project',input]);
assert.equal(sha(Buffer.from(read.stdout)),'c9b29264632848ad1421255486e29e408ad51b3538a28c67a041c4270f16cbff');
await invoke('preview',graph,['--operation','preview','--project',input,'--plan',planA]);
const bundleA=path.join(operation,'bundle A'),renderA=path.join(operation,'render A');
const buildA=await invoke('build-A',graph,['--operation','build','--project',input,'--plan',planA,'--output-dir',bundleA]);
assert.deepEqual(JSON.parse(buildA.stdout),fixture.builds.A.summary);
await invoke('render-A',runtime,['--bundle',bundleA,'--output-dir',renderA]);
const saved=path.join(operation,'gain saved'),bundleB=path.join(operation,'bundle B'),renderB=path.join(operation,'render B');
const save=await invoke('save-gain',graph,['--operation','save','--project',input,'--plan',gain,'--output-dir',saved]);
assert.equal(JSON.parse(save.stdout).final_revision,3);
await invoke('read-gain',graph,['--operation','read','--project',saved]);
const buildB=await invoke('build-B',graph,['--operation','build','--project',saved,'--plan',planB,'--output-dir',bundleB]);
assert.deepEqual(JSON.parse(buildB.stdout),fixture.builds.B.summary);
await invoke('render-B',runtime,['--bundle',bundleB,'--output-dir',renderB]);
const successfulWav=await Promise.all([renderA,renderB].map(async r=>sha(await fs.readFile(path.join(r,'output.wav')))));
assert.deepEqual(successfulWav,host.wav_sha256);
for(const [target,label] of [[renderA,'A'],[renderB,'B']]){
  const report=JSON.parse(await fs.readFile(path.join(target,'report.json'),'utf8'));assert.equal(report.result,'passed');
  assert.equal(report.worker_joined,true);assert.equal(report.session_closed,true);assert.equal(report.provider_destroyed,true);
  assert.equal(report.shutdown_live_instances,0);assert.equal(report.shutdown_sample_leases,0);
  assert.deepEqual(report.transitions.map(x=>x.onset_frame),host.onsets);assert.deepEqual(report.route_edge_ids,host.executed_edges);
  const rows=JSON.parse(await fs.readFile(path.join(target,'artifacts.json'),'utf8'));assert.equal(rows.result,'passed');
  for(const f of rows.files){const bytes=await fs.readFile(path.join(target,f.name));assert.equal(bytes.length,f.bytes);assert.equal(sha(bytes),f.sha256);}
  console.log(JSON.stringify({case:'actual-runtime-artifact-'+label,route:report.route_edge_ids,onsets:host.onsets,wavSha:report.output_sha256,resourcesRetired:true}));
}
const stable={A:await inventory(bundleA),B:await inventory(bundleB),renderA:await inventory(renderA),renderB:await inventory(renderB),saved:await inventory(saved)};
await rejects('stale-plan',()=>runChild(graph,['--operation','apply','--project',saved,'--plan',planA],operation,'stale-plan',180000,control,root,ctx),'process_failed',control,e=>{
  assert.equal(e.details.exitCode,1);assert.equal(e.details.signal,null);assert.match(e.details.stderr,/StaleRevision/);assert.equal(Boolean(control.custodyUnknown),false);assert.equal(Boolean(control.publicationUnknown),false);
});
await invoke('retry-after-stale',graph,['--operation','read','--project',saved]);
await rejects('log-collision',()=>runChild(graph,['--operation','read','--project',input],operation,'read',180000,control,root,ctx),'windows_preflight_rejected');
await rejects('role-denial',()=>runChild(worker,['argv','untrusted'],operation,'role',1000,control,root,ctx),'v3_tool_unavailable');
await rejects('fault-flag-denial',()=>runChild(graph,['--operation','read','--project',input,'--test-publication-fault','reserve'],operation,'fault-flag',1000,control,root,ctx),'invalid_argument');
await rejects('outside-output',()=>runChild(graph,['--operation','build','--project',input,'--output-dir',path.join(work,'denied')],operation,'outside',1000,control,root,ctx),'output_input_conflict');
await rejects('unopted-runner',()=>runChild(graph,['--operation','read','--project',input],operation,'unopted',1000,control,root),'unsupported_platform');
// Real semantic failure, not a simulated worker: mutate only a new private test
// Build output, never the original immutable bundles or authored source.
const badBundle=path.join(operation,'bad bundle'),diagnostic=path.join(operation,'failed diagnostic');
await invoke('build-bad-copy',graph,['--operation','build','--project',input,'--plan',planA,'--output-dir',badBundle]);
const badFile=path.join(badBundle,'bank.smebank');const damaged=await fs.readFile(badFile);damaged[damaged.length-1]^=1;await fs.writeFile(badFile,damaged);
await rejects('runtime-known-failure',()=>runChild(runtime,['--bundle',badBundle,'--output-dir',diagnostic],operation,'runtime-known-failure',180000,control,root,ctx),'process_failed',control,e=>{
  assert.match(e.details.stderr,/PayloadMismatch/);assert.match(e.details.stderr,/windows_runtime=failed windows_custody=none windows_publication=published/);assert.equal(Boolean(control.custodyUnknown),false);assert.equal(Boolean(control.publicationUnknown),false);
});
assert.equal(JSON.parse(await fs.readFile(path.join(diagnostic,'report.json'),'utf8')).result,'failed');
await assert.rejects(fs.lstat(path.join(diagnostic,'output.wav')),{code:'ENOENT'});
// An admitted child name replaced by a new genuine private directory is still
// a different identity, not the old operation. Do not overwrite any evidence.
const swapped=await ctx.provisionOperation('swap'),oldBinding=ctx.binding(swapped,'identity');
await fs.rename(swapped,path.join(root,'swap-retained'));
const p=spawn(supervisor.path,['--self-sha',supervisor.sha256,'--provision-child',root,ctx.rootId,'swap'],{cwd:root,windowsHide:true,shell:false,stdio:['ignore','pipe','pipe']});
let po='',pe='';p.stdout.on('data',b=>po+=b);p.stderr.on('data',b=>pe+=b);
assert.equal(await new Promise((resolve,reject)=>{p.once('error',reject);p.once('close',resolve);}),0);assert.equal(pe,'');
assert.notEqual(JSON.parse(po).identity,oldBinding.cwdId);
await rejects('operation-identity-changed',()=>runChild(graph,['--operation','read','--project',input],swapped,'identity',1000,makeControl(),root,ctx),'workspace_rejected');
assert.deepEqual(await fs.readdir(swapped),[]);
// A lower trusted cap demonstrates real native work budget interruption,
// including final recheck if worker exits before the monitor pass.
const small=await WindowsRunnerContext.create({workRoot:path.join(work,'bounded work'),supervisor,projectV3:graph,runtimeV3:runtime,inputRoots:[buildDir],workBytes:8192});
const smallDir=await small.provisionOperation('limited'),smallControl=makeControl();
await rejects('workspace-live-byte-cap',()=>runChild(graph,['--operation','build','--project',input,'--output-dir',path.join(smallDir,'bundle')],smallDir,'limited',180000,smallControl,small.workRoot,small),'work_limit',smallControl,e=>{
  assert.equal(Boolean(smallControl.custodyUnknown),false);assert.equal(smallControl.publicationUnknown,true);
});
await rejects('quarantine-no-reuse',()=>runChild(graph,['--operation','read','--project',input],smallDir,'no-reuse',1000,makeControl(),small.workRoot,small),'publication_unknown');
// Real supervised process terminal cases require trusted test-only role;
// these call the same private transport (not the ordinary production role list).
async function awaitReady(file,ms=15000){const end=Date.now()+ms;for(;;){try{const s=await fs.readFile(file,'utf8');if(s.includes('ready'))return s;}catch{}if(Date.now()>=end)throw Error('ready timeout');await new Promise(r=>setTimeout(r,20));}}
async function rawStart(name,pin,args,timeoutMs=20000,cap=1024*1024){
  const dir=await ctx.provisionOperation(name);
  return {dir,op:await startWindowsSupervisor({supervisor,child:pin,argv:args,cwd:dir,logDir:dir,timeoutMs,cap,privateBinding:ctx.binding(dir,'worker')})};
}
async function rawFinish(name,started,status,reason,exitCode){
  const r=await started.op.completion;
  assert.equal(r.status,status,JSON.stringify({...r,stdout:r.stdout.toString(),stderr:r.stderr.toString()}));
  if(reason)assert.equal(r.reason,reason);
  if(exitCode!==undefined)assert.equal(r.exitCode,exitCode);
  assert.equal(r.custodyUnknown,status==='unknown');assert.equal(r.publishEligible,status==='normal'&&r.exitCode===0);
  cases.push(name);console.log(JSON.stringify({case:name,status:r.status,reason:r.reason,exitCode:r.exitCode,terminal:r.terminal,publishEligible:r.publishEligible,custodyUnknown:r.custodyUnknown,stdoutBase64:r.stdout.toString('base64'),stderrBase64:r.stderr.toString('base64')}));return r;
}
process.env.BUGU_PRIVATE_ENV_WITNESS='synthetic test sentinel';
const environment=await rawFinish('private-environment',await rawStart('environment',worker,['env']),'normal','completed',0);
assert.deepEqual(JSON.parse(environment.stdout.toString()),{secretAbsent:true,tempIsCwd:true});
delete process.env.BUGU_PRIVATE_ENV_WITNESS;
const sibling=spawn(worker.path,['hang'],{stdio:['ignore','pipe','pipe'],shell:false,windowsHide:true});
let siblingReady='';sibling.stdout.on('data',b=>siblingReady+=b);
const siblingExit=new Promise((resolve,reject)=>{sibling.once('error',reject);sibling.once('close',resolve);});
try{
  const end=Date.now()+10000;while(!siblingReady.includes('ready')){assert.ok(Date.now()<end);await new Promise(r=>setTimeout(r,20));}
  const cancelling=await rawStart('cancel',worker,['hang']);await awaitReady(path.join(cancelling.dir,'worker.stdout.log'));cancelling.op.cancel();
  await rawFinish('private-cancel',cancelling,'interrupted','cancelled');
  const timeout=await rawStart('timeout',worker,['hang'],1200);await awaitReady(path.join(timeout.dir,'worker.stdout.log'));
  await rawFinish('private-timeout',timeout,'interrupted','timeout');
  const log=await rawStart('logcap',worker,['log'],20000,4096);const logs=await rawFinish('private-log-limit',log,'interrupted','log_limit');assert.equal(logs.stdout.length+logs.stderr.length,4096);
  await rawFinish('private-descendant',await rawStart('descendant',worker,['tree']),'interrupted','descendants_remaining',17);
  const lost=await rawStart('lost',worker,['hang']);const witness=await awaitReady(path.join(lost.dir,'worker.stdout.log'));
  const pid=witness.match(/"pid":(\d+)/);assert.ok(pid);
  const watcher=spawn(worker.path,['watch',pid[1]],{stdio:['ignore','pipe','pipe'],shell:false,windowsHide:true});
  let watchOut='',watchErr='';watcher.stdout.on('data',b=>watchOut+=b);watcher.stderr.on('data',b=>watchErr+=b);
  const watchExit=new Promise((resolve,reject)=>{watcher.once('error',reject);watcher.once('close',resolve);});
  const watchDeadline=Date.now()+10000;while(!watchOut.includes('watch-ready')){assert.ok(Date.now()<watchDeadline);await new Promise(r=>setTimeout(r,20));}
  assert.equal(lost.op.supervisorProcess.kill(),true);
  await rawFinish('private-terminal-lost',lost,'unknown');
  assert.equal(await watchExit,0);assert.match(watchOut,/watch-exit=/);assert.equal(watchErr,'');
  console.log(JSON.stringify({case:'private-terminal-lost-watcher',stdout:watchOut,stderr:watchErr}));
  assert.equal(sibling.exitCode,null);assert.equal(sibling.signalCode,null);
}finally{if(sibling.exitCode===null)sibling.kill();await siblingExit;}
// Actual native output unknown vs process known normal. Fault CLI stays a
// separate trusted test-only binary, not admitted by production runChild.
const faultDir=await ctx.provisionOperation('fault');
const faultResult=await rawFinish('native-publication-unknown',{
  dir:faultDir,op:await startWindowsSupervisor({supervisor,child:fault,argv:['--bundle',bundleB,'--output-dir',path.join(faultDir,'maybe published'),'--windows-private-output','v1','--test-publication-fault','after_publish_verify'],cwd:faultDir,logDir:faultDir,timeoutMs:180000,cap:1024*1024,privateBinding:ctx.binding(faultDir,'worker')})
},'normal','completed',1);
assert.equal(windowsPublicationUnknown(faultResult.stderr.toString()),true);
assert.match(faultResult.stderr.toString(),/windows_runtime=passed windows_custody=closed windows_publication=unknown/);
assert.equal(sha(await fs.readFile(path.join(faultDir,'maybe published','output.wav'))),host.wav_sha256[1]);
assert.deepEqual(await inventory(bundleA),stable.A);assert.deepEqual(await inventory(bundleB),stable.B);
assert.deepEqual(await inventory(renderA),stable.renderA);assert.deepEqual(await inventory(renderB),stable.renderB);assert.deepEqual(await inventory(saved),stable.saved);
for(const [f,h] of existingLogs)assert.equal(sha(await fs.readFile(f)),h);
await unchanged();
const summary={schema:'bugu.sme.windows-private-runner-gate/v1',status:'PASS',cases,actualWavSha256:successfulWav,expectedWavSha256:host.wav_sha256,
  processCustodyAndPublicationIndependent:true,sourceUnchanged:true,privateRunner:true,productionHttpEnabled:false,
  nativeBuildAndRuntime:true,supervisor,graph,runtime,workspaceIdentity:ctx.rootId};
await fs.writeFile(path.join(work,'result.json'),JSON.stringify(summary,null,2));
console.log(JSON.stringify(summary));
