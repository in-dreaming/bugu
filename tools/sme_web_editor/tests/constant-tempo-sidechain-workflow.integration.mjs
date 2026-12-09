/** Bounded real HTTP qualification. Preparation only until coordinator approval.
 * CONFIG NEW_ROOT; two real Add sidechain copies, four offline runtime invocations.
 * Prepared next_bar inputs are true old-author SaveAs copies; no direct authority edits.
 * No retries, browser/device or general checkpoint claim. */
import assert from 'node:assert/strict';
import {fork,execFileSync} from 'node:child_process';
import {once} from 'node:events';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {hash,tree,copyFixture,pin,json} from './constant-tempo-stinger-workflow.helpers.mjs';
import {assertAllWavs} from './stinger-checkpoint-workflow.helpers.mjs';
assert.equal(process.env.BUGU_TEMPO_SIDECHAIN_WEB_APPROVED,'two-add-four-build-v1','Coordinator authorization required');
assert.equal(process.argv.length,4,'CONFIG NEW_ROOT');
const config=await json(path.resolve(process.argv[2])),root=path.resolve(process.argv[3]),pins=config.executables;
assert.deepEqual(config.projects.map(p=>p.bpm),[128,150]);assert.equal(config.fixtureScope,'old-author-next-bar-stable-admission-v1');await fs.mkdir(root,{mode:0o700});
async function pinOracleScript(p){assert.equal(p.sha256,'883c953d9f295cca8bfbfebd58901192cb0bc1519ff3d117a9fd881d1e755526','Reuse the frozen independent oracle without modification');assert.equal(path.basename(p.path),'constant_tempo_stinger_sidechain_pcm_oracle_v1.py');const st=await fs.lstat(p.path);assert.ok(st.isFile()&&!st.isSymbolicLink()&&st.size<=65536);const bytes=await fs.readFile(p.path);assert.equal(hash(bytes),p.sha256);assert.ok(bytes.subarray(0,23).equals(Buffer.from('#!/usr/bin/env python3\n')),'Expected Python script entry');}
const contexts=[],secrets=[],observations=[],oracles=[];let serial=0,runtimeBuilds=0;
const rid=()=>`sidechain-web-${++serial}`;
const scrub=v=>typeof v==='string'?secrets.reduce((t,k)=>t.replaceAll(k,'[redacted]'),v):Array.isArray(v)?v.map(scrub):v&&typeof v==='object'?Object.fromEntries(Object.entries(v).filter(([k])=>!/token|authorization|cookie|password|secret/i.test(k)).map(([k,x])=>[k,scrub(x)])):v;
const persist=(n,v)=>fs.writeFile(path.join(root,n),JSON.stringify(scrub(v),null,2)+'\n');
const editor=fileURLToPath(new URL('../',import.meta.url)),sourceRoot=path.resolve(editor,'../..'),sourceBefore=await tree(editor);
const git=args=>execFileSync('git',args,{cwd:sourceRoot,encoding:'utf8'}).trim();const sourceIdentity={head:git(['rev-parse','HEAD']),tree:git(['rev-parse','HEAD^{tree}'])};assert.deepEqual(sourceIdentity,config.source);assert.equal(git(['diff','--name-only','HEAD']),'','Source must be frozen before this batch');await persist('source-identity-before.json',sourceIdentity);
for(const p of [...Object.values(pins),config.reference])await pin(p);await pinOracleScript(config.oracle);
await persist('intentions.json',{maximumSuccessfulAddCopies:2,maximumOfflineRuntime:4,automaticRetries:0,config,sourceBefore});
const childEntry=path.join(root,'owner.mjs');
await fs.writeFile(childEntry,`import cp from 'node:child_process';import {syncBuiltinESMExports} from 'node:module';import {readFile} from 'node:fs/promises';import {appendFileSync} from 'node:fs';
const ledger=process.argv[2]+'.process-ledger.jsonl';const record=m=>{appendFileSync(ledger,JSON.stringify(m)+'\\n');process.send(m);};
const native=[],spawn=cp.spawn;cp.spawn=function(command,args,options){const p=spawn.call(this,command,args,options);p.once('spawn',()=>{native.push(p.pid);record({spawn:{pid:p.pid,command,args,cwd:options?.cwd}});});p.once('close',(code,signal)=>record({close:{pid:p.pid,code,signal}}));return p;};syncBuiltinESMExports();
const {startServer}=await import(${JSON.stringify(new URL('../server.ts',import.meta.url).href)});const s=await startServer(JSON.parse(await readFile(process.argv[2],'utf8')));record({owner:{pid:process.pid}});process.send({ready:{origin:s.origin,token:s.token,pid:process.pid}});
process.on('message',async m=>{if(m==='stop'){await s.close();const absent=pid=>{if(!Number.isSafeInteger(pid)||pid===0)return true;try{process.kill(pid,0);return false;}catch(e){return e.code==='ESRCH';}};process.send({stopped:native.map(pid=>({pid,processAbsent:absent(pid),groupAbsent:absent(-pid)}))});process.disconnect();}});`);
const absent=pid=>{if(!Number.isSafeInteger(pid)||pid===0)return true;try{process.kill(pid,0);return false;}catch(e){if(e.code==='ESRCH')return true;throw e;}};
const sleep=ms=>new Promise(r=>setTimeout(r,ms));
async function within(promise,ms,label){let timer;try{return await Promise.race([promise,new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error(label)),ms);})]);}finally{clearTimeout(timer);}}
async function launch(name,projects=[],recoverFrom){
 const config={workRoot:path.join(root,name),executables:pins,projects,...(recoverFrom?{recoverFrom}:{})};const configFile=path.join(root,name+'.json');await fs.writeFile(configFile,JSON.stringify(config));
 const child=fork(childEntry,[configFile],{detached:true,stdio:['ignore','pipe','pipe','ipc']}),messages=[],logs=[];
 let resolve,reject;const ready=new Promise((a,b)=>{resolve=a;reject=b;});ready.catch(()=>{});const ended=new Promise(resolve=>child.once('exit',(code,signal)=>resolve({code,signal})));
 const c={name,config,messages,pid:child.pid,pgid:child.pid,closed:false,ready:false,async stop(){
  if(c.closed){if(c.cleanupFailure)throw Error(c.cleanupFailure);return;}
  let failure=null,exit=null,forced=false;const signals=[];
  const signalGroup=(pid,signal)=>{if(!Number.isSafeInteger(pid)||pid<=0)return;try{process.kill(-pid,signal);signals.push({pgid:pid,signal});}catch(e){if(e.code!=='ESRCH')throw e;}};
  try{if(child.exitCode===null&&child.signalCode===null){if(c.ready&&child.connected)child.send('stop');else throw Error('Owner never became ready');}exit=await within(ended,30000,'Owner graceful cleanup timeout');if(exit.code!==0||exit.signal!==null)throw Error('Owner exit was not graceful');assert.ok(messages.some(m=>m.stopped&&m.stopped.every(p=>p.processAbsent&&p.groupAbsent)));}
  catch(error){failure=String(error);forced=true;signalGroup(c.pid,'SIGTERM');try{exit=await within(ended,5000,'Owner TERM deadline');}catch{signalGroup(c.pid,'SIGKILL');try{exit=await within(ended,5000,'Owner KILL deadline');}catch(e){failure+='; '+String(e);}}}
  if(!absent(-c.pgid)){forced=true;failure=failure||'Owner group survived leader exit';signalGroup(c.pid,'SIGTERM');await sleep(1000);if(!absent(-c.pgid))signalGroup(c.pid,'SIGKILL');const until=Date.now()+5000;while(Date.now()<until&&!absent(-c.pgid))await sleep(25);}
  // Owner is joined before reading its durable spawn ledger. Detached native groups
  // survive owner signals, so inspect every recorded native group, including closed leaders.
  let ledger=[];try{const text=await fs.readFile(configFile+'.process-ledger.jsonl','utf8');assert.ok(!text||text.endsWith('\n'),'Truncated owner ledger');ledger=text.trim()?text.trim().split('\n').map(JSON.parse):[];}catch(e){if(e.code!=='ENOENT'){failure=(failure||'')+'; ledger '+String(e);}else if(messages.some(m=>m.spawn)){failure=(failure||'')+'; missing durable native ledger';}}
  const outstanding=new Set(ledger.filter(row=>row.spawn).map(row=>row.spawn.pid)); // close is leader exit, not proof its process group is empty
  for(const pid of outstanding){if(!absent(-pid)){forced=true;failure=failure||'Native group survived owner shutdown';signalGroup(pid,'SIGTERM');}}
  if([...outstanding].some(pid=>!absent(-pid)))await sleep(1000);
  for(const pid of outstanding)if(!absent(-pid))signalGroup(pid,'SIGKILL');
  const deadline=Date.now()+5000;while(Date.now()<deadline&&[...outstanding].some(pid=>!absent(pid)||!absent(-pid)))await sleep(25);
  const native=ledger.filter(x=>x.spawn).map(x=>({pid:x.spawn.pid,processAbsent:absent(x.spawn.pid),groupAbsent:absent(-x.spawn.pid)}));
  const cleanup={owner:{pid:c.pid,pgid:c.pgid,exit,processAbsent:absent(c.pid),groupAbsent:absent(-c.pgid)},native,forced,signals,domainCleanupProven:!forced&&!failure&&messages.some(m=>m.stopped),failure};
  if(!cleanup.owner.processAbsent||!cleanup.owner.groupAbsent||native.some(p=>!p.processAbsent||!p.groupAbsent))failure=(failure||'')+'; process or group remains';
  c.closed=true;c.cleanupFailure=failure;await fs.writeFile(path.join(root,name+'.log'),scrub(Buffer.concat(logs).toString()));await persist(name+'-processes.json',messages);await persist(name+'-cleanup.json',{...cleanup,failure});if(failure)throw Error(failure);
 }};contexts.push(c); // registration precedes any await/readiness failure
 child.stdout.on('data',b=>logs.push(b));child.stderr.on('data',b=>logs.push(b));child.on('message',m=>{if(m.ready)resolve(m.ready);else messages.push(m);});child.once('error',reject);child.once('exit',(code,signal)=>reject(Error(`Owner exited before readiness: ${code}/${signal}`)));
 await persist('owner-ledger.json',contexts.map(x=>({name:x.name,pid:x.pid,pgid:x.pgid,ready:x.ready,closed:x.closed})));
 const started=await within(ready,30000,'Owner startup timeout');Object.assign(c,started,{ready:true});secrets.push(started.token);await persist('owner-ledger.json',contexts.map(x=>({name:x.name,pid:x.pid,pgid:x.pgid,ready:x.ready,closed:x.closed})));c.instanceId=(await api(c,'/api/recovery')).instanceId;return c;
}
const headers=c=>({'X-Bugu-Token':c.token,Origin:c.origin});
async function api(c,url,body,status=body===undefined?200:202){const r=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{...headers(c),'Content-Type':'application/json'},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(30000)});const v=await r.json();assert.ok((Array.isArray(status)?status:[status]).includes(r.status),JSON.stringify(v));return v;}
async function terminal(c,id){const end=Date.now()+300000;while(Date.now()<end){const v=await api(c,'/api/operations/'+id);if(v.status!=='running'&&v.receiptStatus!=='pending'){await persist('operation-'+id+'.json',v);assert.equal(v.status,'succeeded',JSON.stringify(v));return v;}await new Promise(r=>setTimeout(r,40));}throw Error('Operation deadline; do not retry');}
const operation=async(c,url,body)=>terminal(c,(await api(c,url,{requestId:rid(),...body})).operationId);
const bound=s=>({expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});
const command=async(c,s,action)=>(await operation(c,`/api/sessions/${s.id}/commands`,{expectedRevision:s.revision,action:{...action,...(['undo','redo'].includes(action.type)?{}:bound(s))}})).session;
const spawns=c=>c.messages.filter(x=>x.spawn).length;
async function rejected(c,url,body,status){const n=spawns(c),before=await fs.readdir(path.join(c.config.workRoot,'operations'));const value=await api(c,url,body,status);assert.equal(spawns(c),n);assert.deepEqual(await fs.readdir(path.join(c.config.workRoot,'operations')),before);observations.push({rejected:url,status,value});}
async function download(c,a,label){const r=await fetch(c.origin+a.url,{headers:headers(c),signal:AbortSignal.timeout(30000)});assert.equal(r.status,200);const b=Buffer.from(await r.arrayBuffer());assert.equal(hash(b),a.sha256);assert.equal(b.length,a.bytes);await fs.writeFile(path.join(root,label),b);return b;}
async function rejectedOperation(c,url,body,code){const n=spawns(c),accepted=await api(c,url,body);const end=Date.now()+30000;while(Date.now()<end){const op=await api(c,'/api/operations/'+accepted.operationId);if(op.status!=='running'&&op.receiptStatus!=='pending'){await persist('expected-rejection-'+op.id+'.json',op);assert.equal(op.status,'failed');assert.ok(op.diagnostics.some(d=>d.code===code));assert.equal(spawns(c),n);return;}await new Promise(r=>setTimeout(r,25));}throw Error('Rejection did not settle');}
async function external(label,command,args,cwd){
 assert.ok(oracles.length<8);const {spawn}=await import('node:child_process');const child=spawn(command,args,{cwd,detached:true,stdio:['ignore','pipe','pipe']}),rec={label,command,args,pid:child.pid,closed:false};oracles.push(rec);let out='',err='',timer,kill,launchError=null;
 const ended=new Promise(resolve=>{child.once('error',error=>{launchError=String(error);});child.once('close',(code,signal)=>resolve([code,signal]));});child.stdout.on('data',x=>out+=x);child.stderr.on('data',x=>err+=x);
 const signal=s=>{if(Number.isSafeInteger(child.pid)&&child.pid>0)try{process.kill(-child.pid,s);}catch(e){if(e.code!=='ESRCH')throw e;}};
 try{
  timer=setTimeout(()=>{rec.timedOut=true;signal('SIGTERM');kill=setTimeout(()=>signal('SIGKILL'),5000);},300000);
  await persist('independent-processes.json',oracles);
  [rec.code,rec.signal]=await within(ended,311000,'Independent child cleanup deadline');rec.closed=true;assert.equal(launchError,null);assert.equal(rec.code,0,err);assert.equal(rec.signal,null);assert.ok(!rec.timedOut);assert.ok(absent(child.pid)&&absent(-child.pid));rec.processAndGroupAbsent=true;
 }finally{
  clearTimeout(timer);clearTimeout(kill);
  if(!rec.closed||!absent(-child.pid)){
   rec.forced=true;signal('SIGTERM');try{[rec.code,rec.signal]=await within(ended,5000,'Independent TERM deadline');rec.closed=true;}catch{signal('SIGKILL');try{[rec.code,rec.signal]=await within(ended,5000,'Independent KILL deadline');rec.closed=true;}catch(error){rec.cleanupError=String(error);}}
   if(!absent(-child.pid)){signal('SIGKILL');const until=Date.now()+5000;while(Date.now()<until&&!absent(-child.pid))await sleep(25);}
   rec.processAndGroupAbsent=absent(child.pid)&&absent(-child.pid);
  }
  await fs.writeFile(path.join(cwd,label+'.stdout.log'),out);await fs.writeFile(path.join(cwd,label+'.stderr.log'),err);await persist('independent-processes.json',oracles);
  assert.ok(!rec.forced&&rec.closed&&rec.processAndGroupAbsent,'Independent forced cleanup is not successful qualification');
 }
}
function controls(s,gain,enabled){return {type:'set-fixed-sidechain',expectedDefinition:s.draft.fixed_sidechain.definition,musicGainDb:gain,sidechainEnabled:enabled};}
async function build(c,s,p,index){
 assert.ok(++runtimeBuilds<=4);const op=await operation(c,`/api/sessions/${s.id}/build`,{expectedRevision:s.revision,triggerAtFrame:p.triggerAtFrame});assert.equal(op.artifact.constantTempoStingerSidechain.schema,'bugu.sme.constant-tempo-stinger-sidechain-artifact/v1');assert.equal(op.artifact.constantTempoStingerSidechain.bpm,p.bpm);
 const label=`${p.bpm}-${index}`,base=path.join(c.config.workRoot,'operations',op.id),work=path.join(root,label+'-independent');await fs.mkdir(work);const reference=path.join(work,'reference'),route=path.join(work,'route.json'),report=path.join(work,'oracle.json');await fs.writeFile(route,JSON.stringify(s.draft.route.state_ids));
 await external('reference',config.reference.path,['--bank',path.join(base,'bundle','scene','bank.smebank'),'--expected-bpm',String(p.bpm),'--output-dir',reference],work);
 await external('oracle',config.python,[''+config.oracle.path,'--bundle',path.join(base,'bundle'),'--project',path.join(base,'input-project'),'--render',path.join(base,'render'),'--reference',reference,'--expected-route',route,'--expected-bpm',String(p.bpm),'--expect-gain-db',String(p.expectedGainDb),'--expect-enabled',String(p.enabledOrder[index]),'--report',report],work);
 const inputRoot=path.join(base,'input-project'),inputTree=await tree(inputRoot),inputText=await fs.readFile(path.join(inputRoot,'project.toml'),'utf8'),sidechain=await fs.readFile(path.join(base,'bundle','sidechain.json'),'utf8');const definition=JSON.parse(sidechain);assert.equal(definition.sidechain_enabled,p.enabledOrder[index]);const token=JSON.stringify(sidechain);assert.equal(inputText.split(token).length,2,'Exactly one serialized sidechain metadata value');const pairInput={sourceExceptSidechainValue:inputText.replace(token,'__FIXED_SIDECHAIN_VALUE__'),sidechainExceptEnabled:{...definition,sidechain_enabled:false},retained:inputTree.files.filter(f=>f.path!=='project.toml'&&f.path!=='source-provenance-v3.json'&&!f.path.startsWith('.sme-v3-history/'))};await persist(label+'-pair-input.json',pairInput);
 const q=await json(report);assert.equal(q.result,'passed');assert.equal(q.metrics.mismatched_samples,0);assert.equal(q.overlay_frames,JSON.parse(s.draft.stinger_overlay.definition).frames);assert.equal(q.metrics.compared_fade_frames,48000);assert.ok(q.proof.overlay_fade_intersection_frames>0);assert.equal(q.proof.pcm_tolerance,0.00006);assert.equal(q.music_gain_db,p.expectedGainDb);assert.equal(q.sidechain_enabled,p.enabledOrder[index]);assert.equal((await json(path.join(base,'bundle','envelope.json'))).trigger_at_frame,p.triggerAtFrame);await download(c,op.artifact,label+'.wav');return {session:op.session,report:q,pairInput};
}
let summary={status:'running',scope:'real-http-add-independent-constant-tempo-stinger-sidechain'};
try{
 for(const p of config.projects){
  assert.equal(p.triggerAtFrame,2048);assert.equal(p.expectedGeneration,1);assert.deepEqual(Object.fromEntries((await tree(p.preparation.sourcePath)).files.map(f=>[f.path,f.sha256])),p.preparation.sourceFiles);
  const copied=await copyFixture(p.path,path.join(root,'fixture-'+p.bpm));for(const f of copied.before.files)assert.equal(f.sha256,p.fixtureSha256[f.path]);assert.equal(copied.before.files.length,Object.keys(p.fixtureSha256).length);
  const c=await launch('owner-'+p.bpm,[{id:'original',name:'Saved Stinger '+p.bpm,path:copied.target}]);let original=(await operation(c,'/api/sessions',{projectId:'original'})).session;assert.equal(original.draft.dirty,false);assert.equal(original.draft.generation,p.expectedGeneration);assert.equal(JSON.parse(original.draft.stinger_overlay.definition).sync,'next_bar');assert.equal(original.draft.fixed_sidechain,undefined);
  const body={requestId:rid(),instanceId:c.instanceId,name:'Sidechain copy '+p.bpm,expectedRevision:original.revision,expectedDraftSha256:original.draft.draft_sha256,expectedPlanSha256:original.draft.plan_sha256,musicGainDb:-3,sidechainEnabled:p.bpm===150,acknowledged:true},url=`/api/sessions/${original.id}/stinger-sidechain-attach`;
  await rejected(c,url,{...body,requestId:rid(),acknowledged:false},[400,409]);await rejected(c,url,{...body,requestId:rid(),expectedRevision:original.revision+1},409);await rejected(c,url,{...body,requestId:rid(),expectedDraftSha256:'0'.repeat(64)},409);
  const accepted=await api(c,url,body),added=await terminal(c,accepted.operationId);let s=added.session;assert.equal(added.publication.registered,true);assert.notEqual(s.projectId,original.projectId);assert.equal(s.id,original.id);assert.equal(s.draft.constant_tempo_stinger_sidechain_edit.schema,'bugu.sme.constant-tempo-stinger-sidechain-edit/v1');assert.equal(s.draft.constant_tempo_stinger_edit,undefined);assert.equal(s.draft.generation,0);assert.equal(s.draft.document_revision,1);assert.equal(s.draft.saved_revision,1);assert.equal(s.actionCount,0);assert.equal(s.draft.can_undo,false);assert.equal(s.draft.can_redo,false);
  for(const k of ['states','edges','initial_state','author_layout','constant_tempo','policy_sha256','stinger_overlay'])assert.deepEqual(s.draft[k],original.draft[k],k);
  const fresh=path.join(c.config.workRoot,'operations',added.id,'stinger-sidechain-attach-project'),overlay=JSON.parse(s.draft.stinger_overlay.definition);await assertAllWavs(copied.target,fresh,[...p.sceneRelativePaths,overlay.source_path]);assert.deepEqual((await json(path.join(fresh,'.sme-v3-history/journal.json'))).generations,[]);const n=spawns(c);assert.deepEqual(await api(c,url,body),accepted);assert.equal(spawns(c),n);await rejected(c,url,{...body,name:'same-ID different body'},409);await persist('created-'+p.bpm+'.json',{original,added,fresh});
  const pair=[],pairInputs=[];
  for(let index=0;index<2;index++){
   const before=s;s=await command(c,s,controls(s,p.expectedGainDb,p.enabledOrder[index]));const edited=structuredClone(s);
   if(index===0){s=await command(c,s,{type:'undo'});assert.equal(s.draft.draft_sha256,before.draft.draft_sha256);s=await command(c,s,{type:'redo'});assert.equal(s.draft.draft_sha256,edited.draft.draft_sha256);}
   await rejectedOperation(c,`/api/sessions/${s.id}/build`,{requestId:rid(),expectedRevision:s.revision,triggerAtFrame:p.triggerAtFrame},'unsaved_draft');
   const saved=await operation(c,`/api/sessions/${s.id}/save-as`,{expectedRevision:s.revision,name:`Sidechain ${p.bpm} ${index}`});s=saved.session;await assertAllWavs(copied.target,path.join(c.config.workRoot,saved.project.location),[...p.sceneRelativePaths,overlay.source_path]);const hash=s.draft.draft_sha256;s=(await operation(c,'/api/sessions',{projectId:s.projectId})).session;assert.equal(s.draft.draft_sha256,hash);assert.equal(s.draft.dirty,false);const d=JSON.parse(s.draft.fixed_sidechain.definition);assert.equal(d.music_gain_db,p.expectedGainDb);assert.equal(d.sidechain_enabled,p.enabledOrder[index]);assert.equal(s.draft.stinger_overlay.definition,original.draft.stinger_overlay.definition);const output=await build(c,s,p,index);s=output.session;pair.push(output.report);pairInputs.push(output.pairInput);
  }
  assert.deepEqual(pairInputs[0],pairInputs[1],'Pair input differs beyond enabled flag and explicit history/authority exclusions');
  const off=pair.find(q=>!q.sidechain_enabled),on=pair.find(q=>q.sidechain_enabled);assert.equal(off.metrics.compressed_frames,0);assert.ok(on.metrics.compressed_frames>0);assert.notEqual(off.wav_sha256,on.wav_sha256);assert.equal(off.overlay_onset,on.overlay_onset);assert.equal(off.overlay_terminal,on.overlay_terminal);
  await rejected(c,`/api/sessions/${s.id}/export`,{requestId:rid(),expectedRevision:s.revision,artifactId:s.artifact.id,...bound(s)},409);
  await rejected(c,`/api/sessions/${s.id}/stinger-checkpoint`,{requestId:rid(),instanceId:c.instanceId,name:'unsupported checkpoint',expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true},409);
  const expected=s;await c.stop();const restart=await launch('restarted-'+p.bpm,[],c.config.workRoot);const recovery=await api(restart,'/api/recovery');assert.ok(recovery.diskRecovery.candidates.some(x=>x.id===expected.id&&!x.blocked));s=(await operation(restart,'/api/recovery/restore',{candidateId:expected.id})).session;assert.equal(s.draft.draft_sha256,expected.draft.draft_sha256);assert.equal(s.artifact,null);s=await command(restart,s,{type:'set-node-position',stateId:s.draft.states[0].id,x:550,y:260});assert.equal(s.draft.dirty,true);await restart.stop();assert.deepEqual(await tree(copied.source),copied.before);assert.deepEqual(await tree(copied.target),copied.before);assert.deepEqual(Object.fromEntries((await tree(p.preparation.sourcePath)).files.map(f=>[f.path,f.sha256])),p.preparation.sourceFiles);
  const launches=c.messages.filter(x=>x.spawn).map(x=>x.spawn);assert.equal(launches.length,32,'Exact owner native-call budget');assert.equal(restart.messages.filter(x=>x.spawn).length,4,'Restore read/preview and layout read/preview');assert.equal(launches.filter(x=>x.command===pins.constantTempoStingerSidechainProjectV1.path&&x.args.includes('save')).length,2);assert.equal(launches.filter(x=>x.command===pins.constantTempoStingerSidechainPublisherV1.path).length,2);assert.equal(launches.filter(x=>x.command===pins.constantTempoStingerSidechainAttachV1.path&&x.args.includes('--check-only')).length,1);assert.equal(launches.filter(x=>x.command===pins.constantTempoStingerSidechainRuntimeV1.path).length,2);assert.equal(launches.filter(x=>x.command===pins.constantTempoStingerSidechainAttachV1.path&&x.args.includes('--output-dir')).length,1);observations.push({bpm:p.bpm,addCopies:1,builds:2,originalTreeUnchanged:true,all17WavsUnchanged:true,pair,freshOwnerRestoredAndEdited:true});await persist('observations.json',observations);
 }
 assert.equal(runtimeBuilds,4);assert.equal(oracles.filter(x=>x.label==='reference').length,4);assert.equal(oracles.filter(x=>x.label==='oracle').length,4);assert.equal(contexts.flatMap(c=>c.messages.filter(m=>m.spawn)).length,72);assert.deepEqual({head:git(['rev-parse','HEAD']),tree:git(['rev-parse','HEAD^{tree}'])},sourceIdentity);assert.equal(git(['diff','--name-only','HEAD']),'');await persist('source-identity-after.json',sourceIdentity);await persist('call-counts.json',{serverNative:72,independentReference:4,independentOracle:4,totalChildLaunches:80,owners:contexts.map(c=>({name:c.name,native:c.messages.filter(m=>m.spawn).length})),ownerProcesses:4});assert.deepEqual(await tree(editor),sourceBefore);for(const p of [...Object.values(pins),config.reference])await pin(p);await pinOracleScript(config.oracle);summary={...summary,status:'passed',addCopies:2,saveAs:4,runtimeBuilds,reference:4,oracle:4};
}catch(error){summary={...summary,status:'failed',error:String(error),stack:error.stack};process.exitCode=1;}finally{for(const c of contexts)try{await c.stop();}catch(error){summary={...summary,status:'failed',cleanupError:String(error)};process.exitCode=1;}await persist('summary.json',summary);}
