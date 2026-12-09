/** Real HTTP + independently pinned native V3 tools + fresh Node processes.
 * Run only after the native tools have been built/frozen. No mock executables.
 * This validates the bridge and playback receipts, not the independent PCM oracle.
 */
import assert from 'node:assert/strict';
import {fork} from 'node:child_process';
import {once} from 'node:events';
import {readFile,writeFile,mkdir,cp,readdir} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';

const here=path.dirname(fileURLToPath(import.meta.url));
assert.equal(process.argv.length,5,'Usage: node cue-timeline-v3.integration.mjs FRESH_EVIDENCE_ROOT TOOL_PINS_JSON NATIVE_CREATED_V3_PROJECT');
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
assert.ok(pins.projectV3&&pins.runtimeV3,'Separate pinned V3 project/runtime roles required.');
const original=path.join(root,'original');await cp(path.resolve(process.argv[4]),original,{recursive:true,errorOnExist:true});
const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
async function tree(dir){const rows=[];async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const file=path.join(d,e.name);if(e.isDirectory())await walk(file);else {assert.ok(e.isFile(),'No symlinks in fixtures.');rows.push([path.relative(dir,file),hash(await readFile(file))]);}}}await walk(dir);return hash(JSON.stringify(rows.sort()));}
const originalHash=await tree(original),children=[],events=[],builds=[],checkpoints=[];
const delay=ms=>new Promise(resolve=>setTimeout(resolve,ms));
async function launch(name,recoverFrom){
 const config={workRoot:path.join(root,name),executables:pins,projects:[{id:'original',name:'V3 original',path:original}],...(recoverFrom?{recoverFrom}:{})};
 const filename=path.join(root,`${name}-config.json`);await writeFile(filename,JSON.stringify(config));
 const child=fork(path.join(here,'restart-child.mjs'),[filename],{stdio:['ignore','ignore','pipe','ipc']});children.push(child);let stderr='';child.stderr.on('data',bytes=>stderr+=bytes);
 const msg=await Promise.race([once(child,'message').then(([m])=>m),once(child,'exit').then(([code,signal])=>{throw Error(`server ${name} exited ${code}/${signal}: ${stderr}`);})]);
 const context={...msg,child,config,name,async stop(){const exited=once(child,'exit');child.send('stop');await exited;await writeFile(path.join(root,`${name}-stderr.log`),stderr);}};
 events.push({event:'launch',name,pid:msg.pid,tokenSha256:hash(msg.token)});return context;
}
async function api(c,url,body,status=body?202:200){const r=await fetch(c.origin+url,{method:body?'POST':'GET',headers:{'X-Bugu-Token':c.token,...(body?{Origin:c.origin,'Content-Type':'application/json'}:{})},...(body?{body:JSON.stringify(body)}:{})});const v=await r.json();assert.equal(r.status,status,JSON.stringify(v));return v;}
async function op(c,url,body,succeeds=true){const {operationId}=await api(c,url,body);const deadline=Date.now()+620000;while(Date.now()<deadline){const v=await api(c,`/api/operations/${operationId}`);if(v.status!=='running'){events.push({event:'operation',process:c.name,id:operationId,kind:v.kind,status:v.status,diagnostics:v.diagnostics});if(succeeds)assert.equal(v.status,'succeeded',JSON.stringify(v));return v;}await delay(100);}throw Error('Native bridge operation exceeded its execution deadline.');}
async function command(c,s,action,name){return (await op(c,`/api/sessions/${s.id}/commands`,{requestId:name,expectedRevision:s.revision,action})).session;}
function facts(s){const d=s.draft;return {source:d.draft_sha256,policy:d.policy_sha256,authority:d.authority_sha256,saved_revision:d.saved_revision,revision:d.document_revision,generation:d.generation,dirty:d.dirty,source_dirty:d.source_dirty,history_dirty:d.history_dirty,can_undo:d.can_undo,can_redo:d.can_redo,states:d.states,edges:d.edges,initial:d.initial_state,route:d.route,script:d.script_sha256,provenance:d.provenance_sha256,route_binding:d.route_binding_sha256,author_layout:d.author_layout,cue_timing:d.cue_timing};}
async function save(c,s,name){const result=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:`save-${name.replaceAll(' ','-')}`,expectedRevision:s.revision,name});assert.equal(result.publication.status,'observed');assert.equal(result.publication.registered,true);assert.equal(result.session.draft.dirty,false);assert.equal(result.session.draft.saved_revision,s.draft.document_revision);return result.session;}
async function build(c,s,name){
 const expectedRoute=path.join(root,`${name}-expected-route.json`);await writeFile(expectedRoute,JSON.stringify(s.draft.route.state_ids)+'\n');
 const result=await op(c,`/api/sessions/${s.id}/build`,{requestId:`build-${name}`,expectedRevision:s.revision},false);
 const dir=path.join(c.config.workRoot,'operations',result.id),evidence={name,status:result.status,operationId:result.id,project:path.join(dir,'input-project'),bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,wavSha256:null,sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,routeBindingSha256:s.draft.route_binding_sha256,independentPcmOracleRun:false,expectedStateTrackCounts:s.draft.states.map(state=>state.layers.length),expectedExitTicks:s.draft.cue_timing.states.map(state=>state.tick)};
 builds.push(evidence);await writeFile(path.join(root,'builds-progress.json'),JSON.stringify(builds,null,2)+'\n');
 assert.equal(result.status,'succeeded',JSON.stringify(result));assert.ok(result.artifact);
 const audio=await fetch(c.origin+result.artifact.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(audio.status,200);const bytes=Buffer.from(await audio.arrayBuffer());assert.equal(hash(bytes),result.artifact.sha256);assert.equal(bytes.subarray(8,12).toString(),'WAVE');evidence.wavSha256=hash(bytes);
 await writeFile(path.join(root,'builds-progress.json'),JSON.stringify(builds,null,2)+'\n');return result.session;
}
async function discovery(c,prior){const view=await api(c,'/api/recovery');assert.equal(view.diskRecovery.status,'available');assert.equal((await readdir(path.join(c.config.workRoot,'operations'))).length,0);assert.notEqual(view.instanceId,prior.instanceId);events.push({event:'recovery-discovery',process:c.name,instanceId:view.instanceId,priorInstanceId:prior.instanceId,candidates:view.diskRecovery.candidates,operationDirectories:0});return view;}
async function restore(c,candidate,expected,label){const request={candidateId:candidate.id,requestId:`restore-${label}`};const result=await op(c,'/api/recovery/restore',request);assert.deepEqual(facts(result.session),facts(expected));checkpoints.push({label,process:c.name,pid:c.pid,priorSessionId:expected.id,sessionId:result.session.id,projectLocation:result.session.projectLocation,facts:facts(result.session)});await writeFile(path.join(root,'checkpoints.json'),JSON.stringify(checkpoints,null,2)+'\n');assert.equal(result.session.validation.status,'not_run');assert.equal(result.session.artifact,null);assert.equal(result.publication,undefined);const same=await api(c,'/api/recovery/restore',request);assert.equal(same.operationId,result.id);const dir=path.join(c.config.workRoot,'operations',result.id);assert.ok(!(await readdir(dir)).some(name=>name==='publication.json'||name==='render'||name==='bundle'));return result.session;}
function structural(s,type,fields){return {type,...fields,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};}
function layerFacts(s,id){const state=s.draft.states.find(x=>x.layers.some(l=>l.id===id));assert.ok(state);const layer=state.layers.find(l=>l.id===id);return {state:state.id,segment:state.segment_id,layer};}
async function reject(c,s,action,label){const before=facts(s);const result=await op(c,`/api/sessions/${s.id}/commands`,{requestId:label,expectedRevision:s.revision,action},false);assert.equal(result.status,'failed');assert.deepEqual(facts(result.session),before);return result.session;}

function cueAction(s,stateId,tick){const c=s.draft.cue_timing.states.find(c=>c.state===stateId);assert.ok(c);return structural(s,'set-exit-cue',{stateId:c.state,segmentId:c.segment,cueId:c.cue,expectedTick:c.tick,tick});}
function tick(s,stateId){return s.draft.cue_timing.states.find(c=>c.state===stateId).tick;}
try{
 const a=await launch('process-a');a.instanceId=(await api(a,'/api/recovery')).instanceId;
 let s=(await op(a,'/api/sessions',{projectId:'original',requestId:'open-cue'})).session;
 assert.equal(s.draft.cue_timing.schema,'bugu.sme.exit-cue-timing/v1');
 const initial=facts(s),stateId=s.draft.initial_state;
 // Remove the known original ring return through a real command, yielding a
 // source-authored chain, not an independently invented execution script.
 const returning=s.draft.edges.find(e=>e.to===stateId);assert.ok(returning);
 s=await command(a,s,structural(s,'remove-edge',{edgeId:returning.id,expectedFrom:returning.from,expectedTo:returning.to}),'open-the-ring');
 assert.ok(!s.draft.edges.some(e=>e.to===stateId));
 s=await save(a,s,'Cue baseline chain');s=await build(a,s,'baseline');
 const baseline=facts(s),baseTick=tick(s,stateId);
 s=await command(a,s,cueAction(s,stateId,3001),'set-nonquantized-cue');
 assert.equal(tick(s,stateId),3001);assert.notEqual(s.draft.script_sha256,baseline.script);
 const changed=s.draft.draft_sha256,changedScript=s.draft.script_sha256;
 assert.deepEqual(s.draft.states,baseline.states);assert.deepEqual(s.draft.edges,baseline.edges);
 s=await command(a,s,{type:'undo'},'undo-cue');assert.equal(s.draft.draft_sha256,baseline.source);assert.equal(tick(s,stateId),baseTick);
 s=await command(a,s,{type:'redo'},'redo-cue');assert.equal(s.draft.draft_sha256,changed);assert.equal(s.draft.script_sha256,changedScript);
 s=await save(a,s,'Cue changed');s=await build(a,s,'changed');assert.notEqual(builds[0].wavSha256,builds[1].wavSha256);
 const second=s.draft.states.find(x=>x.id!==stateId).id;
 s=await command(a,s,cueAction(s,second,4608),'set-second-cue');
 s=await command(a,s,{type:'undo'},'undo-before-restart');assert.equal(s.draft.can_redo,true);
 const beforeRestart=s,aRoot=a.config.workRoot;await a.stop();
 const b=await launch('process-b',aRoot);b.instanceId=(await api(b,'/api/recovery')).instanceId;const view=await discovery(b,a);
 s=await restore(b,view.diskRecovery.candidates.find(x=>x.id===beforeRestart.id),beforeRestart,'cue-dirty-history');
 s=await command(b,s,{type:'redo'},'redo-after-restart');assert.equal(tick(s,second),4608);
 s=await save(b,s,'Two Cue timings');s=await build(b,s,'two-cues');
 const saved=s,bRoot=b.config.workRoot;await b.stop();
 const c=await launch('process-c',bRoot);const cView=await discovery(c,b);
 s=await restore(c,cView.diskRecovery.candidates.find(x=>x.id===saved.id),saved,'cue-saved');
 assert.equal(tick(s,stateId),3001);assert.equal(tick(s,second),4608);
 s=await command(c,s,{type:'undo'},'undo-saved-cue');assert.equal(tick(s,second),3840);
 s=await command(c,s,{type:'redo'},'redo-saved-cue');assert.equal(tick(s,second),4608);
 await c.stop();assert.equal(await tree(original),originalHash);
 const report={status:'passed',original_unchanged:true,explicit_policy_only:true,noncyclic_route:true,undo_redo_across_save_restart:true,two_fresh_process_restores:true,actual_runtime_outputs:true,independent_pcm_pending:true,initial,builds,checkpoints,events};
 await writeFile(path.join(root,'report.json'),JSON.stringify(report,null,2)+'\n');console.log('PASS: explicit exit Cue edit, source/history, Web/restart and real runtime outputs. Independent PCM oracle separately required.');
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),stack:error.stack,events,builds,checkpoints},null,2)+'\n');throw error;}finally{for(const child of children)if(child.exitCode===null&&child.signalCode===null)child.kill('SIGTERM');}
