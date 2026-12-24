/** Explicit finite native test: one preserved raw fixture, two saved Builds/exports, two new host executions.
 * No music generation; no shipping/device/Live claims. The supplied fixture and executables must be pinned.
 */
import assert from 'node:assert/strict';
import {readFile,writeFile,mkdir,cp,rename} from 'node:fs/promises';
import path from 'node:path';
import {randomUUID} from 'node:crypto';
import {spawnSync} from 'node:child_process';
import {startServer} from '../server.ts';
import {sha256,scanTree} from '../safety.ts';
import {authoredTimingInput} from '../authored_timing.ts';
assert.equal(process.env.BUGU_AUTHORED_HANDOFF_APPROVED,'one-project-two-saved-exports');
const config=JSON.parse(await readFile(process.argv[2],'utf8')),root=path.resolve(process.argv[3]);
await mkdir(root,{mode:0o700});
for(const p of Object.values(config.executables))assert.equal(sha256(await readFile(p.path)),p.sha256);
const fixture=path.join(root,'author-source'),workRoot=path.join(root,'author-work'),isolated=path.join(root,'host');
await cp(config.fixture,fixture,{recursive:true,errorOnExist:true,force:false});const original=(await scanTree(fixture,20*1024*1024)).hash;assert.equal(original,config.fixtureSha256);
await mkdir(isolated);
const ledger=[],cases=[];
async function save(){await writeFile(path.join(root,'HTTP.json'),JSON.stringify(ledger,null,2));}
const c=await startServer({workRoot,executables:config.executables,projects:[{id:'raw',name:'Preserved authored fixture',path:fixture}]});
async function req(url,body,expected=200){
 const r=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{Origin:c.origin,'X-Bugu-Token':c.token,...(body===undefined?{}:{'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)})});
 const value=await r.json();if(!url.startsWith('/api/operations/')||value.status!=='running'){ledger.push({url,status:r.status,value});await save();}assert.equal(r.status,expected,JSON.stringify(value));return value;
}
async function operation(url,body){const start=await req(url,{requestId:randomUUID(),...body},202),deadline=Date.now()+300000;while(Date.now()<deadline){const x=await req('/api/operations/'+start.operationId);if(x.status!=='running'){assert.equal(x.status,'succeeded',JSON.stringify(x));assert.equal(x.receiptStatus,'persisted');return x;}await new Promise(r=>setTimeout(r,100));}throw Error('operation timeout');}
function binding(s){return {expectedRevision:s.revision,artifactId:s.artifact.id,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};}
async function download(v,name){
 const response=await fetch(c.origin+v.url,{headers:{Origin:c.origin,'X-Bugu-Token':c.token}});assert.equal(response.status,200);assert.equal(response.headers.get('content-type'),'application/zip');const b=Buffer.from(await response.arrayBuffer());assert.equal(b.length,v.bytes);assert.equal(sha256(b),v.sha256);await writeFile(path.join(isolated,name+'.zip'),b,{flag:'wx'});
 // Stored ZIP, exact outputs only. No extraction of arbitrary archive paths.
 const entries=new Map();let off=0;while(b.readUInt32LE(off)===0x04034b50){assert.equal(b.readUInt16LE(off+8),0);const n=b.readUInt16LE(off+26),extra=b.readUInt16LE(off+28),length=b.readUInt32LE(off+18),name=b.toString('utf8',off+30,off+30+n),start=off+30+n+extra;assert.ok(!entries.has(name));entries.set(name,b.subarray(start,start+length));off=start+length;}
 const manifest=JSON.parse(entries.get('handoff.json'));assert.equal(manifest.schema,'bugu.sme.authored-runtime-handoff/v1');assert.equal(manifest.tools.runtime.sha256,config.executables.authoredSceneRuntimeV1.sha256);assert.equal(entries.size,manifest.inventory.length+1);
 const dest=path.join(isolated,name);await mkdir(dest);await mkdir(path.join(dest,'bundle'));
 for(const row of manifest.inventory){const filename=row.path+(row.kind==='directory'?'/':'');assert.ok(/^(bundle\/([a-z-]+\.(json|toml|smebank|wav))?|README\.txt)$/.test(filename),filename);const data=entries.get(filename);assert.ok(data);assert.equal(row.bytes,data.length);assert.equal(row.sha256,sha256(data));if(row.kind==='file')await writeFile(path.join(dest,row.path),data,{flag:'wx'});}
 await writeFile(path.join(dest,'handoff.json'),entries.get('handoff.json'),{flag:'wx'});
 return {manifest,dest};
}
try{
 assert.equal((await req('/api/bootstrap')).capabilities.authoredTimingRuntimeExportV1,true);
 const instanceId=(await req('/api/recovery')).instanceId;
 let s=(await operation('/api/projects/raw/authored-init',{instanceId,expectedProjectSha256:sha256(await readFile(path.join(fixture,'project.toml'))),expectedPolicySha256:sha256(await readFile(path.join(fixture,'authored-policy.json'))),policyPath:'authored-policy.json',name:'Handoff A',acknowledgeNewHistory:true})).session;
 const originalTiming=authoredTimingInput(s.draft.authored_timing);
 for(const name of ['A','B']){
   if(name==='B'){
     const timing=structuredClone(originalTiming);for(const cue of timing.exit_cues)cue.tick+=config.cueDeltaTicks;
     s=(await operation('/api/sessions/'+s.id+'/commands',{expectedRevision:s.revision,action:{type:'set-authored-timing',timing,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}})).session;
     assert.equal(s.draft.dirty,true);
     const old=cases[0].descriptor;assert.equal((await fetch(c.origin+old.url,{headers:{Origin:c.origin,'X-Bugu-Token':c.token}})).status,409);
     s=(await operation('/api/sessions/'+s.id+'/save-as',{name:'Handoff B',expectedRevision:s.revision})).session;assert.equal(s.draft.dirty,false);assert.deepEqual(authoredTimingInput(s.draft.authored_timing),timing);
   }
   const build=await operation('/api/sessions/'+s.id+'/build',{expectedRevision:s.revision});s=build.session;assert.ok(s.artifact.authoredTiming);
   const exportOp=await operation('/api/sessions/'+s.id+'/export-runtime',binding(s)),v=exportOp.runtimeExport;assert.equal(v.schema,'bugu.sme.authored-runtime-export/v1');assert.equal(v.routeBindingSha256,s.draft.script_sha256);
   const {manifest,dest}=await download(v,name);assert.equal(manifest.preview.sha256,s.artifact.sha256);assert.equal(manifest.preview.bytes,s.artifact.bytes);assert.equal(manifest.bundle.scriptSha256,s.draft.script_sha256);
   cases.push({name,descriptor:v,manifest,dest,draft:s.draft,buildId:build.id,sourceProject:path.join(workRoot,s.projectLocation)});await writeFile(path.join(root,'cases.json'),JSON.stringify(cases,null,2));
 }
 assert.equal((await scanTree(fixture,20*1024*1024)).hash,original);
} finally {await c.close();}
assert.equal(cases.length,2);assert.equal(cases[0].manifest.bundle.scriptSha256,cases[1].manifest.bundle.scriptSha256);assert.notEqual(cases[0].manifest.authoredTiming.timingSha256,cases[1].manifest.authoredTiming.timingSha256);
// Detach registered author paths. Runtime sees only relocated package, not the editor or its original inputs.
await rename(fixture,path.join(root,'preserved-source'));await rename(workRoot,path.join(root,'preserved-author-work'));
const pin=config.executables.authoredSceneRuntimeV1;const reports=[];
for(const x of cases){
 const relocated=path.join(isolated,'relocated-'+x.name);await rename(x.dest,relocated);const output=path.join(isolated,'output-'+x.name);
 assert.equal(sha256(await readFile(pin.path)),pin.sha256);
 const proc=spawnSync(pin.path,['--bundle',path.join(relocated,'bundle'),'--output-dir',output],{cwd:isolated,timeout:120000,maxBuffer:1024*1024,encoding:'utf8'});
 await writeFile(path.join(isolated,'host-'+x.name+'.log'),JSON.stringify({status:proc.status,signal:proc.signal,stdout:proc.stdout,stderr:proc.stderr},null,2));assert.equal(proc.status,0,proc.stderr);assert.equal(proc.signal,null);
 const wav=await readFile(path.join(output,'output.wav'));assert.equal(wav.length,x.manifest.preview.bytes);assert.equal(sha256(wav),x.manifest.preview.sha256);
 const report=JSON.parse(await readFile(path.join(output,'report.json'),'utf8'));assert.equal(report.qualification,'runtime_execution_only');assert.equal(report.scene.session_closed,true);assert.equal(report.scene.shutdown_sample_leases,0);assert.equal(report.scene.shutdown_live_instances,0);reports.push({name:x.name,output,sha256:sha256(wav),frames:report.scene.rendered_frames,transitions:report.scene.transitions});
 x.relocated=relocated;x.output=output;x.sourceProject=x.sourceProject.replace(workRoot,path.join(root,'preserved-author-work'));
}
assert.notEqual(reports[0].sha256,reports[1].sha256);assert.notDeepEqual(reports[0].transitions.map(x=>x.onset_frame),reports[1].transitions.map(x=>x.onset_frame));
// Missing declared sidecar must fail, not search back into source workspaces.
const missing=path.join(isolated,'missing-sidecar');await cp(path.join(cases[1].relocated,'bundle'),missing,{recursive:true,errorOnExist:true,force:false});await rename(path.join(missing,'timing.json'),path.join(isolated,'preserved-missing-timing.json'));
const bad=spawnSync(pin.path,['--bundle',missing,'--output-dir',path.join(isolated,'rejected-output')],{cwd:isolated,timeout:120000,maxBuffer:1024*1024,encoding:'utf8'});assert.equal(bad.status,1);assert.equal(bad.signal,null);await writeFile(path.join(isolated,'missing-sidecar.log'),JSON.stringify({status:bad.status,stdout:bad.stdout,stderr:bad.stderr},null,2));
await writeFile(path.join(root,'cases.json'),JSON.stringify(cases,null,2));await writeFile(path.join(root,'RESULT.json'),JSON.stringify({reports,serverClosed:true,authorPathsDetached:true,missingSidecarRejected:true,physicalDeviceQualified:false,shippingQualified:false},null,2));
