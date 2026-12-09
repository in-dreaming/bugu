/** Real restored native Stinger attach/arrangement with read-only source HTTP qualification.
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
assert.equal(process.argv.length,4,'Usage: stinger-source-readonly.integration.mjs NEW_ROOT CONFIG_JSON');
const root=path.resolve(process.argv[2]);await fs.mkdir(root,{mode:0o700});
const config=JSON.parse(await fs.readFile(process.argv[3],'utf8')),pins=config.executables,fixtures={ordinary:config.project};
const hash=b=>createHash('sha256').update(b).digest('hex'),delay=()=>new Promise(r=>setTimeout(r,20));
const secrets=[];
const scrub=v=>typeof v==='string'?secrets.reduce((t,key)=>t.replaceAll(key,'[redacted]'),v):Array.isArray(v)?v.map(scrub):v&&typeof v==='object'?Object.fromEntries(Object.entries(v).filter(([k])=>!/token|authorization|cookie|password|secret/i.test(k)).map(([k,x])=>[k,scrub(x)])):v;
const persist=(n,v)=>fs.writeFile(path.join(root,n),JSON.stringify(scrub(v),null,2)+'\n');
const identities={};for(const [role,pin] of Object.entries(pins)){assert.equal(hash(await fs.readFile(pin.path)),pin.sha256);identities[role]=pin;}
const contexts=[],events=[],catalogs=[],auditions=[],rejections=[];
const sourceFiles=['server.ts','media_catalog.ts','source_audition.ts','media_source_ledger.ts','contracts.ts','web/media_catalog.ts','web/app.ts','tests/stinger-source-readonly.integration.mjs'];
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
 const seal=await scanTree(c.config.workRoot,256*1024*1024),before=await api(c,`/api/sessions/${s.id}`),nativeCalls=c.messages.filter(m=>m.spawn).length,ops=await fs.readdir(path.join(c.config.workRoot,'operations'));
 const value=await api(c,`/api/sessions/${s.id}/media-catalog`,request(s),200);assert.deepEqual(validateMediaCatalog(value,s),value);
 assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.equal(c.messages.filter(m=>m.spawn).length,nativeCalls);assert.deepEqual(await fs.readdir(path.join(c.config.workRoot,'operations')),ops);
 assert.deepEqual(await scanTree(c.config.workRoot,256*1024*1024),seal);
 const authority=JSON.parse(await fs.readFile(path.join(project,'source-provenance-v3.json')));assert.equal(value.authoritySha256,hash(await fs.readFile(path.join(project,'source-provenance-v3.json'))));
 for(const row of value.sources){const a=authority.sources.find(a=>a.sound===row.soundId);assert.ok(a);assert.equal(row.relativePath,a.path);const bytes=await fs.readFile(path.join(project,row.relativePath));assert.equal(row.fileBytes,bytes.length);assert.equal(row.fileSha256,hash(bytes));const expected=s.draft.states.flatMap(st=>st.layers.filter(l=>l.sound_id===row.soundId).map(l=>({stateId:st.id,stateName:st.name,segmentId:st.segment_id,layerId:l.id,layerName:l.name,gainDb:l.gain_db})));assert.deepEqual(row.assignments,expected);}
 assert.equal(value.sources.length,16);if(s.draft.stinger_overlay){const overlay=JSON.parse(s.draft.stinger_overlay.definition);assert.ok(value.sources.every(row=>row.relativePath!==overlay.source_path));}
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

let summary={status:'running',nativeIdentity:config.nativeIdentity,limitations:['Restored native binaries, not rebuilt against Web candidate','No browser, device, PCM mix oracle or performance claim']};
try{
 const project=path.join(root,'original');await fs.cp(config.project,project,{recursive:true,errorOnExist:true});const originalSeal=await scanTree(project,20*1024*1024);
 let c=await launch('owner',[{id:'source',name:'Original 128',path:project}]),s=(await op(c,'/api/sessions',{projectId:'source',requestId:'open'})).session;
 const ordinary=await catalog(c,s,project,'ordinary-before');const originalHashes=new Map(ordinary.sources.map(row=>[row.soundId,row.fileSha256]));
 const wav=await fs.readFile(config.wav),manifest={schema:'bugu.sme.constant-tempo-stinger-attach-upload/v1',requestId:'attach-readonly',instanceId:c.instanceId,name:'Readonly sources after Stinger',expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,stingerId:'ffffffffffffffff',sync:'next_bar',acknowledged:true,license:'user-declared',filename:'stinger.wav',inputBytes:wav.length,inputSha256:hash(wav)};
 const attachedResponse=await fetch(c.origin+`/api/sessions/${s.id}/stinger-attach`,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/octet-stream','Content-Length':String(wav.length),'X-Bugu-Stinger-Attach':encodeURIComponent(JSON.stringify(manifest))},body:wav,signal:AbortSignal.timeout(120000)});assert.equal(attachedResponse.status,202,await attachedResponse.clone().text());
 const attached=await terminal(c,(await attachedResponse.json()).operationId);s=attached.session;
 let currentProject=path.join(c.config.workRoot,'operations',attached.id,'stinger-attach-project');
 assert.equal(s.draft.constant_tempo_stinger_arrangement?.schema,'bugu.sme.constant-tempo-stinger-arrangement/v1');
 assert.equal(s.draft.constant_tempo_edit,undefined);assert.equal(s.draft.constant_tempo_checkpoint,undefined);assert.equal(s.draft.constant_tempo_media_update,undefined);
 async function check(label,all=false){const cat=await catalog(c,s,currentProject,label);for(const row of cat.sources)assert.equal(row.fileSha256,originalHashes.get(row.soundId));for(const row of all?cat.sources:[cat.sources[0]])await audition(c,s,row,currentProject,label);return cat;}
 const initial=await check('attached',true),stale=structuredClone(s);
 const denialSeal=await scanTree(c.config.workRoot,256*1024*1024),denialCalls=c.messages.filter(m=>m.spawn).length;
 const checkpoint=await api(c,`/api/sessions/${s.id}/checkpoint`,{requestId:'reject-checkpoint',name:'Rejected copy',expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true},409);assert.equal(checkpoint.error.code,'checkpoint_unavailable');
 const live=await api(c,`/api/sessions/${s.id}/live`,{requestId:'reject-live',instanceId:c.instanceId,expectedRevision:s.revision},409);assert.equal(live.error.code,'live_unavailable');
 const media={schema:'bugu.sme.media-update-upload/v1',requestId:'reject-media',name:'Rejected media',expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true,soundId:s.draft.states[0].layers[0].sound_id,filename:'replacement.wav',bytes:wav.length,sha256:hash(wav),license:'user-declared'};
 const mb=Buffer.from(JSON.stringify(media)),prefix=Buffer.alloc(12);prefix.write('BUGUMED1');prefix.writeUInt32LE(mb.length,8);const upload=Buffer.concat([prefix,mb,wav]);
 const mr=await fetch(c.origin+`/api/sessions/${s.id}/update-media`,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/octet-stream','Content-Length':String(upload.length),'X-Bugu-Request-Id':media.requestId,'X-Bugu-Instance-Id':c.instanceId,'X-Bugu-Archive-Bytes':String(upload.length),'X-Bugu-Archive-Sha256':hash(upload),'X-Bugu-Import-Name':encodeURIComponent(media.name),'X-Bugu-Media-Manifest':encodeURIComponent(JSON.stringify(media))},body:upload,signal:AbortSignal.timeout(30000)});const mv=await mr.json();assert.equal(mr.status,409,JSON.stringify(mv));assert.equal(mv.error.code,'media_update_unavailable');rejections.push({route:'update-media',status:mr.status,error:mv.error.code});
 assert.equal(c.messages.filter(m=>m.spawn).length,denialCalls);assert.deepEqual(await scanTree(c.config.workRoot,256*1024*1024),denialSeal);
 summary.denialScope='Valid current HTTP requests rejected without mutation/native calls; optional checkpoint/media/Live pins not registered, so no claim of an enabled-pin negative integration';

 // Legacy narrow snapshot read compatibility without an old executable or forged HTTP native output.
 // This checks the exact read functions with the actual freshly attached authority/bytes.
 const narrow=structuredClone(s.draft);delete narrow.constant_tempo_stinger_arrangement;
 const {readMediaCatalog}=await import('../media_catalog.ts'),{readSourceAudition}=await import('../source_audition.ts');
 const narrowSeal=await scanTree(currentProject,20*1024*1024),narrowCatalog=await readMediaCatalog(currentProject,narrow);
 assert.deepEqual(narrowCatalog.sources,initial.sources);assert.deepEqual(await readSourceAudition(currentProject,narrow,initial.sources[0].soundId,initial.sources[0].fileSha256),await fs.readFile(path.join(currentProject,initial.sources[0].relativePath)));assert.deepEqual(await scanTree(currentProject,20*1024*1024),narrowSeal);
 const state=s.draft.states.find(x=>x.layers.length>1),layer=state.layers[0];
 s=await command(c,s,'remove-layer',{stateId:state.id,segmentId:state.segment_id,layerId:layer.id,expectedSoundId:layer.sound_id,expectedGainDb:layer.gain_db,expectedLayerCount:state.layers.length});
 const removed=await check('removed');assert.equal(removed.sources.find(x=>x.soundId===layer.sound_id).assignments.length,0);
 await audition(c,s,removed.sources.find(x=>x.soundId===layer.sound_id),currentProject,'unassigned-exact-original');
 const staleSeal=await scanTree(c.config.workRoot,256*1024*1024),staleCalls=c.messages.filter(m=>m.spawn).length;
 await api(c,`/api/sessions/${s.id}/media-catalog`,request(stale),409);
 await api(c,`/api/sessions/${s.id}/source-audition`,auditionBody(stale,initial.sources[0]),409);
 assert.equal(c.messages.filter(m=>m.spawn).length,staleCalls);assert.deepEqual(await scanTree(c.config.workRoot,256*1024*1024),staleSeal);
 s=await command(c,s,'add-layer',{stateId:state.id,segmentId:state.segment_id,layerId:'readonly-readded-layer',soundId:layer.sound_id,expectedLayerCount:state.layers.length-1});
 const added=await check('added');assert.equal(added.sources.find(x=>x.soundId===layer.sound_id).assignments[0].layerId,'readonly-readded-layer');
 s=await command(c,s,'undo');assert.equal((await check('undo')).sources.find(x=>x.soundId===layer.sound_id).assignments.length,0);
 s=await command(c,s,'redo');assert.equal((await check('redo')).sources.find(x=>x.soundId===layer.sound_id).assignments[0].layerId,'readonly-readded-layer');
 const editedHash=s.draft.draft_sha256,saved=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:'save-readonly',expectedRevision:s.revision,name:'Readonly source saved'});s=saved.session;
 currentProject=path.join(c.config.workRoot,'operations',saved.id,'saved-project');
 await fs.access(path.join(currentProject,'source-provenance-v3.json'));
 s=(await op(c,'/api/sessions',{projectId:s.projectId,requestId:'reopen'})).session;assert.equal(s.draft.draft_sha256,editedHash);await check('saved-reopened',true);
 const savedProject=currentProject;await c.stop();const previousPid=c.pid,previousToken=c.token;
 c=await launch('restarted',[{id:'saved',name:'Saved after fresh process',path:savedProject}]);assert.notEqual(c.pid,previousPid);assert.notEqual(c.token,previousToken);
 s=(await op(c,'/api/sessions',{projectId:'saved',requestId:'fresh-process-open'})).session;assert.equal(s.draft.draft_sha256,editedHash);await check('fresh-process-reopened',true);
 assert.deepEqual(await scanTree(project,20*1024*1024),originalSeal);assert.deepEqual(await scanTree(config.project,20*1024*1024),originalSeal);
 assert.equal(hash(await fs.readFile(path.join(currentProject,JSON.parse(s.draft.stinger_overlay.definition).source_path))),hash(wav));
 assert.deepEqual(await sourceHashes(),beforeSource);
 summary={...summary,status:'passed',catalogs:catalogs.length,auditions:auditions.length,rejections,originalUnchanged:true,all16OriginalHashes:true,overlayExcluded:true,narrowReadFunctionsCompatible:true,narrowCompatibilityScope:'actual current native snapshot with arrangement marker omitted, no old native execution or old HTTP session claimed',assignmentFreshness:true,undoRedo:true,saveReopen:true,freshProcessReopen:true,readOnlyProjectPlanHistoryUnchanged:true};
}catch(e){summary={...summary,status:'failed',error:String(e),stack:e.stack};throw e;}
finally{for(const c of contexts)await c.stop();summary.nativeCalls=contexts.map(c=>({owner:c.name,spawn:c.messages.filter(m=>m.spawn).length,close:c.messages.filter(m=>m.close).length,closed:c.closed,shutdown:c.messages.find(m=>m.stopped)?.stopped}));for(const row of summary.nativeCalls)assert.equal(row.spawn,row.close);await persist('summary.json',summary);await persist('catalogs.json',catalogs);await persist('auditions.json',auditions);await persist('events.json',events);}
console.log(JSON.stringify(summary));
