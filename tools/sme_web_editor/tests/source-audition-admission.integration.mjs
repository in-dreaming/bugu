/** Real ten-pin native open plus synthetic filesystem latch for HTTP admission.
 * No audio, browser, device or Live qualification. Never modifies input fixture. */
import assert from 'node:assert/strict';
import {fork} from 'node:child_process';
import {once} from 'node:events';
import http from 'node:http';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {scanTree} from '../safety.ts';
assert.equal(process.argv.length,5,'Usage: admission NEW_ROOT PINS_JSON ORDINARY_FIXTURE');
const root=path.resolve(process.argv[2]),fixture=path.resolve(process.argv[4]);await fs.mkdir(root,{mode:0o700});
const hash=b=>createHash('sha256').update(b).digest('hex'),pins=JSON.parse(await fs.readFile(process.argv[3],'utf8')).executables;
assert.equal(Object.keys(pins).length,10);for(const pin of Object.values(pins))assert.equal(hash(await fs.readFile(pin.path)),pin.sha256);
const redact=v=>Array.isArray(v)?v.map(redact):v&&typeof v==='object'?Object.fromEntries(Object.entries(v).filter(([key])=>!/token|authorization|cookie|password|secret/i.test(key)).map(([key,value])=>[key,redact(value)])):v;
const persist=(name,v)=>fs.writeFile(path.join(root,name),JSON.stringify(redact(v),null,2)+'\n');
const sourceNames=['server.ts','media_catalog.ts','source_audition.ts','tests/source-audition-admission.integration.mjs'];
const sourceHashes=Object.fromEntries(await Promise.all(sourceNames.map(async name=>[name,hash(await fs.readFile(new URL('../'+name,import.meta.url)))])));
const fixtureSeal=await scanTree(fixture,32*1024*1024),project=path.join(root,'project');await fs.cp(fixture,project,{recursive:true,errorOnExist:true});
const projectSeal=await scanTree(project,32*1024*1024),config={workRoot:path.join(root,'work'),executables:pins,projects:[{id:'ordinary',name:'Admission fixture',path:project}]};
await persist('inputs.json',{pins,fixture,fixtureSeal,sourceHashes});await persist('launch.json',config);
const entry=path.join(root,'owner.mjs');
await fs.writeFile(entry,`import cp from 'node:child_process';import fsp from 'node:fs/promises';import http from 'node:http';import {syncBuiltinESMExports} from 'node:module';
const native=[],spawn=cp.spawn;cp.spawn=function(command,args,options){const p=spawn.call(this,command,args,options);p.once('spawn',()=>{native.push(p.pid);process.send({type:'spawn',pid:p.pid,command,args});});p.once('close',(code,signal)=>process.send({type:'native-close',pid:p.pid,code,signal}));return p;};
let armed=false,release;const open=fsp.open;fsp.open=async function(file,...args){if(armed&&String(file).startsWith(${JSON.stringify(project+'/')})){armed=false;process.send({type:'held',file:String(file)});await new Promise(r=>release=r);}return open.call(this,file,...args);};
const iterator=http.IncomingMessage.prototype[Symbol.asyncIterator];http.IncomingMessage.prototype[Symbol.asyncIterator]=async function*(){for await(const part of iterator.call(this)){if(this.headers['x-bugu-request-id'])process.send({type:'body',id:this.headers['x-bugu-request-id'],bytes:part.length});yield part;}};syncBuiltinESMExports();
const {startServer}=await import(${JSON.stringify(new URL('../server.ts',import.meta.url).href)});const s=await startServer(JSON.parse(await fsp.readFile(process.argv[2],'utf8')));process.send({type:'ready',origin:s.origin,token:s.token,pid:process.pid});
process.on('message',async m=>{if(m==='arm'){armed=true;process.send({type:'armed'});}if(m==='release'){release?.();release=null;}if(m==='stop'){release?.();await s.close();const absent=pid=>{try{process.kill(pid,0);return false;}catch(e){return e.code==='ESRCH';}};process.send({type:'stopped',native:native.map(pid=>({pid,processAbsent:absent(pid),groupAbsent:absent(-pid)}))});process.disconnect();}});`);
const child=fork(entry,[path.join(root,'launch.json')],{stdio:['ignore','pipe','pipe','ipc']}),messages=[],logs=[],cases=[];let closed=false;
child.stdout.on('data',b=>logs.push(b));child.stderr.on('data',b=>logs.push(b));child.on('message',m=>messages.push(m));
const sleep=ms=>new Promise(r=>setTimeout(r,ms));
async function wait(predicate,label,ms=15000){const end=Date.now()+ms;for(;;){const found=messages.find(predicate);if(found)return found;if(child.exitCode!==null)throw Error('Owner exited '+child.exitCode);if(Date.now()>end)throw Error('Timeout '+label);await sleep(10);}}
async function stop(){if(closed)return;child.send('release');const exited=once(child,'exit');child.send('stop');const [code,signal]=await exited;closed=true;await fs.writeFile(path.join(root,'owner.log'),Buffer.concat(logs));await persist('processes.json',messages);assert.equal(code,0);assert.equal(signal,null);const stopped=messages.find(m=>m.type==='stopped');assert.ok(stopped);assert.ok(stopped.native.every(p=>p.processAbsent&&p.groupAbsent));return stopped;}
try {
 const c=await wait(m=>m.type==='ready','startup');
 async function api(route,body){const r=await fetch(c.origin+route,{method:body?'POST':'GET',headers:{'X-Bugu-Token':c.token,Origin:c.origin,...(body?{'Content-Type':'application/json'}:{})},...(body?{body:JSON.stringify(body)}:{}),signal:AbortSignal.timeout(15000)});return {status:r.status,value:r.headers.get('content-type')==='audio/wav'?{bytes:(await r.arrayBuffer()).byteLength}:await r.json()};}
 const recovery=await api('/api/recovery'),instanceId=recovery.value.instanceId,opened=await api('/api/sessions',{projectId:'ordinary',requestId:'open-admission'});assert.equal(opened.status,202,JSON.stringify(opened));let done;
 for(let i=0;i<3000;i++){done=(await api('/api/operations/'+opened.value.operationId)).value;if(done.status!=='running')break;await sleep(20);}assert.equal(done.status,'succeeded',JSON.stringify(done));const s=done.session;await persist('native-open.json',done);
 const catalogRoute=`/api/sessions/${s.id}/media-catalog`,catalogBody={expectedRevision:s.revision,expectedSourceSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256};
 const cat=(await api(catalogRoute,catalogBody)).value;const auditionRoute=`/api/sessions/${s.id}/source-audition`,auditionBody={...catalogBody,soundId:cat.sources[0].soundId,expectedFileSha256:cat.sources[0].fileSha256};
 const nativeBefore=messages.filter(m=>m.type==='spawn').length,opsBefore=await fs.readdir(path.join(config.workRoot,'operations'));
 const uploads=[['prepare-wav','/api/audio/prepare-wav'],['update-media',`/api/sessions/${s.id}/update-media`],['check-stems','/api/projects/check-stems'],['from-stems','/api/projects/from-stems'],['import','/api/projects/import']];
 let serial=0;
 function upload(kind,route){const id='admission-'+(++serial),bytes=Buffer.alloc(1024),headers={'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':kind==='import'?'application/zip':'application/octet-stream','X-Bugu-Instance-Id':instanceId,'X-Bugu-Request-Id':id,'X-Bugu-Archive-Sha256':hash(bytes),'X-Bugu-Archive-Bytes':String(bytes.length),'Content-Length':String(bytes.length),...(kind==='prepare-wav'?{}:{'X-Bugu-Import-Name':'Admission'})};
  if(kind==='update-media')headers['X-Bugu-Media-Manifest']=encodeURIComponent(JSON.stringify({schema:'bugu.sme.media-update-upload/v1',requestId:id,name:'Admission',expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true,soundId:s.draft.states[0].layers[0].sound_id,filename:'test.wav',bytes:44,sha256:hash(Buffer.alloc(44)),license:'Synthetic test declaration'}));
  let resolve,reject;const response=new Promise((a,b)=>{resolve=a;reject=b;});const req=http.request(c.origin+route,{method:'POST',headers},res=>{const chunks=[];res.on('data',b=>chunks.push(b));res.on('end',()=>resolve({status:res.statusCode,value:JSON.parse(Buffer.concat(chunks))}));});req.on('error',reject);response.catch(()=>{});req.flushHeaders();return {id,req,response};
 }
 const deadline=p=>Promise.race([p,new Promise((_,reject)=>{const t=setTimeout(()=>reject(Error('No pre-body rejection within 3000ms')),3000);t.unref();})]);
 for(const mode of ['catalog','waveform','audition']){
  const marker=messages.length;child.send('arm');await wait(m=>messages.indexOf(m)>=marker&&m.type==='armed','arm');const pending=api(mode==='audition'?auditionRoute:mode==='catalog'?catalogRoute:`/api/sessions/${s.id}/waveform`,mode==='audition'?auditionBody:mode==='catalog'?catalogBody:{expectedRevision:s.revision,expectedSourceSha256:s.draft.draft_sha256,layerId:s.draft.states[0].layers[0].id});
  const held=await wait(m=>messages.indexOf(m)>=marker&&m.type==='held','filesystem hold');
  try{for(const [read,route,body] of [['catalog',catalogRoute,catalogBody],['audition',auditionRoute,auditionBody],['waveform',`/api/sessions/${s.id}/waveform`,{expectedRevision:s.revision,expectedSourceSha256:s.draft.draft_sha256,layerId:s.draft.states[0].layers[0].id}]]){const result=await api(route,body);assert.equal(result.status,429);cases.push({direction:'read-vs-read',held:mode,rejected:read,status:result.status});}for(const [kind,route] of uploads){const u=upload(kind,route),start=Date.now();try{const result=await deadline(u.response);assert.equal(result.status,409,JSON.stringify(result));assert.equal(result.value.error.code,'operation_busy');assert.equal(messages.some(m=>m.type==='body'&&m.id===u.id),false);cases.push({direction:'read-first',read:mode,upload:kind,status:result.status,error:result.value.error.code,bodyBytesSent:0,bodyReadObserved:false,elapsedMs:Date.now()-start,heldFile:held.file});}finally{u.req.destroy();}}}finally{child.send('release');}
  const completed=await pending;assert.equal(completed.status,200,JSON.stringify(completed));
 }
 for(const [kind,route] of uploads){const u=upload(kind,route);u.req.write(Buffer.from([0]));await wait(m=>m.type==='body'&&m.id===u.id,'upload body entered');const result=await api(auditionRoute,auditionBody);assert.equal(result.status,409,JSON.stringify(result));assert.equal(result.value.error.code,'operation_busy');u.req.destroy();let recovered;for(let i=0;i<100;i++){recovered=await api(auditionRoute,auditionBody);if(recovered.status===200)break;assert.equal(recovered.value.error.code,'operation_busy');await sleep(10);}assert.equal(recovered.status,200);assert.equal(recovered.value.bytes,768044);cases.push({direction:'upload-first',upload:kind,bodyBytesSent:1,bodyReadObserved:true,catalogStatus:result.status,error:result.value.error.code,recoveredCatalogStatus:recovered.status});}
 assert.equal(messages.filter(m=>m.type==='spawn').length,nativeBefore);assert.deepEqual(await fs.readdir(path.join(config.workRoot,'operations')),opsBefore);assert.deepEqual(await scanTree(project,32*1024*1024),projectSeal);assert.deepEqual(await scanTree(fixture,32*1024*1024),fixtureSeal);
 for(const pin of Object.values(pins))assert.equal(hash(await fs.readFile(pin.path)),pin.sha256);
 for(const [name,expected] of Object.entries(sourceHashes))assert.equal(hash(await fs.readFile(new URL('../'+name,import.meta.url))),expected,'Source changed during run: '+name);
 const stopped=await stop();await persist('report.json',{status:'passed',cases,pins,sourceHashes,nativeOpenCalls:nativeBefore,noUploadNativeInvocations:true,noUploadOperations:true,ownerExited:true,nativeProcessesAndGroupsAbsent:stopped.native,fixtureUnchanged:true,scope:'Real pinned native open; synthetic original-project fs.open/IPC pause; HTTP admission only, no audio or browser qualification'});for(const name of (await fs.readdir(root)).filter(name=>name.endsWith('.json'))){const raw=await fs.readFile(path.join(root,name),'utf8');assert.equal(raw.includes(c.token),false,'Token leaked into '+name);const inspect=value=>{if(!value||typeof value!=='object')return;for(const [key,child] of Object.entries(value)){assert.doesNotMatch(key,/token|authorization|cookie|password|secret/i,'Sensitive field in '+name);inspect(child);}};inspect(JSON.parse(raw));}
 console.log(JSON.stringify({status:'passed',cases:cases.length,root,evidenceJsonCredentialAudit:'passed'}));
}catch(e){await persist('failure.json',{error:String(e),stack:e.stack,cases,messages});throw e;}finally{await stop();}
