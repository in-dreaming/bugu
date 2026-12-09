/** Real pinned-tool HTTP qualification. node THIS CONFIG_JSON FRESH_ROOT
 * No automatic retry, fake native output, browser, or physical-audio claims.
 * Each server runs in a distinct child process, including explicit recovery.
 */
import assert from 'node:assert/strict';
import {fork,execFile} from 'node:child_process';
import {readFile,writeFile,mkdir,cp,readdir} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash,randomUUID} from 'node:crypto';
const hash=b=>createHash('sha256').update(b).digest('hex');
const self=fileURLToPath(import.meta.url);
if(process.argv[2]==='--owner'){
 const {startServer}=await import('../server.ts');
 const c=await startServer(JSON.parse(await readFile(process.argv[3],'utf8')));
 process.send({origin:c.origin,token:c.token,pid:process.pid});
 process.on('message',async m=>{if(m==='stop'){await c.close();process.disconnect();}});
}else{
 assert.equal(process.argv.length,4,'CONFIG_JSON FRESH_ROOT');
 const config=JSON.parse(await readFile(process.argv[2],'utf8')),root=path.resolve(process.argv[3]);
 await mkdir(root,{mode:0o700});
 const persist=(n,v)=>writeFile(path.join(root,n),JSON.stringify(v,null,2)+'\n');
 const report=[],events=[],contexts=[];
 const previousAuthor=config.previousAuthorPath??path.resolve(path.dirname(process.argv[2]),'../evidence-arrangement/previous-tools/sme-author-constant-tempo-stinger-project-v1');
 async function oldRead(project,label,expectSuccess){const result=await new Promise(resolve=>execFile(previousAuthor,['--operation','read','--project',project],{timeout:120000,maxBuffer:1024*1024},(error,stdout,stderr)=>resolve({error,stdout,stderr})));await writeFile(path.join(root,label+'.stdout.log'),result.stdout);await writeFile(path.join(root,label+'.stderr.log'),result.stderr);if(expectSuccess){assert.equal(result.error,null,result.stderr);const d=JSON.parse(result.stdout);assert.equal(d.constant_tempo_stinger_arrangement,undefined);return d;}assert.ok(result.error,'Old author must reject new arrangement history');assert.equal(result.error.code,1);assert.equal(result.stdout,'');assert.match(result.stderr,/UnsupportedConstantTempoStingerOperation/);}
 async function tree(dir){const rows=[];async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const f=path.join(d,e.name);assert.ok(e.isFile()||e.isDirectory(),'No symlinks/special files');if(e.isDirectory())await walk(f);else rows.push([path.relative(dir,f),hash(await readFile(f))]);}}await walk(dir);return rows.sort((a,b)=>a[0].localeCompare(b[0]));}
 async function launch(name,extra){const file=path.join(root,name+'.config.json');await writeFile(file,JSON.stringify({workRoot:path.join(root,name),executables:config.executables,...extra}));const child=fork(self,['--owner',file],{stdio:['ignore','inherit','inherit','ipc']});const c=await new Promise((resolve,reject)=>{const t=setTimeout(()=>reject(Error('owner startup timeout')),30000);child.once('error',reject);child.once('exit',code=>reject(Error('owner exited '+code)));child.once('message',m=>{clearTimeout(t);resolve({...m,child});});});contexts.push(c);events.push({event:'launch',name,pid:c.pid});return c;}
 async function stop(c){if(c.stopped)return;await new Promise((resolve,reject)=>{const t=setTimeout(()=>reject(Error('owner stop timeout')),30000);c.child.once('exit',code=>{clearTimeout(t);code===0?resolve():reject(Error('owner exit '+code));});c.child.send('stop');});c.stopped=true;}
 const headers=c=>({'X-Bugu-Token':c.token,Origin:c.origin});
 async function api(c,p,b){const r=await fetch(c.origin+p,{method:b?'POST':'GET',headers:{...headers(c),...(b?{'Content-Type':'application/json'}:{})},...(b?{body:JSON.stringify(b)}:{})});const v=await r.json();assert.ok(r.ok,`${p}: ${JSON.stringify(v)}`);return v;}
 async function terminal(c,id){for(let i=0;i<1200;i++){const op=await api(c,'/api/operations/'+id);if(op.status!=='running'){await persist('op-'+id+'.json',op);assert.equal(op.status,'succeeded',JSON.stringify(op));return op;}await new Promise(r=>setTimeout(r,100));}throw Error('operation timeout');}
 const operation=async(c,p,b)=>terminal(c,(await api(c,p,{requestId:randomUUID(),...b})).operationId);
 async function download(c,v,name){const r=await fetch(c.origin+v.url,{headers:headers(c)});assert.equal(r.status,200);const b=Buffer.from(await r.arrayBuffer());assert.equal(hash(b),v.sha256);await writeFile(path.join(root,name),b);return b;}
 try{
  await persist('pins.json',config.executables);await persist('previous-author.json',{path:previousAuthor,sha256:hash(await readFile(previousAuthor))});await writeFile(path.join(root,'frozen-harness.mjs'),await readFile(self));
  for(const [role,pin]of Object.entries(config.executables))assert.equal(hash(await readFile(pin.path)),pin.sha256,role);
  for(const [index,p]of config.projects.entries()){
   assert.ok([128,150].includes(p.bpm));const fixture=path.join(root,'fixture-'+index);await cp(p.path,fixture,{recursive:true,errorOnExist:true,force:false});const original=await tree(fixture);
   const workRoot=path.join(root,'owner-'+index),c=await launch('owner-'+index,{projects:[{id:'source',name:'Original',path:fixture}]});
   let s=(await operation(c,'/api/sessions',{projectId:'source'})).session;const before=s.draft,instanceId=(await api(c,'/api/recovery')).instanceId,wav=await readFile(config.wav);
   const manifest={schema:'bugu.sme.constant-tempo-stinger-attach-upload/v1',requestId:randomUUID(),instanceId,name:'Arranging '+p.bpm,expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,stingerId:'ffffffffffffffff',sync:'next_bar',acknowledged:true,license:'user-declared',filename:'stinger.wav',inputBytes:wav.length,inputSha256:hash(wav)};
   const r=await fetch(c.origin+`/api/sessions/${s.id}/stinger-attach`,{method:'POST',headers:{...headers(c),'Content-Type':'application/octet-stream','Content-Length':String(wav.length),'X-Bugu-Stinger-Attach':encodeURIComponent(JSON.stringify(manifest))},body:wav});assert.equal(r.status,202,await r.clone().text());const attached=await terminal(c,(await r.json()).operationId);s=attached.session;
   assert.equal(s.draft.constant_tempo_stinger_arrangement?.schema,'bugu.sme.constant-tempo-stinger-arrangement/v1','New native arrangement capability required; do not run against old pins');
   assert.deepEqual(s.draft.states,before.states);assert.deepEqual(s.draft.edges,before.edges);assert.equal(s.draft.constant_tempo.bpm,p.bpm);
   const sourceOverlay=JSON.parse(s.draft.stinger_overlay.definition);const attachedRoot=path.join(workRoot,'operations',attached.id,'stinger-attach-project');assert.equal(hash(await readFile(path.join(attachedRoot,sourceOverlay.source_path))),hash(wav));await oldRead(attachedRoot,`old-author-clean-${p.bpm}`,true);
   // Old narrow marker must not acquire arrangement authority merely from tempo.
   const {assertConstantTempoCommand}=await import('../graph_v3.ts');const old=structuredClone(s.draft);delete old.constant_tempo_stinger_arrangement;assert.throws(()=>assertConstantTempoCommand({type:'set-node-position'},old));
   const commands=[];async function act(type,fields={}){const action={type,...(!['undo','redo'].includes(type)?{expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}:{}),...fields};s=(await operation(c,`/api/sessions/${s.id}/commands`,{expectedRevision:s.revision,action})).session;commands.push(action);assert.equal(JSON.parse(s.draft.stinger_overlay.definition).audio_sha256,sourceOverlay.audio_sha256);await persist('commands-'+index+'.json',commands);}
   const [a,b]=s.draft.states;assert.equal(s.draft.states.length,4);assert.equal(s.draft.states.reduce((n,x)=>n+x.layers.length,0),16);
   await act('set-node-position',{stateId:a.id,x:320,y:180});
   await act('split-state',{stateId:a.id,layerId:a.layers[0].id,newStateId:'arrangement-leaf',newEdgeId:'arrangement-leaf-edge'});
   await act('merge-state',{stateId:'arrangement-leaf',expectedPredecessorId:a.id,expectedEdgeId:'arrangement-leaf-edge'});
   let state=s.draft.states.find(x=>x.id===a.id),layer=state.layers[0];
   await act('remove-layer',{stateId:state.id,segmentId:state.segment_id,layerId:layer.id,expectedSoundId:layer.sound_id,expectedGainDb:layer.gain_db,expectedLayerCount:state.layers.length});
   await act('add-layer',{stateId:state.id,segmentId:state.segment_id,layerId:'arrangement-added-layer',soundId:layer.sound_id,expectedLayerCount:state.layers.length-1});
   state=s.draft.states.find(x=>x.id===a.id);const other=s.draft.states.find(x=>x.id===b.id),la=state.layers[0],lb=other.layers[0];
   await act('swap-layer-sounds',{stateAId:state.id,segmentAId:state.segment_id,layerAId:la.id,expectedSoundAId:la.sound_id,stateBId:other.id,segmentBId:other.segment_id,layerBId:lb.id,expectedSoundBId:lb.sound_id});
   // Add a nonduplicate edge, retarget only that redundant edge, then remove it.
   const pairs=s.draft.states.flatMap(x=>s.draft.states.filter(y=>y.id!==x.id&&!s.draft.edges.some(e=>e.from===x.id&&e.to===y.id)).map(y=>[x.id,y.id]));assert.ok(pairs.length>=2);
   await act('add-edge',{edgeId:'arrangement-extra',fromId:pairs[0][0],toId:pairs[0][1]});
   await act('retarget',{edgeId:'arrangement-extra',expectedFrom:pairs[0][0],expectedTo:pairs[0][1],newFrom:pairs[1][0],newTo:pairs[1][1]});
   await act('remove-edge',{edgeId:'arrangement-extra',expectedFrom:pairs[1][0],expectedTo:pairs[1][1]});
   // Canonical four-state fixture is a strongly connected cycle.
   await act('set-initial-state',{expectedInitialStateId:s.draft.initial_state,initialStateId:s.draft.states.find(x=>x.id!==s.draft.initial_state).id});
   await act('set-stinger-overlay',{expectedDefinition:s.draft.stinger_overlay.definition,stingerId:sourceOverlay.stinger_id,sync:'immediate'});
   state=s.draft.states[0];layer=state.layers[0];await act('set-layer-gain',{stateId:state.id,segmentId:state.segment_id,layerId:layer.id,expectedGainDb:layer.gain_db,gainDb:layer.gain_db===-6?-7:-6});
   const editedHash=s.draft.draft_sha256;await act('undo');await act('redo');assert.equal(s.draft.draft_sha256,editedHash);
   s=(await operation(c,`/api/sessions/${s.id}/save-as`,{expectedRevision:s.revision,name:'Arranged saved '+p.bpm})).session;assert.equal(s.draft.dirty,false);
   s=(await operation(c,'/api/sessions',{projectId:s.projectId})).session;assert.equal(s.draft.draft_sha256,editedHash);
   const built=await operation(c,`/api/sessions/${s.id}/build`,{expectedRevision:s.revision,triggerAtFrame:2048});s=built.session;assert.ok(built.artifact.constantTempoStinger);await download(c,built.artifact,`render-${p.bpm}.wav`);
   const exported=await operation(c,`/api/sessions/${s.id}/export`,{expectedRevision:s.revision,artifactId:built.artifact.id,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});const zip=await download(c,exported.portableExport,`project-${p.bpm}.zip`);
   const importedResponse=await fetch(c.origin+'/api/projects/import',{method:'POST',headers:{...headers(c),'Content-Type':'application/zip','Content-Length':String(zip.length),'X-Bugu-Request-Id':randomUUID(),'X-Bugu-Instance-Id':instanceId,'X-Bugu-Archive-Sha256':hash(zip),'X-Bugu-Archive-Bytes':String(zip.length),'X-Bugu-Import-Name':encodeURIComponent('Imported arrangement '+p.bpm)},body:zip});assert.equal(importedResponse.status,202,await importedResponse.clone().text());const imported=await terminal(c,(await importedResponse.json()).operationId);assert.equal(imported.session.draft.draft_sha256,editedHash);assert.deepEqual(imported.session.draft.states,s.draft.states);
   await oldRead(path.join(workRoot,'operations',imported.id,'imported-project'),`old-author-history-${p.bpm}`,false);
   const prior=imported.session;await stop(c);
   const restarted=await launch('restarted-'+index,{recoverFrom:workRoot,projects:[]});assert.notEqual(restarted.pid,c.pid);assert.notEqual(restarted.token,c.token);const recovery=await api(restarted,'/api/recovery');assert.notEqual(recovery.instanceId,instanceId);const candidate=recovery.diskRecovery.candidates.find(x=>x.id===prior.id);assert.ok(candidate&&!candidate.blocked,JSON.stringify(recovery));
   s=(await operation(restarted,'/api/recovery/restore',{candidateId:prior.id})).session;assert.equal(s.draft.draft_sha256,editedHash);assert.equal(s.artifact,null);
   const resumed=await operation(restarted,`/api/sessions/${s.id}/commands`,{expectedRevision:s.revision,action:{type:'set-node-position',expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256,stateId:s.draft.states[0].id,x:440,y:240}});assert.equal(resumed.session.draft.dirty,true);await stop(restarted);
   assert.deepEqual(await tree(fixture),original);assert.equal(hash(await readFile(path.join(attachedRoot,sourceOverlay.source_path))),hash(wav));
   report.push({bpm:p.bpm,commands:commands.map(x=>x.type),originalUnchanged:true,attachedWavUnchanged:true,oldCapabilityRejected:true,oldNativeCleanReadAndNewHistoryRejection:true,savedReopened:true,wavSha256:built.artifact.sha256,zipSha256:hash(zip),imported:true,freshProcessRecoveryAndContinuedArrangement:true,limitations:['Not browser/device acceptance','No independent PCM mix oracle']});await persist('summary.json',report);
  }
 }finally{for(const c of contexts)await stop(c);await persist('events.json',events);}
 console.log(JSON.stringify(report));
}
