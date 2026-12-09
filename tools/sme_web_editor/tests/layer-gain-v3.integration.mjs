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
assert.equal(process.argv.length,5,'Usage: node layer-gain-v3.integration.mjs FRESH_EVIDENCE_ROOT TOOL_PINS_JSON NATIVE_CREATED_V3_PROJECT');
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
assert.ok(pins.projectV3&&pins.runtimeV3,'Separate pinned V3 project/runtime roles required.');
const original=path.join(root,'original');await cp(path.resolve(process.argv[4]),original,{recursive:true,errorOnExist:true});
const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
async function tree(dir){const rows=[];async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const file=path.join(d,e.name);if(e.isDirectory())await walk(file);else {assert.ok(e.isFile(),'No symlinks in fixtures.');rows.push([path.relative(dir,file),hash(await readFile(file))]);}}}await walk(dir);return hash(JSON.stringify(rows.sort()));}
const originalHash=await tree(original),children=[],contexts=[],events=[],builds=[],checkpoints=[];
const delay=ms=>new Promise(resolve=>setTimeout(resolve,ms));
async function launch(name,recoverFrom){
 const config={workRoot:path.join(root,name),executables:pins,projects:[{id:'original',name:'V3 original',path:original}],...(recoverFrom?{recoverFrom}:{})};
 const filename=path.join(root,`${name}-config.json`);await writeFile(filename,JSON.stringify(config));
 const child=fork(path.join(here,'restart-child.mjs'),[filename],{stdio:['ignore','ignore','pipe','ipc']});children.push(child);let stderr='';child.stderr.on('data',bytes=>stderr+=bytes);
 const msg=await Promise.race([once(child,'message').then(([m])=>m),once(child,'exit').then(([code,signal])=>{throw Error(`server ${name} exited ${code}/${signal}: ${stderr}`);})]);
 const context={...msg,child,config,name,async stop(){const exited=once(child,'exit');child.send('stop');await exited;await writeFile(path.join(root,`${name}-stderr.log`),stderr);}};
 contexts.push(context);events.push({event:'launch',name,pid:msg.pid,tokenSha256:hash(msg.token)});return context;
}
async function api(c,url,body,status=body?202:200){const r=await fetch(c.origin+url,{method:body?'POST':'GET',headers:{'X-Bugu-Token':c.token,...(body?{Origin:c.origin,'Content-Type':'application/json'}:{})},...(body?{body:JSON.stringify(body)}:{})});const v=await r.json();assert.equal(r.status,status,JSON.stringify(v));return v;}
async function op(c,url,body,succeeds=true){const {operationId}=await api(c,url,body);const deadline=Date.now()+620000;while(Date.now()<deadline){const v=await api(c,`/api/operations/${operationId}`);if(v.status!=='running'){events.push({event:'operation',process:c.name,id:operationId,kind:v.kind,status:v.status,diagnostics:v.diagnostics});if(succeeds)assert.equal(v.status,'succeeded',JSON.stringify(v));return v;}await delay(100);}throw Error('Native bridge operation exceeded its execution deadline.');}
async function command(c,s,action,name){return (await op(c,`/api/sessions/${s.id}/commands`,{requestId:name,expectedRevision:s.revision,action})).session;}
function facts(s){const d=s.draft;return {source:d.draft_sha256,policy:d.policy_sha256,authority:d.authority_sha256,saved_revision:d.saved_revision,revision:d.document_revision,generation:d.generation,dirty:d.dirty,source_dirty:d.source_dirty,history_dirty:d.history_dirty,can_undo:d.can_undo,can_redo:d.can_redo,states:d.states,edges:d.edges,initial:d.initial_state,route:d.route,script:d.script_sha256,provenance:d.provenance_sha256,route_binding:d.route_binding_sha256,author_layout:d.author_layout};}
async function save(c,s,name){const result=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:`save-${name.replaceAll(' ','-')}`,expectedRevision:s.revision,name});assert.equal(result.publication.status,'observed');assert.equal(result.publication.registered,true);assert.equal(result.session.draft.dirty,false);assert.equal(result.session.draft.saved_revision,s.draft.document_revision);return result.session;}
async function build(c,s,name){
 const expectedRoute=path.join(root,`${name}-expected-route.json`);await writeFile(expectedRoute,JSON.stringify(s.draft.route.state_ids)+'\n');
 const result=await op(c,`/api/sessions/${s.id}/build`,{requestId:`build-${name}`,expectedRevision:s.revision},false);
 const dir=path.join(c.config.workRoot,'operations',result.id),evidence={name,status:result.status,operationId:result.id,project:path.join(dir,'input-project'),bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,wavSha256:null,sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,routeBindingSha256:s.draft.route_binding_sha256,independentPcmOracleRun:false,expectedStateTrackCounts:s.draft.states.map(state=>state.layers.length),expectedLayer:{id:s.draft.states[0].layers[0].id,sound:s.draft.states[0].layers[0].sound_id,gainDb:s.draft.states[0].layers[0].gain_db,segment:s.draft.states[0].segment_id}};
 builds.push(evidence);await writeFile(path.join(root,'builds-progress.json'),JSON.stringify(builds,null,2)+'\n');
 assert.equal(result.status,'succeeded',JSON.stringify(result));assert.ok(result.artifact);
 const audio=await fetch(c.origin+result.artifact.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(audio.status,200);const bytes=Buffer.from(await audio.arrayBuffer());assert.equal(hash(bytes),result.artifact.sha256);assert.equal(bytes.subarray(8,12).toString(),'WAVE');evidence.wavSha256=hash(bytes);
 await writeFile(path.join(root,'builds-progress.json'),JSON.stringify(builds,null,2)+'\n');return result.session;
}
async function discovery(c,prior){const view=await api(c,'/api/recovery');assert.equal(view.diskRecovery.status,'available');assert.equal((await readdir(path.join(c.config.workRoot,'operations'))).length,0);assert.notEqual(view.instanceId,prior.instanceId);events.push({event:'recovery-discovery',process:c.name,instanceId:view.instanceId,priorInstanceId:prior.instanceId,candidates:view.diskRecovery.candidates,operationDirectories:0});return view;}
async function restore(c,candidate,expected,label){const request={candidateId:candidate.id,requestId:`restore-${label}`};const result=await op(c,'/api/recovery/restore',request);assert.deepEqual(facts(result.session),facts(expected));checkpoints.push({label,process:c.name,pid:c.pid,priorSessionId:expected.id,sessionId:result.session.id,projectLocation:result.session.projectLocation,facts:facts(result.session)});await writeFile(path.join(root,'checkpoints.json'),JSON.stringify(checkpoints,null,2)+'\n');assert.equal(result.session.validation.status,'not_run');assert.equal(result.session.artifact,null);assert.equal(result.publication,undefined);const same=await api(c,'/api/recovery/restore',request);assert.equal(same.operationId,result.id);const dir=path.join(c.config.workRoot,'operations',result.id);assert.ok(!(await readdir(dir)).some(name=>name==='publication.json'||name==='render'||name==='bundle'));return result.session;}
function structural(s,type,fields){return {type,...fields,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};}
function layerFacts(s,id){const state=s.draft.states.find(x=>x.layers.some(l=>l.id===id));assert.ok(state);const layer=state.layers.find(l=>l.id===id);return {state:state.id,segment:state.segment_id,layer};}
async function reject(c,s,action,label,code){const before=facts(s);const result=await op(c,`/api/sessions/${s.id}/commands`,{requestId:label,expectedRevision:s.revision,action},false);assert.equal(result.status,'failed');assert.equal(result.diagnostics[0]?.code,code,JSON.stringify(result.diagnostics));assert.deepEqual(facts(result.session),before);return result.session;}
function gain(s,value){const state=s.draft.states[0],layer=state.layers[0];return structural(s,'set-layer-gain',{stateId:state.id,segmentId:state.segment_id,layerId:layer.id,expectedGainDb:layer.gain_db,gainDb:value});}
function shape(d){const states=structuredClone(d.states);delete states[0].layers[0].gain_db;return {states,edges:d.edges,initial:d.initial_state,route:d.route,script:d.script_sha256,layout:d.author_layout};}
try{
 const a=await launch('process-a');a.instanceId=(await api(a,'/api/recovery')).instanceId;
 let s=(await op(a,'/api/sessions',{projectId:'original',requestId:'open-gain'})).session;
 assert.deepEqual(s.draft.layer_gain_edit,{schema:'bugu.sme.layer-gain-edit/v1',min_db:-60,max_db:0,step_db:1});
 const initial=facts(s),initialShape=shape(s.draft),oldGain=s.draft.states[0].layers[0].gain_db;
 assert.notEqual(oldGain,-12);s=await build(a,s,'baseline');const oldAudio=s.artifact;
 const bound=gain(s,-12);s=await command(a,s,bound,'gain-minus12');
 assert.equal(s.draft.states[0].layers[0].gain_db,-12);assert.equal(s.draft.document_revision,initial.revision+1);assert.deepEqual(shape(s.draft),initialShape);assert.equal(s.artifact,null);
 assert.equal((await fetch(a.origin+oldAudio.url,{headers:{'X-Bugu-Token':a.token}})).status,409);
 const edited=s.draft.draft_sha256;
 s=await reject(a,s,{...gain(s,-18),expectedGainDb:oldGain},'reject-stale-gain','stale_layer_gain');
 s=await reject(a,s,{...gain(s,-18),segmentId:s.draft.states[1].segment_id},'reject-membership','stale_layer');
 s=await reject(a,s,{...gain(s,-18),expectedSourceSha256:initial.source},'reject-stale-source','stale_graph');
 s=await command(a,s,{type:'undo'},'undo-gain');assert.equal(s.draft.draft_sha256,initial.source);assert.equal(s.draft.can_redo,true);
 s=await save(a,s,'Gain redo retained');assert.equal(s.draft.can_redo,true);
 s=await command(a,s,{type:'redo'},'redo-gain-after-save');assert.equal(s.draft.draft_sha256,edited);
 s=await save(a,s,'Gain minus twelve');
 s=await command(a,s,gain(s,-18),'gain-before-restart');const successor=s.draft.draft_sha256;
 s=await command(a,s,{type:'undo'},'undo-before-restart');assert.equal(s.draft.draft_sha256,edited);assert.equal(s.draft.can_redo,true);
 const prior=s,aRoot=a.config.workRoot;await a.stop();
 const b=await launch('process-b',aRoot);b.instanceId=(await discovery(b,a)).instanceId;
 s=await restore(b,(await api(b,'/api/recovery')).diskRecovery.candidates.find(c=>c.id===prior.id),prior,'gain-dirty-redo');
 s=await command(b,s,{type:'redo'},'redo-gain-after-restart');assert.equal(s.draft.draft_sha256,successor);assert.equal(s.draft.states[0].layers[0].gain_db,-18);
 s=await command(b,s,gain(s,-60),'gain-lower-bound');assert.equal(s.draft.states[0].layers[0].gain_db,-60);
 s=await command(b,s,gain(s,0),'gain-upper-bound');assert.equal(s.draft.states[0].layers[0].gain_db,0);
 s=await command(b,s,gain(s,-12),'gain-final');assert.equal(s.draft.draft_sha256,edited);assert.deepEqual(shape(s.draft),initialShape);
 s=await save(b,s,'Gain final');s=await build(b,s,'minus12');assert.notEqual(builds[0].wavSha256,builds[1].wavSha256,'Gain must change actual offline WAV');
 const saved=s;await b.stop();
 const c=await launch('process-c',b.config.workRoot);const view=await discovery(c,b);
 s=await restore(c,view.diskRecovery.candidates.find(x=>x.id===saved.id),saved,'gain-saved');assert.equal(s.draft.states[0].layers[0].gain_db,-12);
 s=await command(c,s,{type:'undo'},'undo-saved-gain');assert.equal(s.draft.states[0].layers[0].gain_db,0);
 s=await command(c,s,{type:'redo'},'redo-saved-gain');assert.equal(s.draft.draft_sha256,edited);
 // The same authored layer stays editable after structural ownership changes.
 const movedLayer=s.draft.states[0].layers[0].id,donor=s.draft.states[0].id,oldSegment=s.draft.states[0].segment_id;
 s=await command(c,s,structural(s,'split-state',{stateId:donor,layerId:movedLayer,newStateId:'GainBranch',newEdgeId:'gain-branch-edge'}),'split-gain-track');
 let moved=layerFacts(s,movedLayer);assert.equal(moved.state,'GainBranch');assert.equal(moved.layer.gain_db,-12);
 s=await reject(c,s,structural(s,'set-layer-gain',{stateId:donor,segmentId:oldSegment,layerId:movedLayer,expectedGainDb:-12,gainDb:-18}),'reject-moved-gain-membership','stale_layer');
 s=await command(c,s,structural(s,'set-layer-gain',{stateId:moved.state,segmentId:moved.segment,layerId:movedLayer,expectedGainDb:-12,gainDb:-18}),'gain-split-track');
 s=await command(c,s,structural(s,'merge-state',{stateId:'GainBranch',expectedPredecessorId:donor,expectedEdgeId:'gain-branch-edge'}),'merge-gain-track');
 moved=layerFacts(s,movedLayer);assert.equal(moved.state,donor);assert.equal(moved.segment,oldSegment);assert.equal(moved.layer.gain_db,-18);
 s=await command(c,s,{type:'undo'},'undo-gain-merge');assert.equal(layerFacts(s,movedLayer).state,'GainBranch');
 s=await command(c,s,{type:'undo'},'undo-gain-in-split');assert.equal(layerFacts(s,movedLayer).layer.gain_db,-12);
 s=await command(c,s,{type:'undo'},'undo-gain-split');assert.equal(s.draft.draft_sha256,edited);assert.deepEqual(shape(s.draft),initialShape);
 await c.stop();assert.equal(await tree(original),originalHash);
 const report={status:'passed',original_unchanged:true,exact_track_gain_edit:true,gain_split_merge_history_verified:true,unrelated_graph_and_script_unchanged:true,stale_audio_rejected:true,stale_gain_source_and_membership_rejected:true,bounds_accepted:true,undo_redo_across_save_restart:true,two_fresh_process_restores:true,independentPcmOracleRun:false,initial,builds,checkpoints,events};
 await writeFile(path.join(root,'report.json'),JSON.stringify(report,null,2)+'\n');console.log('PASS: real native V3 track gain, history/save/restart and changed offline WAV. Independent oracle remains separate.');
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),stack:error.stack,events,builds,checkpoints},null,2)+'\n');throw error;}finally{
 const cleanup=[];
 for(const c of contexts)if(c.child.exitCode===null&&c.child.signalCode===null){
  let timer;try{await Promise.race([c.stop(),new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error('Graceful cleanup exceeded native deadline; owner preserved.')),620000);})]);cleanup.push({name:c.name,status:'stopped'});}catch(error){cleanup.push({name:c.name,status:'unconfirmed',error:String(error)});}finally{clearTimeout(timer);}
 }
 await writeFile(path.join(root,'cleanup.json'),JSON.stringify(cleanup,null,2)+'\n');
 if(cleanup.some(c=>c.status==='unconfirmed'))throw Error('Server cleanup was not confirmed; inspect cleanup.json before retrying.');
}
