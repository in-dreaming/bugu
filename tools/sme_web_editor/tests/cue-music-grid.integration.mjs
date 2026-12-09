/** Real Cue music-coordinate HTTP/native qualification with independent PCM oracle.
 * No native source, DSP, browser, device or Live qualification is claimed. */
import assert from 'node:assert/strict';
import {fork,execFile} from 'node:child_process';
import {once} from 'node:events';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {fileURLToPath} from 'node:url';
import {scanTree} from '../safety.ts';
import {validateMediaCatalog} from '../web/media_catalog.ts';
assert.equal(process.argv.length,4,'Usage: cue-music-grid.integration.mjs NEW_ROOT CONFIG_JSON');
const root=path.resolve(process.argv[2]);await fs.mkdir(root,{mode:0o700});
const config=JSON.parse(await fs.readFile(process.argv[3],'utf8')),pins=config.executables,fixtures={ordinary:config.project};
const hash=b=>createHash('sha256').update(b).digest('hex'),delay=()=>new Promise(r=>setTimeout(r,20));
const secrets=[];
const scrub=v=>typeof v==='string'?secrets.reduce((t,key)=>t.replaceAll(key,'[redacted]'),v):Array.isArray(v)?v.map(scrub):v&&typeof v==='object'?Object.fromEntries(Object.entries(v).filter(([k])=>!/token|authorization|cookie|password|secret/i.test(k)).map(([k,x])=>[k,scrub(x)])):v;
const persist=(n,v)=>fs.writeFile(path.join(root,n),JSON.stringify(scrub(v),null,2)+'\n');
const identities={};for(const [role,pin] of Object.entries(pins)){assert.equal(hash(await fs.readFile(pin.path)),pin.sha256);identities[role]=pin;}
const contexts=[],events=[],catalogs=[],auditions=[],rejections=[];
const sourceFiles=['server.ts','contracts.ts','web/app.ts','web/exit_cue_music_grid.ts','web/source_waveform.ts','tests/cue-music-grid.integration.mjs'];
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

const {isExitCueMusicProfile,musicToExitCueTick,exitCueTickToMusic,proposeMusicGridExitCue}=await import('../web/exit_cue_music_grid.ts');
const builds=[],positions=[];let summary={status:'running',nativeIdentity:config.nativeIdentity,limits:['Offline native PCM, no Live/device/performance claim','HTTP uses exact helper outputs; browser gesture qualification separate']};
try{
 assert.equal(hash(await fs.readFile(config.oracle.path)),config.oracle.sha256);
 const original=path.join(root,'original');await fs.cp(config.project,original,{recursive:true,errorOnExist:true});const seal=await scanTree(original,20*1024*1024);
 let c=await launch('owner',[{id:'cue',name:'Synthetic Cue',path:original}]),s=(await op(c,'/api/sessions',{projectId:'cue',requestId:'open'})).session;
 assert.ok(isExitCueMusicProfile(s.draft));const first=s.draft.initial_state;
 const cue=()=>s.draft.cue_timing.states.find(q=>q.state===first);
 async function edit(tick){const q=cue();s=await command(c,s,'set-exit-cue',{stateId:q.state,segmentId:q.segment,cueId:q.cue,expectedTick:q.tick,tick});assert.equal(cue().tick,tick);assert.equal(cue().frame,tick*25);}
 async function saveBuild(label){
  const saved=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:'save-'+label,expectedRevision:s.revision,name:'Cue '+label});s=saved.session;
  const project=path.join(c.config.workRoot,'operations',saved.id,'saved-project'),expectedHash=s.draft.draft_sha256;
  s=(await op(c,'/api/sessions',{projectId:s.projectId,requestId:'reopen-'+label})).session;assert.equal(s.draft.draft_sha256,expectedHash);
  const built=await op(c,`/api/sessions/${s.id}/build`,{requestId:'build-'+label,expectedRevision:s.revision});s=built.session;assert.ok(built.artifact);
  const dir=path.join(c.config.workRoot,'operations',built.id),route=path.join(root,label+'-route.json');await fs.writeFile(route,JSON.stringify(s.draft.route.state_ids));
  const args=['--bundle',path.join(dir,'bundle'),'--project',path.join(dir,'input-project'),'--output-dir',path.join(dir,'render'),'--report',path.join(root,label+'-oracle.json'),'--expected-route',route,'--expected-state-track-counts',s.draft.states.map(st=>st.layers.length).join(','),'--expected-exit-ticks',s.draft.cue_timing.states.map(q=>q.tick).join(',')];
  const run=await new Promise(resolve=>execFile(config.oracle.path,args,{timeout:120000,maxBuffer:1024*1024},(error,stdout,stderr)=>resolve({error,stdout,stderr})));
  await fs.writeFile(path.join(root,label+'-oracle.stdout.log'),run.stdout);await fs.writeFile(path.join(root,label+'-oracle.stderr.log'),run.stderr);
  const record={label,args,exitCode:run.error?.code??0,source:s.draft.draft_sha256,expectedTicks:s.draft.cue_timing.states.map(q=>q.tick),artifact:built.artifact};builds.push(record);await persist('builds.json',builds);assert.equal(run.error,null,run.stderr);
  const oracle=JSON.parse(await fs.readFile(path.join(root,label+'-oracle.json'),'utf8'));assert.equal(oracle.result,'passed');assert.equal(oracle.expected_exit_ticks_verified,true);
  const r=await fetch(c.origin+built.artifact.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(r.status,200);assert.equal(hash(Buffer.from(await r.arrayBuffer())),built.artifact.sha256);
  return project;
 }
 // Pure proposals must not create commands or mutate durable/session state.
 const before=s.draft.draft_sha256,ops=events.length;const tick=musicToExitCueTick({bar:1,beat:4,tickWithinBeat:121});assert.equal(tick,3001);assert.deepEqual(exitCueTickToMusic(tick),{bar:1,beat:4,tickWithinBeat:121});
 const grid=proposeMusicGridExitCue(95000,384000,'quarter');assert.equal(grid.tick,3840);assert.equal(grid.frame,96000);
 assert.throws(()=>musicToExitCueTick({bar:1,beat:3,tickWithinBeat:959}));assert.throws(()=>musicToExitCueTick({bar:2,beat:1,tickWithinBeat:769}));assert.throws(()=>proposeMusicGridExitCue(120000,384000,'quarter'));assert.equal(events.length,ops);assert.equal(s.draft.draft_sha256,before);positions.push({manualTick:tick,manual:exitCueTickToMusic(tick),grid,invalidInputsRejected:true});
 await edit(tick);const edited=s.draft.draft_sha256;s=await command(c,s,'undo');assert.equal(cue().tick,3840);s=await command(c,s,'redo');assert.equal(cue().tick,3001);assert.equal(s.draft.draft_sha256,edited);
 await saveBuild('manual-3001');
 for(const invalid of [2879,4609]){const q=cue(),snapshot=structuredClone(s);const denied=await api(c,`/api/sessions/${s.id}/commands`,{requestId:'reject-'+invalid,expectedRevision:s.revision,action:{type:'set-exit-cue',stateId:q.state,segmentId:q.segment,cueId:q.cue,expectedTick:q.tick,tick:invalid,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}},400);assert.ok(denied.error);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),snapshot);}
 await edit(grid.tick);const savedProject=await saveBuild('quarter-3840');assert.notEqual(builds[0].artifact.sha256,builds[1].artifact.sha256);
 const oldPid=c.pid;await c.stop();c=await launch('restarted',[{id:'saved',name:'Fresh process saved Cue',path:savedProject}]);assert.notEqual(c.pid,oldPid);s=(await op(c,'/api/sessions',{projectId:'saved',requestId:'fresh-open'})).session;assert.equal(cue().tick,3840);assert.ok(isExitCueMusicProfile(s.draft));
 assert.deepEqual(await scanTree(original,20*1024*1024),seal);assert.deepEqual(await sourceHashes(),beforeSource);
 summary={...summary,status:'passed',positions,builds:builds.length,independentPcmOracles:2,originalUnchanged:true,manualExactNonGrid3001:true,beatGrid3840:true,undoRedoSaveReopen:true,freshProcessReopen:true,boundaryInvalidRejected:true};
}catch(e){summary={...summary,status:'failed',error:String(e),stack:e.stack};throw e;}
finally{for(const c of contexts)await c.stop();summary.nativeCalls=contexts.map(c=>({owner:c.name,spawn:c.messages.filter(m=>m.spawn).length,close:c.messages.filter(m=>m.close).length,closed:c.closed,shutdown:c.messages.find(m=>m.stopped)?.stopped}));for(const row of summary.nativeCalls)assert.equal(row.spawn,row.close);await persist('summary.json',summary);await persist('events.json',events);await persist('source-after.json',await sourceHashes());}
console.log(JSON.stringify(summary));
