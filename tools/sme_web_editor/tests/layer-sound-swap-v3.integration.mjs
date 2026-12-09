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
assert.equal(process.argv.length,5,'Usage: node layer-sound-swap-v3.integration.mjs FRESH_EVIDENCE_ROOT TOOL_PINS_JSON NATIVE_CREATED_V3_PROJECT');
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
assert.ok(pins.projectV3&&pins.runtimeV3,'Separate pinned V3 project/runtime roles required.');
const original=path.join(root,'original');await cp(path.resolve(process.argv[4]),original,{recursive:true,errorOnExist:true});
const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
async function tree(dir){const rows=[];async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const file=path.join(d,e.name);if(e.isDirectory())await walk(file);else {assert.ok(e.isFile(),'No symlinks in fixtures.');rows.push([path.relative(dir,file),hash(await readFile(file))]);}}}await walk(dir);return hash(JSON.stringify(rows.sort()));}
const originalHash=await tree(original),children=[],contexts=[],events=[],builds=[],checkpoints=[];
let swappedLayerIds=[];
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
 const dir=path.join(c.config.workRoot,'operations',result.id),evidence={name,status:result.status,operationId:result.id,project:path.join(dir,'input-project'),bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,wavSha256:null,sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,routeBindingSha256:s.draft.route_binding_sha256,independentPcmOracleRun:false,expectedStateTrackCounts:s.draft.states.map(state=>state.layers.length),expectedLayers:swappedLayerIds.map(id=>{const f=layerFacts(s,id);return {id,sound:f.layer.sound_id,gainDb:f.layer.gain_db,segment:f.segment};})};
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
function swap(s,a=swappedLayerIds[0],b=swappedLayerIds[1]){const x=layerFacts(s,a),y=layerFacts(s,b);return structural(s,'swap-layer-sounds',{stateAId:x.state,segmentAId:x.segment,layerAId:a,expectedSoundAId:x.layer.sound_id,stateBId:y.state,segmentBId:y.segment,layerBId:b,expectedSoundBId:y.layer.sound_id});}
function shape(d){const states=structuredClone(d.states);for(const state of states)for(const layer of state.layers)if(swappedLayerIds.includes(layer.id)){delete layer.sound_id;delete layer.sound_name;delete layer.path;}return {states,edges:d.edges,initial:d.initial_state,route:d.route,script:d.script_sha256,layout:d.author_layout,cue_timing:d.cue_timing};}
function swapped(s,sounds){assert.equal(layerFacts(s,swappedLayerIds[0]).layer.sound_id,sounds[1]);assert.equal(layerFacts(s,swappedLayerIds[1]).layer.sound_id,sounds[0]);}
try{
 const a=await launch('process-a');a.instanceId=(await api(a,'/api/recovery')).instanceId;
 let s=(await op(a,'/api/sessions',{projectId:'original',requestId:'open-sound-swap'})).session;
 assert.deepEqual(s.draft.layer_sound_swap,{schema:'bugu.sme.layer-sound-swap/v1',different_states:true});
 swappedLayerIds=[s.draft.states[0].layers[0].id,s.draft.states[1].layers[0].id];
 // Unequal track gains prove that gain belongs to the track, not its current source.
 s=await command(a,s,gain(s,-12),'gain-before-swap');s=await save(a,s,'Swap baseline gain');
 const initial=facts(s),initialShape=shape(s.draft),sounds=swappedLayerIds.map(id=>layerFacts(s,id).layer.sound_id);
 s=await build(a,s,'baseline');const oldAudio=s.artifact;
 const bound=swap(s);s=await command(a,s,bound,'swap-source-pair');swapped(s,sounds);
 assert.equal(s.draft.document_revision,initial.revision+1);assert.deepEqual(shape(s.draft),initialShape);assert.equal(s.artifact,null);
 assert.equal((await fetch(a.origin+oldAudio.url,{headers:{'X-Bugu-Token':a.token}})).status,409);
 const edited=s.draft.draft_sha256;
 s=await reject(a,s,{...swap(s),expectedSoundAId:s.draft.states[2].layers[0].sound_id},'reject-stale-sound-a','stale_layer_sound');
 s=await reject(a,s,{...swap(s),expectedSoundBId:s.draft.states[2].layers[0].sound_id},'reject-stale-sound-b','stale_layer_sound');
 s=await reject(a,s,{...swap(s),segmentAId:s.draft.states[2].segment_id},'reject-membership-a','stale_layer');
 s=await reject(a,s,{...swap(s),segmentBId:s.draft.states[2].segment_id},'reject-membership-b','stale_layer');
 s=await reject(a,s,{...swap(s),expectedSourceSha256:initial.source},'reject-stale-source','stale_graph');
 s=await command(a,s,{type:'undo'},'undo-swap');assert.equal(s.draft.draft_sha256,initial.source);assert.equal(s.draft.can_redo,true);
 s=await save(a,s,'Swap redo retained');assert.equal(s.draft.can_redo,true);
 s=await command(a,s,{type:'redo'},'redo-swap-after-save');assert.equal(s.draft.draft_sha256,edited);
 s=await save(a,s,'Sources swapped');
 s=await command(a,s,swap(s),'reverse-swap-before-restart');assert.equal(s.draft.draft_sha256,initial.source);
 s=await command(a,s,{type:'undo'},'undo-reverse-before-restart');assert.equal(s.draft.draft_sha256,edited);assert.equal(s.draft.can_redo,true);
 const prior=s,aRoot=a.config.workRoot;await a.stop();
 const b=await launch('process-b',aRoot);b.instanceId=(await discovery(b,a)).instanceId;
 s=await restore(b,(await api(b,'/api/recovery')).diskRecovery.candidates.find(c=>c.id===prior.id),prior,'swap-dirty-redo');
 s=await command(b,s,{type:'redo'},'redo-reverse-after-restart');assert.equal(s.draft.draft_sha256,initial.source);
 s=await command(b,s,{type:'undo'},'undo-reverse-after-restart');assert.equal(s.draft.draft_sha256,edited);swapped(s,sounds);assert.deepEqual(shape(s.draft),initialShape);
 s=await save(b,s,'Swap final');s=await build(b,s,'swapped');assert.notEqual(builds[0].wavSha256,builds[1].wavSha256,'This cross-state source swap must change the actual offline WAV');
 const saved=s;await b.stop();
 const c=await launch('process-c',b.config.workRoot);const view=await discovery(c,b);
 s=await restore(c,view.diskRecovery.candidates.find(x=>x.id===saved.id),saved,'swap-saved');swapped(s,sounds);
 s=await command(c,s,{type:'redo'},'redo-saved-reverse');assert.equal(s.draft.draft_sha256,initial.source);
 s=await command(c,s,{type:'undo'},'undo-saved-reverse');assert.equal(s.draft.draft_sha256,edited);
 const donor=layerFacts(s,swappedLayerIds[0]).state,oldSegment=layerFacts(s,swappedLayerIds[0]).segment;
 s=await command(c,s,structural(s,'split-state',{stateId:donor,layerId:swappedLayerIds[0],newStateId:'SwapBranch',newEdgeId:'swap-branch-edge'}),'split-swapped-track');
 assert.equal(layerFacts(s,swappedLayerIds[0]).state,'SwapBranch');swapped(s,sounds);
 s=await reject(c,s,{...swap(s),stateAId:donor,segmentAId:oldSegment},'reject-moved-membership','stale_layer');
 s=await command(c,s,swap(s),'swap-split-track');assert.equal(layerFacts(s,swappedLayerIds[0]).layer.sound_id,sounds[0]);
 s=await command(c,s,structural(s,'merge-state',{stateId:'SwapBranch',expectedPredecessorId:donor,expectedEdgeId:'swap-branch-edge'}),'merge-swapped-track');
 assert.equal(layerFacts(s,swappedLayerIds[0]).state,donor);assert.equal(layerFacts(s,swappedLayerIds[0]).layer.sound_id,sounds[0]);
 s=await command(c,s,{type:'undo'},'undo-swap-merge');assert.equal(layerFacts(s,swappedLayerIds[0]).state,'SwapBranch');
 s=await command(c,s,{type:'undo'},'undo-swap-in-split');swapped(s,sounds);
 s=await command(c,s,{type:'undo'},'undo-swap-split');assert.equal(s.draft.draft_sha256,edited);assert.deepEqual(shape(s.draft),initialShape);
 await c.stop();assert.equal(await tree(original),originalHash);
 const report={status:'passed',original_unchanged:true,exact_paired_source_swap:true,gains_membership_graph_cues_unchanged:true,swap_split_merge_history_verified:true,stale_audio_rejected:true,both_stale_sounds_and_memberships_rejected:true,undo_redo_across_save_restart:true,two_fresh_process_restores:true,independentPcmOracleRun:false,swappedLayerIds,initial,builds,checkpoints,events};
 await writeFile(path.join(root,'report.json'),JSON.stringify(report,null,2)+'\n');console.log('PASS: real native V3 paired sound swap, gain preservation, structural history, save/restart and changed offline WAV. Independent oracle remains separate.');
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),stack:error.stack,events,builds,checkpoints},null,2)+'\n');throw error;}finally{
 const cleanup=[];
 for(const c of contexts)if(c.child.exitCode===null&&c.child.signalCode===null){
  let timer;try{await Promise.race([c.stop(),new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error('Graceful cleanup exceeded native deadline; owner preserved.')),620000);})]);cleanup.push({name:c.name,status:'stopped'});}catch(error){cleanup.push({name:c.name,status:'unconfirmed',error:String(error)});}finally{clearTimeout(timer);}
 }
 await writeFile(path.join(root,'cleanup.json'),JSON.stringify(cleanup,null,2)+'\n');
 if(cleanup.some(c=>c.status==='unconfirmed'))throw Error('Server cleanup was not confirmed; inspect cleanup.json before retrying.');
}
