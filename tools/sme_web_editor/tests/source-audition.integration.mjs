/** Actual pinned native open/edit/media-update/save/restart plus read-only HTTP catalog.
 * No native source, DSP, browser, device or Live qualification is claimed. */
import assert from 'node:assert/strict';
import {fork} from 'node:child_process';
import {once} from 'node:events';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {fileURLToPath} from 'node:url';
import {scanTree} from '../safety.ts';
import {validateMediaCatalog} from '../web/media_catalog.ts';
assert.equal(process.argv.length,5,'Usage: source-audition.integration.mjs NEW_ROOT PINS_JSON FIXTURES_JSON');
const root=path.resolve(process.argv[2]);await fs.mkdir(root,{mode:0o700});
const pins=JSON.parse(await fs.readFile(process.argv[3],'utf8')).executables,fixtures=JSON.parse(await fs.readFile(process.argv[4],'utf8'));
const hash=b=>createHash('sha256').update(b).digest('hex'),delay=()=>new Promise(r=>setTimeout(r,20));
const secrets=[];
const scrub=v=>typeof v==='string'?secrets.reduce((t,key)=>t.replaceAll(key,'[redacted]'),v):Array.isArray(v)?v.map(scrub):v&&typeof v==='object'?Object.fromEntries(Object.entries(v).filter(([k])=>!/token|authorization|cookie|password|secret/i.test(k)).map(([k,x])=>[k,scrub(x)])):v;
const persist=(n,v)=>fs.writeFile(path.join(root,n),JSON.stringify(scrub(v),null,2)+'\n');
const identities={};for(const [role,pin] of Object.entries(pins)){assert.equal(hash(await fs.readFile(pin.path)),pin.sha256);identities[role]=pin;}
const contexts=[],events=[],catalogs=[],auditions=[],rejections=[];
const sourceFiles=['server.ts','media_catalog.ts','source_audition.ts','media_source_ledger.ts','contracts.ts','web/media_catalog.ts','web/app.ts','tests/source-audition.integration.mjs'];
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
const request=s=>({expectedRevision:s.revision,expectedSourceSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256});
async function catalog(c,s,project,label){
 const before=await api(c,`/api/sessions/${s.id}`),nativeCalls=c.messages.filter(m=>m.spawn).length,ops=await fs.readdir(path.join(c.config.workRoot,'operations'));
 const value=await api(c,`/api/sessions/${s.id}/media-catalog`,request(s),200);assert.deepEqual(validateMediaCatalog(value,s),value);
 assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.equal(c.messages.filter(m=>m.spawn).length,nativeCalls);assert.deepEqual(await fs.readdir(path.join(c.config.workRoot,'operations')),ops);
 const authority=JSON.parse(await fs.readFile(path.join(project,'source-provenance-v3.json')));assert.equal(value.authoritySha256,hash(await fs.readFile(path.join(project,'source-provenance-v3.json'))));
 for(const row of value.sources){const a=authority.sources.find(a=>a.sound===row.soundId);assert.ok(a);assert.equal(row.relativePath,a.path);const bytes=await fs.readFile(path.join(project,row.relativePath));assert.equal(row.fileBytes,bytes.length);assert.equal(row.fileSha256,hash(bytes));const expected=s.draft.states.flatMap(st=>st.layers.filter(l=>l.sound_id===row.soundId).map(l=>({stateId:st.id,stateName:st.name,segmentId:st.segment_id,layerId:l.id,layerName:l.name,gainDb:l.gain_db})));assert.deepEqual(row.assignments,expected);}
 await persist(label+'.json',value);catalogs.push({label,project,sources:value.sources.length,unused:value.sources.filter(x=>!x.assignments.length).length,declared:value.sources.filter(x=>x.declaration==='user_declared').length});return value;
}
const auditionBody=(s,row)=>({...request(s),soundId:row.soundId,expectedFileSha256:row.fileSha256});
async function audition(c,s,row,project,label){
 const before=await api(c,`/api/sessions/${s.id}`),nativeCalls=c.messages.filter(m=>m.spawn).length,ops=await fs.readdir(path.join(c.config.workRoot,'operations')),seal=await scanTree(project,20*1024*1024);
 const r=await fetch(c.origin+`/api/sessions/${s.id}/source-audition`,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/json'},body:JSON.stringify(auditionBody(s,row)),signal:AbortSignal.timeout(30000)});
 assert.equal(r.status,200,await (r.status===200?Promise.resolve(''):r.text()));assert.equal(r.headers.get('content-type'),'audio/wav');assert.equal(r.headers.get('content-disposition'),null);assert.equal(r.headers.get('x-bugu-source-sha256'),row.fileSha256);
 const bytes=Buffer.from(await r.arrayBuffer()),original=await fs.readFile(path.join(project,row.relativePath));assert.deepEqual(bytes,original);assert.equal(Number(r.headers.get('content-length')),bytes.length);assert.ok(bytes.length<=1024*1024);assert.equal(hash(bytes),row.fileSha256);
 assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.equal(c.messages.filter(m=>m.spawn).length,nativeCalls);assert.deepEqual(await fs.readdir(path.join(c.config.workRoot,'operations')),ops);assert.deepEqual(await scanTree(project,20*1024*1024),seal);
 auditions.push({label,soundId:row.soundId,bytes:bytes.length,sha256:hash(bytes),revision:s.revision,assignments:row.assignments.length});return bytes;
}
async function update(c,s,profile,wav,filename,license){
 const target=s.draft.states[0].layers[0].sound_id,m={schema:'bugu.sme.media-update-upload/v1',requestId:'update-'+events.length,name:profile+' reviewed copy',expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true,soundId:target,filename,bytes:wav.length,sha256:hash(wav),license};
 const mb=Buffer.from(JSON.stringify(m)),head=Buffer.alloc(12);head.write('BUGUMED1');head.writeUInt32LE(mb.length,8);const body=Buffer.concat([head,mb,wav]);
 const r=await fetch(c.origin+`/api/sessions/${s.id}/update-media`,{method:'POST',headers:{Origin:c.origin,'Content-Type':'application/octet-stream','X-Bugu-Token':c.token,'X-Bugu-Request-Id':m.requestId,'X-Bugu-Import-Name':encodeURIComponent(m.name),'X-Bugu-Instance-Id':c.instanceId,'X-Bugu-Archive-Bytes':String(body.length),'X-Bugu-Archive-Sha256':hash(body),'X-Bugu-Media-Manifest':encodeURIComponent(JSON.stringify(m))},body,signal:AbortSignal.timeout(30000)});const value=await r.json();assert.equal(r.status,202,JSON.stringify(value));const v=await terminal(c,value.operationId);return {session:v.session,project:path.join(c.config.workRoot,v.project.location),target};
}
try{
 for(const profile of ['ordinary','cue']){
  const project=path.join(root,profile+'-original');await fs.cp(fixtures[profile],project,{recursive:true,errorOnExist:true});const originalSeal=await scanTree(project,20*1024*1024);
  let c=await launch(profile,[{id:'source',name:'Original '+profile,path:project}]),s=(await op(c,'/api/sessions',{projectId:'source',requestId:'open'})).session;
  const before=await catalog(c,s,project,profile+'-baseline');assert.equal(before.ledgerSha256,null);assert.ok(before.sources.every(x=>x.declaration==='not_recorded'));assert.equal(before.sources.length,16);for(const row of before.sources){assert.ok(row.assignments.length<=1);await audition(c,s,row,project,profile+'-all16');}
  const aroute=`/api/sessions/${s.id}/source-audition`,abody=auditionBody(s,before.sources[0]);
  for(const [bad,status] of [[{...abody,path:'/etc/passwd'},400],[{...abody,filename:'secret.wav'},400],[{...abody,expectedRevision:s.revision+1},409],[{...abody,expectedSourceSha256:'0'.repeat(64)},409],[{...abody,expectedPlanSha256:'0'.repeat(64)},409],[{...abody,expectedFileSha256:'0'.repeat(64)},409],[{...abody,soundId:'missing_sound'},404]])await api(c,aroute,bad,status);
  await api(c,aroute,abody,401,{'X-Bugu-Token':'0'.repeat(64)});await api(c,aroute,abody,403,{Origin:'https://invalid.example'});
  const route=`/api/sessions/${s.id}/media-catalog`,body=request(s);
  for(const [bad,status] of [[{...body,path:'/etc/passwd'},400],[{...body,expectedRevision:s.revision+1},409],[{...body,expectedSourceSha256:'0'.repeat(64)},409],[{...body,expectedPlanSha256:'0'.repeat(64)},409]])await api(c,route,bad,status);
  await api(c,route,body,401,{'X-Bugu-Token':'0'.repeat(64)});
  const pair=await Promise.all([0,1].map(()=>fetch(c.origin+route,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/json'},body:JSON.stringify(body)})));assert.deepEqual(pair.map(r=>r.status).sort(),[200,429]);await Promise.all(pair.map(r=>r.arrayBuffer()));
  const state=s.draft.states.find(x=>x.layers.length>1),layer=state.layers[0];assert.ok(state);
  s=await command(c,s,'remove-layer',{stateId:state.id,segmentId:state.segment_id,layerId:layer.id,expectedSoundId:layer.sound_id,expectedGainDb:layer.gain_db,expectedLayerCount:state.layers.length});
  const removed=await catalog(c,s,project,profile+'-unassigned');assert.equal(removed.sources.find(x=>x.soundId===layer.sound_id).assignments.length,0);await api(c,route,body,409);await api(c,aroute,abody,409);await audition(c,s,removed.sources.find(x=>x.soundId===layer.sound_id),project,profile+'-unused');
  s=await command(c,s,'undo');await audition(c,s,before.sources.find(x=>x.soundId===layer.sound_id),project,profile+'-undo');s=await command(c,s,'redo');const empty=s.draft.states.find(x=>x.id===state.id);s=await command(c,s,'add-layer',{stateId:empty.id,segmentId:empty.segment_id,layerId:'audition-readded',soundId:layer.sound_id,expectedLayerCount:empty.layers.length});await audition(c,s,before.sources.find(x=>x.soundId===layer.sound_id),project,profile+'-readded');
  // Both profiles receive independently prepared replacement bytes.
  const current=s.draft.states[0].layers[0],wav=await fs.readFile(fixtures.replacement),license='本人声明拥有录音；<script>not executable</script>';
  const updated=await update(c,s,profile,wav,'录音-original.wav',license);s=updated.session;let currentProject=updated.project;
  const declared=await catalog(c,s,currentProject,profile+'-updated'),entry=declared.sources.find(x=>x.soundId===updated.target);assert.equal(entry.license,license);assert.equal(entry.originalFilename,'录音-original.wav');assert.equal(entry.fileSha256,hash(wav));assert.equal(declared.sources.filter(x=>x.declaration==='user_declared').length,1);assert.equal(declared.sources.filter(x=>x.declaration==='existing_baseline').length,15);
  assert.notEqual(entry.fileSha256,before.sources.find(x=>x.soundId===updated.target).fileSha256);await audition(c,s,entry,currentProject,profile+'-updated');await api(c,`/api/sessions/${s.id}/source-audition`,{...auditionBody(s,entry),expectedFileSha256:before.sources.find(x=>x.soundId===updated.target).fileSha256},409);
  const st=s.draft.states[0],la=st.layers[0];s=await command(c,s,'set-layer-gain',{stateId:st.id,segmentId:st.segment_id,layerId:la.id,expectedGainDb:la.gain_db,gainDb:la.gain_db===-18?-19:-18});
  await catalog(c,s,currentProject,profile+'-dirty-gain');await audition(c,s,entry,currentProject,profile+'-dirty-gain');const saved=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:'save',expectedRevision:s.revision,name:profile+' preserved catalog'});s=saved.session;currentProject=path.join(c.config.workRoot,s.projectLocation);await catalog(c,s,currentProject,profile+'-saved');await audition(c,s,entry,currentProject,profile+'-saved');
  const oldRoot=c.config.workRoot,prior=s;await c.stop();c=await launch(profile+'-restart',[],oldRoot);const recovery=await api(c,'/api/recovery'),candidate=recovery.diskRecovery.candidates.find(x=>x.id===prior.id);assert.equal(candidate.blocked,false);s=(await op(c,'/api/recovery/restore',{candidateId:candidate.id,requestId:'restore'})).session;currentProject=path.join(c.config.workRoot,s.projectLocation);const restored=await catalog(c,s,currentProject,profile+'-restored');assert.equal(restored.sources.find(x=>x.soundId===updated.target).license,license);await audition(c,s,restored.sources.find(x=>x.soundId===updated.target),currentProject,profile+'-restored');
  const audio=path.join(currentProject,restored.sources.at(-1).relativePath),bytes=await fs.readFile(audio),changed=Buffer.from(bytes);changed[44]^=1;await fs.writeFile(audio,changed);try{const e=await api(c,`/api/sessions/${s.id}/source-audition`,auditionBody(s,restored.sources[0]),409);assert.equal(e.error.code,'source_changed');}finally{await fs.writeFile(audio,bytes);}
  const ledgerFile=path.join(currentProject,'media-source-ledger.json'),ledgerBytes=await fs.readFile(ledgerFile);await fs.rename(ledgerFile,ledgerFile+'.retained-test');try{const e=await api(c,`/api/sessions/${s.id}/source-audition`,auditionBody(s,restored.sources[0]),409);assert.equal(e.error.code,'source_changed');}finally{await fs.rename(ledgerFile+'.retained-test',ledgerFile);}assert.equal(hash(await fs.readFile(ledgerFile)),hash(ledgerBytes));
  await c.stop();assert.deepEqual(await scanTree(project,20*1024*1024),originalSeal);
 }
 assert.deepEqual(await sourceHashes(),beforeSource);for(const [role,pin] of Object.entries(pins))assert.equal(hash(await fs.readFile(pin.path)),pin.sha256,role);
 await persist('report.json',{status:'passed',profiles:['ordinary','cue'],catalogs,auditions,rejections,events,nativeCalls:contexts.reduce((n,c)=>n+c.messages.filter(m=>m.spawn).length,0),allNativeProcessesAndGroupsAbsent:true,sourceHashes:beforeSource,noCatalogNativeInvocationsOrSessionMutations:true,updatedBytesAndDeclarationVerified:true,noAuditionNativeInvocationsOrSessionMutations:true,scope:'Original WAV byte equality, native data authority + HTTP; no new audio render, browser, device, performance or V2/V3 Live qualification'});
}catch(e){await persist('failure.json',{error:String(e),stack:e.stack,events,catalogs,auditions});throw e;}finally{for(const c of contexts)await c.stop();for(const name of (await fs.readdir(root)).filter(n=>n.endsWith('.json'))){const raw=await fs.readFile(path.join(root,name),'utf8');for(const secret of secrets)assert.equal(raw.includes(secret),false,'Credential leak in evidence');const inspect=v=>{if(!v||typeof v!=='object')return;for(const [key,value] of Object.entries(v)){assert.doesNotMatch(key,/token|authorization|cookie|password|secret/i);inspect(value);}};inspect(JSON.parse(raw));}}
