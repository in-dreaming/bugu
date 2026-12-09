/** Two-call real qualification of production inspect/reproduce on an authentic HTTP ZIP.
 * Node24: node constant-tempo-stinger-handoff.integration.mjs CONFIG WORKFLOW_ROOT FRESH_ROOT
 * External test custody manifest is independently pinned here, not archive-selected authority.
 * No kit packaging, browser, device, or SDK claim. Serial, no retries; preserve failures.
 */
import assert from 'node:assert/strict';
import cp from 'node:child_process';
import {syncBuiltinESMExports} from 'node:module';
import {readFile,writeFile,mkdir,copyFile,chmod} from 'node:fs/promises';
import path from 'node:path';
import {hash,json,persist,tree,pin} from './constant-tempo-stinger-workflow.helpers.mjs';
assert.equal(process.argv.length,5,'CONFIG WORKFLOW_ROOT FRESH_ROOT');
const config=await json(path.resolve(process.argv[2])),workflow=path.resolve(process.argv[3]),root=path.resolve(process.argv[4]);
await mkdir(root,{mode:0o700});const prior=await json(path.join(workflow,'report.json'));assert.equal(prior.status,'passed');
const evidence=prior.oracles.find(x=>x.label==='saved-128');assert.ok(evidence);
const archive=path.join(workflow,'runtime-128.zip'),bytes=await readFile(archive),archiveSha256=hash(bytes),sourceBefore=await tree(evidence.source);
const kit=path.join(root,'external-runtime');await mkdir(kit,{mode:0o700});const external=config.executables.constantTempoStingerRuntimeV1;await pin(external);await pin(config.oracle);
const runtime={path:path.join(kit,'consumer'),sha256:external.sha256};await copyFile(external.path,runtime.path);await chmod(runtime.path,0o700);await pin(runtime);
const manifest=path.join(kit,'external-test-custody.json');await persist(manifest,{schema:'bugu.test.external-runtime-custody/v1',runtime,archiveSha256});const manifestSha256=hash(await readFile(manifest));
const frozen={maximumNativeInvocations:2,automaticRetries:0,archive,archiveSha256,source:evidence.source,sourceBefore,runtime,oracle:config.oracle,manifestSha256,browserExecution:false};await persist(path.join(root,'intentions.json'),frozen);
const calls=[],original=cp.spawn;cp.spawn=function(command,args,options){assert.ok(calls.length<2,'Two-call budget');assert.ok([runtime.path,config.oracle.path].includes(command),'No archive-selected executable');const item={command,args,closed:false};calls.push(item);const child=original.call(this,command,args,options);child.once('spawn',()=>item.pid=child.pid);child.once('close',(code,signal)=>Object.assign(item,{closed:true,code,signal}));return child;};syncBuiltinESMExports();
const {inspectConstantTempoStingerRuntimeHandoff,reproduceConstantTempoStingerRuntimeHandoff}=await import('../constant_tempo_stinger_runtime_handoff.ts');
try{
 const inspection=inspectConstantTempoStingerRuntimeHandoff(bytes,archiveSha256,runtime);assert.equal(inspection.bpm,128);await persist(path.join(root,'inspection.json'),inspection);
 const verifyKit=async()=>{await pin(runtime);assert.equal(hash(await readFile(manifest)),manifestSha256);};
 const output=path.join(root,'fresh-reproduction');const reproduction=await reproduceConstantTempoStingerRuntimeHandoff({archivePath:archive,expectedSha256:archiveSha256,output,kitRoot:kit,kitManifestSha256:manifestSha256,runtimePin:runtime,verifyKit,control:{cancelRequested:false,logBytes:0}});
 assert.equal(reproduction.result,'passed');assert.equal(reproduction.wav.sha256,inspection.previewSha256);assert.equal(reproduction.nativeCleanupObserved,true);assert.equal(reproduction.processGroupClosed,true);
 const oracleReport=path.join(root,'independent-oracle.json');const args=['--bundle',path.join(output,'bundle'),'--project',evidence.source,'--output-dir',path.join(output,'render'),'--report',oracleReport,'--expected-route',path.join(workflow,'saved-128-route.json'),'--expected-bpm','128'];
 const result=await new Promise((resolve,reject)=>{const child=cp.spawn(config.oracle.path,args,{cwd:root,stdio:['ignore','pipe','pipe'],timeout:300000,killSignal:'SIGTERM'});let stdout='',stderr='';child.stdout.on('data',x=>stdout+=x);child.stderr.on('data',x=>stderr+=x);child.once('error',reject);child.once('close',(code,signal)=>resolve({code,signal,stdout,stderr}));});await writeFile(path.join(root,'oracle.stdout.log'),result.stdout);await writeFile(path.join(root,'oracle.stderr.log'),result.stderr);assert.equal(result.code,0);assert.equal(result.signal,null);
 const oracle=await json(oracleReport);assert.equal(oracle.result,'passed');assert.equal(oracle.scene.metrics.mismatched_samples,0);assert.equal(oracle.overlay.compared_overlay_frames,8192);assert.equal(oracle.overlay.compared_overlay_samples,16384);assert.equal(oracle.overlay.onset_preceding_sample_compared,true);assert.equal(oracle.overlay.terminal_following_sample_compared,true);
 assert.equal(calls.length,2);assert.ok(calls.every(x=>x.closed&&x.code===0&&x.signal===null));for(const c of calls)for(const id of [c.pid,-c.pid])assert.throws(()=>process.kill(id,0),e=>e.code==='ESRCH');
 await verifyKit();await pin(external);await pin(config.oracle);assert.deepEqual(await tree(evidence.source),sourceBefore);assert.equal(hash(await readFile(archive)),archiveSha256);
 await persist(path.join(root,'report.json'),{status:'passed',inspection,reproduction,nativeInvocations:calls.length,independentPcmOracle:oracleReport,mismatchedSamples:0,allNativeClosedAndAbsent:true,scope:'production_handoff_helper_exact_offline_and_independent_pcm_not_kit_browser_device'});
}catch(e){await persist(path.join(root,'failure.json'),{error:String(e),stack:e.stack});throw e;}finally{await persist(path.join(root,'native-custody.json'),calls);cp.spawn=original;syncBuiltinESMExports();}
