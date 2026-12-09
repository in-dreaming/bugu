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
assert.equal(process.argv.length,5,'Usage: node canvas-layout-v3.integration.mjs FRESH_EVIDENCE_ROOT TOOL_PINS_JSON NATIVE_CREATED_V3_PROJECT');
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
function facts(s){const d=s.draft;return {source:d.draft_sha256,policy:d.policy_sha256,authority:d.authority_sha256,saved_revision:d.saved_revision,revision:d.document_revision,generation:d.generation,dirty:d.dirty,source_dirty:d.source_dirty,history_dirty:d.history_dirty,can_undo:d.can_undo,can_redo:d.can_redo,states:d.states,edges:d.edges,initial:d.initial_state,route:d.route,script:d.script_sha256,provenance:d.provenance_sha256,route_binding:d.route_binding_sha256,author_layout:d.author_layout};}
async function save(c,s,name){const result=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:`save-${name.replaceAll(' ','-')}`,expectedRevision:s.revision,name});assert.equal(result.publication.status,'observed');assert.equal(result.publication.registered,true);assert.equal(result.session.draft.dirty,false);assert.equal(result.session.draft.saved_revision,s.draft.document_revision);return result.session;}
async function build(c,s,name){
 const expectedRoute=path.join(root,`${name}-expected-route.json`);await writeFile(expectedRoute,JSON.stringify(s.draft.route.state_ids)+'\n');
 const result=await op(c,`/api/sessions/${s.id}/build`,{requestId:`build-${name}`,expectedRevision:s.revision},false);
 const dir=path.join(c.config.workRoot,'operations',result.id),evidence={name,status:result.status,operationId:result.id,project:path.join(dir,'input-project'),bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,wavSha256:null,sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,routeBindingSha256:s.draft.route_binding_sha256,independentPcmOracleRun:false,expectedStateTrackCounts:s.draft.states.map(state=>state.layers.length),expectedLayer:{id:'reintroduced-harmony',sound:'sound-0-dawn-harmony',gainDb:-18,segment:s.draft.states.find(state=>state.layers.some(layer=>layer.id==='reintroduced-harmony')).segment_id}};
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
try{
 const a=await launch('process-a');a.instanceId=(await api(a,'/api/recovery')).instanceId;
 let s=(await op(a,'/api/sessions',{projectId:'original',requestId:'open-canvas'})).session;
 assert.deepEqual(s.draft.author_layout,{schema:'bugu.sme.canvas-layout/v1',positions:[]});
 const initial=facts(s);s=await build(a,s,'baseline');
 const semantics=d=>({states:d.states,edges:d.edges,route:d.route,initial:d.initial_state,script:d.script_sha256});
 const originalSemantics=semantics(s.draft);
 s=await command(a,s,structural(s,'set-node-position',{stateId:'dawn',x:80,y:120}),'place-dawn');
 assert.deepEqual(semantics(s.draft),originalSemantics);
 assert.deepEqual(s.draft.author_layout.positions,[{state:'dawn',x:80,y:120}]);
 assert.notEqual(s.draft.draft_sha256,initial.source);assert.notEqual(s.draft.provenance_sha256,initial.provenance);
 const placed=s.draft.draft_sha256;
 s=await command(a,s,{type:'undo'},'undo-position');assert.equal(s.draft.draft_sha256,initial.source);assert.deepEqual(s.draft.author_layout.positions,[]);
 s=await command(a,s,{type:'redo'},'redo-position');assert.equal(s.draft.draft_sha256,placed);
 s=await save(a,s,'Canvas positioned');s=await build(a,s,'positioned');
 for(const file of ['bank.smebank','scene-script.json'])assert.deepEqual(await readFile(path.join(builds[0].bundle,file)),await readFile(path.join(builds[1].bundle,file)),`${file} must not change for layout-only edits`);
 assert.equal(builds[0].wavSha256,builds[1].wavSha256,'Actual runtime WAV unchanged by layout');
 s=await command(a,s,structural(s,'set-node-position',{stateId:'pursuit',x:440,y:220}),'place-pursuit');
 const twoPositions=s.draft.author_layout;
 s=await command(a,s,{type:'undo'},'undo-before-restart');assert.equal(s.draft.can_redo,true);
 const beforeRestart=s,aRoot=a.config.workRoot;await a.stop();
 const b=await launch('process-b',aRoot);b.instanceId=(await discovery(b,a)).instanceId;
 s=await restore(b,(await api(b,'/api/recovery')).diskRecovery.candidates.find(c=>c.id===beforeRestart.id),beforeRestart,'canvas-dirty-redo');
 s=await command(b,s,{type:'redo'},'redo-position-after-restart');assert.deepEqual(s.draft.author_layout,twoPositions);
 s=await save(b,s,'Canvas two positions');
 s=await command(b,s,structural(s,'split-state',{stateId:'dawn',layerId:'reintroduced-harmony',newStateId:'canvas-new',newEdgeId:'canvas-new-edge'}),'split-on-positioned-source');
 s=await command(b,s,structural(s,'set-node-position',{stateId:'canvas-new',x:680,y:400}),'place-new-state');
 const threePositions=s.draft.author_layout;
 s=await command(b,s,structural(s,'merge-state',{stateId:'canvas-new',expectedPredecessorId:'dawn',expectedEdgeId:'canvas-new-edge'}),'merge-positioned-state');
 assert.ok(!s.draft.author_layout.positions.some(p=>p.state==='canvas-new'));
 s=await command(b,s,{type:'undo'},'restore-positioned-state');assert.deepEqual(s.draft.author_layout,threePositions);
 s=await command(b,s,{type:'redo'},'redo-positioned-merge');assert.ok(!s.draft.states.some(p=>p.id==='canvas-new'));
 s=await command(b,s,{type:'undo'},'undo-merge-for-save');s=await save(b,s,'Canvas five states');
 const saved=s,bRoot=b.config.workRoot;await b.stop();
 const c=await launch('process-c',bRoot);const view=await discovery(c,b);
 s=await restore(c,view.diskRecovery.candidates.find(x=>x.id===saved.id),saved,'canvas-saved');assert.deepEqual(s.draft.author_layout,threePositions);
 s=await command(c,s,{type:'redo'},'redo-merge-after-saved-restart');assert.ok(!s.draft.states.some(p=>p.id==='canvas-new'));
 s=await command(c,s,{type:'undo'},'undo-merge-after-saved-restart');assert.deepEqual(s.draft.author_layout,threePositions);
 s=await command(c,s,structural(s,'add-edge',{edgeId:'canvas-next-edge',fromId:'canvas-new',toId:'pursuit'}),'connect-positioned-state-to-route');
 s=await command(c,s,structural(s,'remove-edge',{edgeId:'edge-0-dawn',expectedFrom:'dawn',expectedTo:'pursuit'}),'route-through-positioned-state');
 s=await command(c,s,structural(s,'remove-edge',{edgeId:'edge-3-aftermath',expectedFrom:'aftermath',expectedTo:'dawn'}),'make-positioned-route-noncyclic');
 assert.deepEqual(s.draft.route.state_ids,['dawn','canvas-new','pursuit','siege','aftermath']);
 s=await save(c,s,'Canvas five state route');s=await build(c,s,'five-states');
 await c.stop();assert.equal(await tree(original),originalHash);
 const report={status:'passed',original_unchanged:true,layout_is_author_metadata:true,bank_script_wav_byte_identical:true,undo_redo_across_save_restart:true,two_fresh_process_restores:true,split_merge_layout_retained:true,new_state_actual_runtime:true,initial,builds,checkpoints,events};
 await writeFile(path.join(root,'report.json'),JSON.stringify(report,null,2)+'\n');console.log('PASS: native author layout, source/history, Web/restart, unchanged bank/script/runtime PCM.');
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),stack:error.stack,events,builds,checkpoints},null,2)+'\n');throw error;}finally{for(const child of children)if(child.exitCode===null&&child.signalCode===null)child.kill('SIGTERM');}
