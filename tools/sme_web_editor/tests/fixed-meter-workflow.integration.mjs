/** Real fixed-meter creation/authoring HTTP/native qualification with independent PCM oracle.
 * No DSP modification, browser/device/Live or overall native qualification is claimed. */
import assert from 'node:assert/strict';
import {fork,execFile} from 'node:child_process';
import {once} from 'node:events';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {fileURLToPath} from 'node:url';
import {scanTree} from '../safety.ts';
import {validateMediaCatalog} from '../web/media_catalog.ts';
assert.equal(process.argv.length,4,'Usage: fixed-meter-workflow.integration.mjs NEW_ROOT CONFIG_JSON');
const root=path.resolve(process.argv[2]);await fs.mkdir(root,{mode:0o700});
const config=JSON.parse(await fs.readFile(process.argv[3],'utf8')),pins=config.executables,fixtures={recipe:config.recipe};
const hash=b=>createHash('sha256').update(b).digest('hex'),delay=()=>new Promise(r=>setTimeout(r,20));
const secrets=[];
const scrub=v=>typeof v==='string'?secrets.reduce((t,key)=>t.replaceAll(key,'[redacted]'),v):Array.isArray(v)?v.map(scrub):v&&typeof v==='object'?Object.fromEntries(Object.entries(v).filter(([k])=>!/token|authorization|cookie|password|secret/i.test(k)).map(([k,x])=>[k,scrub(x)])):v;
const persist=(n,v)=>fs.writeFile(path.join(root,n),JSON.stringify(scrub(v),null,2)+'\n');
const identities={};for(const [role,pin] of Object.entries(pins)){assert.equal(hash(await fs.readFile(pin.path)),pin.sha256);identities[role]=pin;}
const contexts=[],events=[],catalogs=[],auditions=[],rejections=[];
const sourceFiles=['server.ts','contracts.ts','web/app.ts','fixed_meter.ts','graph_v3.ts','stem_upload.ts','graph_creation.ts','tests/fixed-meter-workflow.integration.mjs'];
const sourceRoot=fileURLToPath(new URL('../',import.meta.url));
const sourceHashes=async()=>Object.fromEntries(await Promise.all(sourceFiles.map(async p=>[p,hash(await fs.readFile(path.join(sourceRoot,p)))])));
const beforeSource=await sourceHashes();await persist('inputs.json',{pins:identities,fixtures,sourceHashes:beforeSource});
const childEntry=path.join(root,'owner.mjs');
await fs.writeFile(childEntry,`import cp from 'node:child_process';import {syncBuiltinESMExports} from 'node:module';import {readFile} from 'node:fs/promises';
const native=[],spawn=cp.spawn;cp.spawn=function(command,args,options){const p=spawn.call(this,command,args,options);p.once('spawn',()=>{native.push(p.pid);process.send({spawn:{pid:p.pid,command,args}});});p.once('close',(code,signal)=>process.send({close:{pid:p.pid,code,signal}}));return p;};syncBuiltinESMExports();
const {startServer}=await import(${JSON.stringify(new URL('../server.ts',import.meta.url).href)});const s=await startServer(JSON.parse(await readFile(process.argv[2],'utf8')));process.send({ready:{origin:s.origin,token:s.token,pid:process.pid}});
process.on('message',async m=>{if(m==='stop'){await s.close();const absent=pid=>{try{process.kill(pid,0);return false;}catch(e){return e.code==='ESRCH';}};process.send({stopped:native.map(pid=>({pid,processAbsent:absent(pid),groupAbsent:absent(-pid)}))});process.disconnect();}});`);
async function launch(name,projects=[],recoverFrom){
 const config={workRoot:path.join(root,name),executables:pins,projects,...(recoverFrom?{recoverFrom}:{})};const configFile=path.join(root,name+'.json');await fs.writeFile(configFile,JSON.stringify(config));
 const child=fork(childEntry,[configFile],{stdio:['ignore','pipe','pipe','ipc']});const messages=[],logs=[];child.stdout.on('data',b=>logs.push(b));child.stderr.on('data',b=>logs.push(b));
 let resolve,reject;const ready=new Promise((a,b)=>{resolve=a;reject=b;});child.on('message',m=>{if(m.ready)resolve(m.ready);else messages.push(m);});child.once('exit',code=>{if(code!==0){void fs.writeFile(path.join(root,name+'-startup.log'),scrub(Buffer.concat(logs).toString()));reject(Error('Owner failed '+code+': '+Buffer.concat(logs).toString()));}});
 const started=await ready;secrets.push(started.token);const c={...started,name,config,messages,closed:false,async stop(){if(c.closed)return;const exit=once(child,'exit');child.send('stop');const [code,signal]=await exit;assert.equal(code,0);assert.equal(signal,null);c.closed=true;await fs.writeFile(path.join(root,name+'.log'),scrub(Buffer.concat(logs).toString()));await persist(name+'-processes.json',messages);const stopped=messages.find(m=>m.stopped);assert.ok(stopped);assert.ok(stopped.stopped.every(p=>p.processAbsent&&p.groupAbsent));}};contexts.push(c);c.instanceId=(await api(c,'/api/recovery')).instanceId;return c;
}
async function api(c,url,body,status=body===undefined?200:202,headers={}){
 const r=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':c.token,...(body===undefined?{}:{Origin:c.origin,'Content-Type':'application/json'}),...headers},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(30000)});const v=await r.json();assert.equal(r.status,status,JSON.stringify(v));if(status>=400){assert.match(r.headers.get('content-type')||'',/^application\/json/);assert.equal(r.headers.get('x-bugu-source-sha256'),null);rejections.push({route:url,status,error:v.error?.code});}return v;
}
async function terminal(c,id){for(let i=0;i<3000;i++){const v=await api(c,'/api/operations/'+id);if(v.status!=='running'){assert.equal(v.status,'succeeded',JSON.stringify(v));events.push({owner:c.name,kind:v.kind,id:v.id});return v;}await delay();}throw Error('Timeout');}
async function op(c,url,body){const v=await api(c,url,body);return terminal(c,v.operationId);}
async function command(c,s,type,values={}){return (await op(c,`/api/sessions/${s.id}/commands`,{requestId:'command-'+events.length,expectedRevision:s.revision,action:{type,...values,...(!['undo','redo'].includes(type)?{expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}:{})}})).session;}


const expectedFacts={schema:'bugu.sme.fixed-meter/v1',bpm:120,bpm_unit:'quarter',sample_rate:48000,ppq:960,meter_numerator:6,meter_denominator:8,beat_groups:[3,3],bar_ticks:2880,loop_ticks:11520,bar_frames:72000,loop_frames:288000,fade_ticks:240,fade_frames:6000};
const recipe=JSON.parse(await fs.readFile(config.recipe,'utf8')),inputRoot=path.dirname(config.recipe),inputBefore=await scanTree(inputRoot,20*1024*1024),buffers=[],sourceRows=[];
assert.equal(recipe.scenes.length,4);
const scenes=[];
for(const scene of recipe.scenes){assert.equal(scene.stems.length,4);const stems=[];for(const stem of scene.stems){const bytes=await fs.readFile(path.join(inputRoot,stem.path));assert.equal(bytes.length,576044);assert.equal(bytes.readUInt32LE(24),48000);assert.equal(bytes.readUInt16LE(22),1);assert.equal(bytes.readUInt16LE(34),16);buffers.push(bytes);const row={name:stem.name,filename:path.basename(stem.path),bytes:bytes.length,sha256:hash(bytes),license:stem.license};stems.push(row);sourceRows.push(row);}scenes.push({name:scene.name,stems});}
const manifest={schema:'bugu.sme.stem-upload/fixed-meter-v1',profile:'graph-fixed-meter-v3',bpm:120,bpm_unit:'quarter',meter_numerator:6,meter_denominator:8,beat_groups:[3,3],scenes};
function packageBytes(m){const json=Buffer.from(JSON.stringify(m)),header=Buffer.alloc(12);header.write('BUGUSTM1');header.writeUInt32LE(json.length,8);return Buffer.concat([header,json,...buffers]);}
const expectedRoute=[...scenes.map(x=>x.name),...scenes.map(x=>x.name),scenes[0].name],expectedLayer='layer-0-'+scenes[0].stems[0].name;
const upload=packageBytes(manifest);await persist('intentions.json',{fixedMeter:expectedFacts,expectedRoute,expectedLayer,expectedGains:[-6,-12],sources:sourceRows,uploadSha256:hash(upload),manifest,oracleExpectedFixedMeter:true});
async function uploadTo(c,bytes,id,status=202){const response=await fetch(c.origin+'/api/projects/from-stems',{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/octet-stream','X-Bugu-Request-Id':id,'X-Bugu-Import-Name':'Fixed meter test','X-Bugu-Archive-Sha256':hash(bytes),'X-Bugu-Archive-Bytes':String(bytes.length),'X-Bugu-Instance-Id':c.instanceId},body:bytes,signal:AbortSignal.timeout(30000)});const value=await response.json();assert.equal(response.status,status,JSON.stringify(value));return value;}
function check(s){assert.deepEqual(s.draft.fixed_meter,expectedFacts);assert.deepEqual(s.draft.fixed_meter_edit,{schema:'bugu.sme.fixed-meter-edit/v1'});for(const field of ['constant_tempo','cue_timing','constant_tempo_checkpoint','constant_tempo_media_update','constant_tempo_stinger_edit'])assert.equal(s.draft[field],undefined,field);}
const builds=[];let summary={status:'running',limits:['New fixed6/8 quarter120 profile only','No performance/device/Live/browser qualification']};
try{
 assert.equal(hash(await fs.readFile(config.oracle.path)),config.oracle.sha256);
 let c=await launch('owner'),s;
 const accepted=await uploadTo(c,upload,'create-meter');const created=await terminal(c,accepted.operationId);s=created.session;check(s);assert.equal(created.publication.registered,true);
 const bad=structuredClone(manifest);bad.beat_groups=[2,2,2];const beforeBad=structuredClone(s),nativeBeforeBad=c.messages.filter(x=>x.spawn).length,badAccepted=await uploadTo(c,packageBytes(bad),'reject-groups');
 let rejected;for(let i=0;i<3000;i++){rejected=await api(c,'/api/operations/'+badAccepted.operationId);if(rejected.status!=='running')break;await delay();}assert.equal(rejected.status,'failed');assert.ok(JSON.stringify(rejected).includes('invalid_stem_upload'));await persist('wrong-group-rejection.json',rejected);assert.deepEqual(await api(c,'/api/sessions/'+s.id),beforeBad);assert.equal(c.messages.filter(x=>x.spawn).length,nativeBeforeBad);
 async function edit(type,values={}){s=await command(c,s,type,values);check(s);return s;}
 const initial=s.draft.initial_state;assert.equal(initial,scenes[0].name);assert.deepEqual(s.draft.route.state_ids,expectedRoute);let a=s.draft.states[0],b=s.draft.states[1],layer=a.layers[0];assert.equal(layer.id,expectedLayer);
 await edit('set-layer-gain',{stateId:a.id,segmentId:a.segment_id,layerId:layer.id,expectedGainDb:layer.gain_db,gainDb:-6});
 const changed=s.draft.draft_sha256;await edit('undo');await edit('redo');assert.equal(s.draft.draft_sha256,changed);
 await edit('set-node-position',{stateId:a.id,x:123,y:234});
 await edit('set-initial-state',{expectedInitialStateId:initial,initialStateId:b.id});assert.equal(s.draft.initial_state,b.id);
 await edit('set-initial-state',{expectedInitialStateId:b.id,initialStateId:initial});
 // Exercise real structural transactions while returning to an independently known graph.
 a=s.draft.states[0];b=s.draft.states[1];const removed=a.layers.at(-1);
 await edit('remove-layer',{stateId:a.id,segmentId:a.segment_id,layerId:removed.id,expectedSoundId:removed.sound_id,expectedGainDb:removed.gain_db,expectedLayerCount:4});
 await edit('add-layer',{stateId:a.id,segmentId:a.segment_id,layerId:removed.id,soundId:removed.sound_id,expectedLayerCount:3});
 a=s.draft.states[0];b=s.draft.states[1];const la=a.layers[0],lb=b.layers[0];
 await edit('swap-layer-sounds',{stateAId:a.id,segmentAId:a.segment_id,layerAId:la.id,expectedSoundAId:la.sound_id,stateBId:b.id,segmentBId:b.segment_id,layerBId:lb.id,expectedSoundBId:lb.sound_id});
 await edit('undo');
 await edit('split-state',{stateId:a.id,layerId:a.layers.at(-1).id,newStateId:'meter-branch',newEdgeId:'meter-edge'});assert.equal(s.draft.states.length,5);
 await edit('merge-state',{stateId:'meter-branch',expectedPredecessorId:a.id,expectedEdgeId:'meter-edge'});assert.equal(s.draft.states.length,4);
 const saved=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:'save-meter',expectedRevision:s.revision,name:'Meter edited'});s=saved.session;check(s);const savedPath=path.join(c.config.workRoot,'operations',saved.id,'saved-project');
 const savedHash=s.draft.draft_sha256;s=(await op(c,'/api/sessions',{projectId:s.projectId,requestId:'reopen-meter'})).session;check(s);assert.equal(s.draft.draft_sha256,savedHash);
 const rejectionSnapshot=structuredClone(s),rejectionNative=c.messages.filter(x=>x.spawn).length;
 await api(c,`/api/sessions/${s.id}/commands`,{requestId:'invalid-meter-revision',expectedRevision:0,action:{type:'undo'}},400);
 await api(c,`/api/sessions/${s.id}/commands`,{requestId:'mismatched-meter-command',expectedRevision:s.revision+1,action:{type:'undo'}},409);
 await api(c,`/api/sessions/${s.id}/build`,{requestId:'reject-custom-route',expectedRevision:s.revision,route:{stateIds:expectedRoute.slice(0,3),expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}},409);
 assert.deepEqual(await api(c,'/api/sessions/'+s.id),rejectionSnapshot);assert.equal(c.messages.filter(x=>x.spawn).length,rejectionNative);await persist('api-rejections.json',rejections);
 for(const edited of [false,true]){
  if(edited){const st=s.draft.states[0],ly=st.layers[0];await edit('set-layer-gain',{stateId:st.id,segmentId:st.segment_id,layerId:ly.id,expectedGainDb:ly.gain_db,gainDb:-12});const savedAgain=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:'save-gain-12',expectedRevision:s.revision,name:'Meter gain12'});s=savedAgain.session;check(s);}
  const label=edited?'gain12':'gain6',route=expectedRoute;assert.deepEqual(s.draft.route.state_ids,expectedRoute);assert.equal(s.draft.states[0].layers.find(x=>x.id===expectedLayer).gain_db,edited?-12:-6);
  const body={requestId:'build-'+label,expectedRevision:s.revision};
  const built=await op(c,`/api/sessions/${s.id}/build`,body);s=built.session;check(s);assert.ok(built.artifact);
  const dir=path.join(c.config.workRoot,'operations',built.id),routePath=path.join(root,label+'-route.json');await fs.writeFile(routePath,JSON.stringify(route));
  const args=['--bundle',path.join(dir,'bundle'),'--project',path.join(dir,'input-project'),'--output-dir',path.join(dir,'render'),'--report',path.join(root,label+'-oracle.json'),'--expected-route',routePath,'--expected-state-track-counts','4,4,4,4','--expected-layer',expectedLayer,'--expected-gain-db',String(edited?-12:-6),...(config.oracleFixedMeterArgs??['--expected-meter','6/8'])];
  const run=await new Promise(resolve=>execFile(config.oracle.path,args,{timeout:120000,maxBuffer:1048576},(error,stdout,stderr)=>resolve({error,stdout,stderr})));
  await fs.writeFile(path.join(root,label+'-oracle.stdout.log'),run.stdout);await fs.writeFile(path.join(root,label+'-oracle.stderr.log'),run.stderr);assert.equal(run.error,null,run.stderr);
  const oracle=JSON.parse(await fs.readFile(path.join(root,label+'-oracle.json'),'utf8'));assert.equal(oracle.result,'passed');assert.equal(oracle.expected_layer_gain_verified,true);
  const response=await fetch(c.origin+built.artifact.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(response.status,200);assert.equal(hash(Buffer.from(await response.arrayBuffer())),built.artifact.sha256);
  builds.push({label,route,args,artifact:built.artifact,oracle});await persist('builds.json',builds);
 }
 await c.stop();c=await launch('restarted',[{id:'saved',name:'Saved fixed meter',path:savedPath}]);s=(await op(c,'/api/sessions',{projectId:'saved',requestId:'fresh-open'})).session;check(s);assert.equal(s.draft.draft_sha256,savedHash);
 assert.deepEqual(await scanTree(inputRoot,20*1024*1024),inputBefore);assert.deepEqual(await sourceHashes(),beforeSource);
 summary={...summary,status:'passed',createdFromSixteenWavs:true,wrongGroupingRejected:true,ordinaryEditing:true,undoRedoSaveReopen:true,freshProcessReopen:true,builds:2,independentPcmOracles:2,originalUnchanged:true};
}catch(error){summary={...summary,status:'failed',error:String(error),stack:error.stack};throw error;}
finally{for(const c of contexts)await c.stop();summary.nativeCalls=contexts.map(c=>({owner:c.name,spawn:c.messages.filter(m=>m.spawn).length,close:c.messages.filter(m=>m.close).length,closed:c.closed,shutdown:c.messages.find(m=>m.stopped)?.stopped}));for(const row of summary.nativeCalls)assert.equal(row.spawn,row.close);await persist('summary.json',summary);await persist('events.json',events);await persist('source-after.json',await sourceHashes());}
console.log(JSON.stringify(summary));
