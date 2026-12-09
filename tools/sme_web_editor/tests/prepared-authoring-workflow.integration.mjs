/** Genuine HTTP/native prepared-audio -> authoring acceptance.
 * Executes production controller/app functions in a DOM/VM harness, NOT a browser.
 * Observes real native subprocesses without modifying their commands or outputs.
 * node prepared-authoring-workflow.integration.mjs FRESH_ROOT TOOL_PINS_JSON
 * python3 prepared-authoring-workflow.oracles.py FRESH_ROOT/report.json
 */
import assert from 'node:assert/strict';
import {makeUI} from './prepared-authoring-dom-harness.mjs';
import {fork,spawn} from 'node:child_process';
import {readFile,writeFile,mkdir,readdir,lstat,cp} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';
assert.equal(process.argv.length,4,'Usage: node prepared-authoring-workflow.integration.mjs FRESH_ROOT PINS_JSON');
const here=path.dirname(fileURLToPath(import.meta.url)),root=path.resolve(process.argv[2]),pinsFile=path.resolve(process.argv[3]);
await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(pinsFile,'utf8')).executables;
const hash=b=>createHash('sha256').update(b).digest('hex'),delay=ms=>new Promise(r=>setTimeout(r,ms));
const persist=(name,value)=>writeFile(path.join(root,name),JSON.stringify(value,null,2)+'\n');
const json=async p=>JSON.parse(await readFile(p,'utf8'));
const contexts=[],events=[],guards=[],preparations=[];
function deadline(p,ms,label){let timer;return Promise.race([p,new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error(label)),ms);})]).finally(()=>clearTimeout(timer));}
async function tree(dir){const rows=[];let bytes=0;async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const f=path.join(d,e.name);assert.ok(e.isDirectory()||e.isFile(),'No links or special files');if(e.isDirectory())await walk(f);else{assert.equal((await lstat(f)).nlink,1);const b=await readFile(f);bytes+=b.length;rows.push([path.relative(dir,f),hash(b)]);}}}await walk(dir);rows.sort((a,b)=>a[0].localeCompare(b[0]));return {sha256:hash(JSON.stringify(rows)),bytes,files:rows};}
async function identities(){const base=path.join(here,'..'),names=(await readdir(base)).filter(n=>/\.(ts|js|css|html|mjs)$/.test(n));for(const n of await readdir(path.join(base,'web')))if(/\.(ts|js|css|html|mjs)$/.test(n))names.push(`web/${n}`);return Object.fromEntries(await Promise.all(names.sort().map(async n=>[n,hash(await readFile(path.join(base,n)))])));}
async function run(args,label){const out=path.join(root,label+'.stdout.log'),err=path.join(root,label+'.stderr.log');let stdout='',stderr='';const child=spawn(args[0],args.slice(1),{stdio:['ignore','pipe','pipe'],detached:true});child.stdout.on('data',b=>{stdout+=b;process.stdout.write(b);});child.stderr.on('data',b=>{stderr+=b;process.stderr.write(b);});const exit=await new Promise((resolve,reject)=>{child.once('error',reject);child.once('exit',(code,signal)=>resolve({code,signal}));});await writeFile(out,stdout);await writeFile(err,stderr);const gone=id=>{try{process.kill(id,0);return false;}catch(e){return e.code==='ESRCH';}};await persist(label+'-process.json',{argv:args,pid:child.pid,...exit,pidAbsent:gone(child.pid),groupAbsent:gone(-child.pid)});assert.equal(exit.code,0,label);assert.ok(gone(child.pid)&&gone(-child.pid),label+' custody');}
for(const role of ['author','preview','runtime','projectV3','runtimeV3','stemCheckV1','prepareWavV1']){const p=pins[role];assert.ok(p,role);const b=await readFile(p.path);assert.equal(hash(b),p.sha256,role);assert.equal(b.subarray(0,4).toString('hex'),'7f454c46');}
const unchangedPins={author:'da8d242a576f39271d85f06e35aa99a347e87e0a2c7ad6ad9a0d56a3f7848a5c',preview:'c381fafe57d7b9d3b9c35bb775c039c8b73794a046ca557117f07c9772b7c4e6',runtime:'a9e9fc358fa0b30d797b27f2d7100731e1bd781806d7ff683d3c4a62c3c94534',projectV3:'098023248eb4fbc71069533823dc67f16f0ac06e31ecd94aca8c24448b1e426e',runtimeV3:'75eb7e78d78801f1455d477d9fa1010c64f6d0a29e6b4b314963079036790007',stemCheckV1:'09d2eccc3bf410893566f38ef75a8685408808e45d6dad519695fc2832efb1f2'};for(const [role,expected] of Object.entries(unchangedPins))assert.equal(pins[role].sha256,expected,role+' compatibility pin');
assert.equal(new Set(Object.values(pins).map(p=>p.sha256)).size,Object.keys(pins).length,'No prep binary substituted for old roles');
const before=await identities(),nativePreparationSourceDirectory=path.resolve(here,'../../sme_wav_preparation'),nativePreparationSourceTree=await tree(nativePreparationSourceDirectory);
await run(['python3',path.join(here,'wav-preparation-workflow.oracles.py'),'--fixtures',path.join(root,'originals')],'generate-fixtures');
const intentionsPath=path.join(root,'originals/intentions.json'),intentions=await json(intentionsPath),intentionsSha256=hash(await readFile(intentionsPath)),originalTree=await tree(path.join(root,'originals'));
const harnessNames=['prepared-authoring-workflow.integration.mjs','prepared-authoring-dom-harness.mjs','prepared-authoring-workflow.oracles.py','wav-preparation-workflow.oracles.py','runtime-export-v3.oracles.py','portable-export-v3.oracles.py','media-update-workflow.oracles.py'];
const harnesses=Object.fromEntries(await Promise.all(harnessNames.map(async n=>[n,hash(await readFile(path.join(here,n)))])));
await mkdir(path.join(root,'frozen-harnesses'));for(const n of harnessNames)await writeFile(path.join(root,'frozen-harnesses',n),await readFile(path.join(here,n)));
await persist('source-freeze.json',{backend:before,pins,pinsFile,pinsFileSha256:hash(await readFile(pinsFile)),intentionsSha256,harnesses,oracleHarnessSha256:harnesses['wav-preparation-workflow.oracles.py'],createdBeforeAnyServer:true,originalTree,nativePreparationSourceDirectory,nativePreparationSourceTree});
const entry=path.join(root,'observed-owner.mjs');
await writeFile(entry,`import cp from 'node:child_process';import {syncBuiltinESMExports} from 'node:module';import {readFile} from 'node:fs/promises';import {readdirSync} from 'node:fs';
const observed=[],original=cp.spawn;cp.spawn=function(command,args,options){const filesAtSpawn=options?.cwd?readdirSync(options.cwd):[];const c=original.call(this,command,args,options);c.once('spawn',()=>{observed.push(c.pid);process.send({nativeSpawn:{pid:c.pid,command,args,cwd:options?.cwd,filesAtSpawn}});});c.once('close',(code,signal)=>process.send({nativeClose:{pid:c.pid,code,signal}}));return c;};syncBuiltinESMExports();
const {startServer}=await import(${JSON.stringify(new URL('../server.ts',import.meta.url).href)});const server=await startServer(JSON.parse(await readFile(process.argv[2],'utf8')));process.send({origin:server.origin,token:server.token,pid:process.pid});
process.on('message',async m=>{if(m==='stop'){await server.close();const absent=observed.map(pid=>{const gone=id=>{try{process.kill(id,0);return false;}catch(e){return e.code==='ESRCH';}};return {pid,pidAbsent:gone(pid),processGroupAbsent:gone(-pid)};});process.send({custody:absent});process.disconnect();}});
`);
async function api(c,url,body,status=body===undefined?200:202){const r=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':c.token,...(body===undefined?{}:{Origin:c.origin,'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(30000)}),value=await r.json();assert.equal(r.status,status,`${c.name} ${url}: ${JSON.stringify(value)}`);return value;}
async function launch(name,options={}){
 const config={workRoot:path.join(root,name),executables:pins,projects:[],recipes:[],...options},configFile=path.join(root,`${name}-config.json`);await writeFile(configFile,JSON.stringify(config)+'\n');
 const child=fork(entry,[configFile],{stdio:['ignore','pipe','pipe','ipc']});let stdout='',stderr='',stopPromise;child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);
 const exited=new Promise(resolve=>child.once('exit',(code,signal)=>resolve({code,signal})));
 const c={name,config,child,pid:child.pid,nativeSpawns:[],nativeCloses:[],custody:[],async stop(){if(stopPromise)return stopPromise;stopPromise=(async()=>{
  let outcome;if(child.exitCode===null&&child.signalCode===null){assert.ok(child.connected,`Lost owner ${child.pid}; preserve work root`);child.send('stop');outcome=await deadline(exited,960000,`Graceful stop ${name} timed out; preserve owner`);}else outcome=await exited;
  await writeFile(path.join(root,`${name}-stdout.log`),stdout);await writeFile(path.join(root,`${name}-stderr.log`),stderr);
  const inventory=await tree(config.workRoot);await persist(`${name}-custody.json`,{spawn:c.nativeSpawns,close:c.nativeCloses,custody:c.custody,ownerExit:outcome,workBytes:inventory.bytes});
  assert.equal(outcome.code,0,`${name}: ${stderr}`);assert.ok(inventory.bytes<256*1024*1024,'Owner budget exceeded');
  assert.deepEqual(c.nativeSpawns.map(x=>x.pid).sort((a,b)=>a-b),c.nativeCloses.map(x=>x.pid).sort((a,b)=>a-b));assert.equal(c.custody.length,c.nativeSpawns.length);assert.ok(c.custody.every(x=>x.pidAbsent&&x.processGroupAbsent),'Native process/group active');
  events.push({event:'stopped',owner:name,pid:c.pid,workBytes:inventory.bytes,nativeSpawns:c.nativeSpawns.length,allNativeClosedAndAbsent:true});await persist('events.json',events);
 })();return stopPromise;}};
 child.on('message',m=>{if(m.nativeSpawn)c.nativeSpawns.push(m.nativeSpawn);if(m.nativeClose)c.nativeCloses.push(m.nativeClose);if(m.custody)c.custody=m.custody;});contexts.push(c);await persist('owners.json',contexts.map(c=>({name:c.name,pid:c.pid,workRoot:c.config.workRoot})));
 const ready=new Promise((resolve,reject)=>{child.on('message',m=>{if(m.origin)resolve(m);});child.once('error',reject);});
 Object.assign(c,await deadline(Promise.race([ready,exited.then(v=>{throw Error(`Owner startup ${name}: ${JSON.stringify(v)} ${stderr}`);})]),30000,`Startup deadline ${name}`));c.instanceId=(await api(c,'/api/recovery')).instanceId;
 events.push({event:'launch',owner:name,pid:c.pid,instanceId:c.instanceId,tokenSha256:hash(c.token)});await persist('events.json',events);return c;
}
async function terminal(c,id,success=true){const end=Date.now()+960000;while(Date.now()<end){const r=await api(c,`/api/operations/${id}`);if(r.status!=='running'&&r.receiptStatus!=='pending'){await persist(`${c.name}-${id}.json`,r);if(success)assert.equal(r.status,'succeeded',JSON.stringify(r));return r;}await delay(50);}throw Error('Operation timeout '+id);}
async function upload(c,data,id,{status=202,extra={},endpoint='/api/audio/prepare-wav'}={}){const r=await fetch(c.origin+endpoint,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/octet-stream','X-Bugu-Request-Id':id,'X-Bugu-Instance-Id':c.instanceId,'X-Bugu-Archive-Sha256':hash(data),'X-Bugu-Archive-Bytes':String(data.length),...extra},body:data,signal:AbortSignal.timeout(30000)}),value=await r.json();assert.equal(r.status,status,`${id}: ${JSON.stringify(value)}`);return value;}
function envelope(request,original){const b=Buffer.from(JSON.stringify(request)),h=Buffer.alloc(12);h.write('BUGUWAV1');h.writeUInt32LE(b.length,8);return Buffer.concat([h,b,original]);}
async function guard(c,data,id,{native=0,status=202,extra={},endpoint,nativeCode}={}){const n=c.nativeSpawns.length,old=await readdir(path.join(c.config.workRoot,'operations')),accepted=await upload(c,data,id,{status,extra,endpoint});let failed=accepted;if(status===202){failed=await terminal(c,accepted.operationId,false);assert.equal(failed.status,'failed',JSON.stringify(failed));for(const key of ['wavPreparation','project','session','publication'])assert.equal(failed[key],undefined); }else assert.deepEqual(await readdir(path.join(c.config.workRoot,'operations')),old);assert.equal(c.nativeSpawns.length-n,native,id);if(nativeCode)assert.ok(failed.diagnostics.some(d=>d.code==='wav_preparation_rejected'&&d.details?.nativeCode===nativeCode&&d.details?.stage==='prepare'&&d.details?.mediaRejected===true));guards.push({id,status,nativeLaunches:native,result:failed});await persist('guards.json',guards);}
async function downloads(c,operation,label){assert.equal(operation.status,'succeeded');assert.equal(operation.receiptStatus,'persisted');for(const key of ['session','project','publication'])assert.equal(operation[key],undefined);const v=operation.wavPreparation;assert.equal(v.recoveryScope,'original-owner-only');assert.equal(v.restoreHandles,'current-server-only');const dir=path.join(root,'downloads',label);await mkdir(dir,{recursive:true});const files={};for(const [kind,item] of Object.entries(v.downloads)){const r=await fetch(c.origin+item.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(r.status,200,`${label} ${kind}`);const b=Buffer.from(await r.arrayBuffer());assert.equal(hash(b),item.sha256);assert.equal(b.length,item.bytes);assert.equal(b.includes(Buffer.from(c.token)),false);const file=path.join(dir,kind==='package'?'preparation.zip':kind==='manifest'?'manifest.json':kind+'.wav');await writeFile(file,b);files[kind]=file;}return files;}
const op=async(c,url,body)=>terminal(c,(await api(c,url,body)).operationId);
const plain=v=>JSON.parse(JSON.stringify(v));
async function until(predicate,label){const end=Date.now()+180000;while(Date.now()<end){if(predicate())return;await delay(20);}throw Error('UI timeout: '+label);}
const recipePath=path.resolve(here,'../../../..','verified-baseline/Bugu-Project-Checkpoint-8e8f9a8/source-recipe/recipe.json');
const recipe=await json(recipePath),baselineStem=recipe.scenes[0].stems[0],baseline=await readFile(path.join(path.dirname(recipePath),baselineStem.path));
const original=intentions.fixtures.find(f=>f.id==='stereo44-pcm24'),raw=await readFile(original.original);
const completed=[];
await persist('authoring-intentions.json',{profiles:['graph-v3','graph-cue-v3'],sceneNames:['Harbor','Dunes','Canopy','Ember'],stemNames:['Pad','Pluck','Pulse','Dust'],mapping:['prepared',...Array(15).fill('licensed-baseline')],updateSound:'sound-1-Pluck',gain:{layer:'layer-0-Pad',from:0,to:-6},original,baselineSha256:hash(baseline),sourceRecipe:recipePath,freezeBeforeServer:true,browserExecution:false});
const frozenAuthoringIntentions=hash(await readFile(path.join(root,'authoring-intentions.json')));
const freeze=await json(path.join(root,'source-freeze.json'));freeze.authoringIntentionsSha256=frozenAuthoringIntentions;freeze.baselineFileSha256=hash(baseline);await persist('source-freeze.json',freeze);
async function prepareUI(h){
 h.file('wav-preparation-file',new File([raw],'stereo44-pcm24.wav',{type:'audio/wav'}));h.input('wav-preparation-license','Synthetic authored analytic stereo 44.1 kHz PCM24 waveform, test use.');h.input('wav-preparation-start','2.000');h.element('wav-preparation-ack').checked=true;h.element('wav-preparation-ack').emit('change');h.element('wav-preparation-form').emit('submit');
 await until(()=>{try{return !!h.element('use-prepared-stems');}catch{return false;}},'genuine preparation');
 const saved=JSON.parse(h.values.get('bugu.editor.wav-preparation'));return saved;
}
async function buildExport(c,s,label){
 const b=await op(c,`/api/sessions/${s.id}/build`,{requestId:label+'-build',expectedRevision:s.revision});s=b.session;
 const e=await op(c,`/api/sessions/${s.id}/export-runtime`,{requestId:label+'-runtime',expectedRevision:s.revision,artifactId:s.artifact.id,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});
 const r=await fetch(c.origin+e.runtimeExport.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(r.status,200);const zip=Buffer.from(await r.arrayBuffer());assert.equal(hash(zip),e.runtimeExport.sha256);await writeFile(path.join(root,label+'-runtime.zip'),zip);
 return {name:label,session:s,build:b,routeAudition:s.artifact.routeAudition,runtimeExport:e.runtimeExport,runtimeZip:path.join(root,label+'-runtime.zip'),render:path.join(c.config.workRoot,'operations',b.id,'render'),bundle:path.join(c.config.workRoot,'operations',b.id,'bundle')};
}
try{
 for(const profile of ['graph-v3','graph-cue-v3']){
  const label=profile==='graph-v3'?'ordinary':'cue',owner=await launch(label+'-create'),h=await makeUI(owner);
  await h.app.showStemCreation();h.input('stem-project-name',label+'-prepared');h.change('stem-profile',profile);
  for(let i=1;i<=4;i++){h.input(`stem-scene-${i}`,['Harbor','Dunes','Canopy','Ember'][i-1]);for(let j=1;j<=4;j++)h.input(`stem-${i}-${j}-name`,['Pad','Pluck','Pulse','Dust'][j-1]);}
  h.file('stem-tray-files',new File([baseline],'licensed-baseline.wav'));const tray0=h.app.getTray()[0];h.input(tray0.declaration.id,baselineStem.license);h.change('stem-1-2-source',tray0.id);
  const originalProjectName=h.element('stem-project-name').value;
  h.click('stem-tray-prepare');const prepPending=await prepareUI(h),preparation=await terminal(owner,prepPending.operationId);const derivedSha=preparation.wavPreparation.nativeManifest.prepared.sha256;
  assert.equal(preparation.wavPreparation.nativeManifest.original.sample_rate_hz,44100);assert.equal(preparation.wavPreparation.nativeManifest.original.channels,2);
  h.click('use-prepared-stems');await until(()=>h.app.getTray().length===2,'prepared tray transfer');
  assert.equal(h.element('stem-project-name').value,originalProjectName);assert.equal(h.element('stem-1-2-source').value,tray0.id);assert.equal(h.element('stem-1-1-source').value,'');
  const prepared=h.app.getTray()[1];assert.equal(hash(Buffer.from(await prepared.file.arrayBuffer())),derivedSha);assert.equal(prepared.license,'');assert.equal(h.requests.some(r=>r.url.includes('/original')||r.url.includes('/package')),false,'No manual original/package retrieval for transfer');
  const savedPreparation=await downloads(owner,preparation,label+'-preparation');
  h.input(prepared.declaration.id,'Canonical prepared derivative, analytic test waveform. Original and conversion proof retained separately.');
  for(let i=0;i<16;i++)h.change(`stem-${Math.floor(i/4)+1}-${i%4+1}-source`,i===0?prepared.id:tray0.id);
  await h.app.createFromStems('check-stems');await until(()=>!h.app.getPending(),'native preflight');assert.match(h.element('stem-check-result').textContent||'',/./);
  await h.app.createFromStems();await until(()=>!!h.app.getSession()&&!h.app.getPending(),'native create');let session=plain(h.app.getSession());
  assert.equal(session.draft.states.flatMap(x=>x.layers).length,16);assert.equal(Boolean(session.draft.cue_timing),profile==='graph-cue-v3');
  const project=path.join(owner.config.workRoot,session.projectLocation),sourceTree=await tree(project);const prov=await json(path.join(project,'source-provenance.json'));assert.equal(prov.sources[0].sha256,derivedSha);assert.ok(prov.sources.slice(1).every(x=>x.sha256===hash(baseline)));
  session=(await op(owner,`/api/sessions/${session.id}/commands`,{requestId:label+'-gain',expectedRevision:session.revision,action:{type:'set-layer-gain',stateId:'Harbor',segmentId:'segment-0-Harbor',layerId:'layer-0-Pad',expectedGainDb:0,gainDb:-6,expectedSourceSha256:session.draft.draft_sha256,expectedPolicySha256:session.draft.policy_sha256}})).session;
  session=(await op(owner,`/api/sessions/${session.id}/save-as`,{requestId:label+'-save',expectedRevision:session.revision,name:label+'-edited'})).session;
  const savedProject=path.join(owner.config.workRoot,session.projectLocation),savedTree=await tree(savedProject),createdBuild=await buildExport(owner,session,label+'-created');session=createdBuild.session;await owner.stop();
  const update=await launch(label+'-update',{recoverFrom:owner.config.workRoot,projects:[{id:'saved',name:'Saved authored project',path:savedProject}]}),disk=(await api(update,'/api/recovery')).diskRecovery;
  const oldURL=preparation.wavPreparation.downloads.derived.url,oldResponse=await fetch(update.origin+oldURL,{headers:{'X-Bugu-Token':update.token}});assert.equal(oldResponse.status,404);await oldResponse.arrayBuffer();

  const opened=await op(update,'/api/sessions',{requestId:label+'-open',projectId:'saved'});let target=opened.session;
  const u=await makeUI(update);u.app.setSession(target);u.app.showMedia();u.change('media-update-sound','sound-1-Pluck');u.input('media-update-name',label+'-updated');
  // Real current-instance restored result is rechecked by the production controller from persisted restore ownership.

  // Mount a fresh UI with an actual restoration entry via current recovery catalog, below.
  u.click('media-update-prepare');
  // Original owner preparation remains available; explicitly restore through the production controller's recovery button.
  const restoreButton=u.element('wav-preparation-recovery').querySelectorAll('button')[0];assert.ok(restoreButton,'Recovery button');restoreButton.emit('click');
  await until(()=>{try{return !!u.element('use-prepared-media');}catch{return false;}},'restored prep UI');
  const restoredPending=JSON.parse(u.values.get('bugu.editor.wav-preparation')),restored=await terminal(update,restoredPending.operationId);
  u.click('use-prepared-media');await until(()=>!u.element('wav-preparation-dialog').open,'media transfer');
  assert.equal(u.element('media-update-sound').value,'sound-1-Pluck');assert.equal(u.element('media-update-name').value,label+'-updated');assert.equal(u.element('media-update-license').value,'');assert.equal(u.element('media-update-ack').checked,false);
  u.input('media-update-license','Canonical prepared derivative; conversion proof separate. Explicit update test declaration.');u.element('media-update-ack').checked=true;await u.app.submitMedia();await until(()=>!u.app.getPending()&&u.app.getSession().projectId!==target.projectId,'media publication');
  const updated=plain(u.app.getSession()),updatedProject=path.join(update.config.workRoot,updated.projectLocation),updatedProv=await json(path.join(updatedProject,'source-provenance.json'));
  assert.deepEqual(updatedProv,prov,'Creation provenance remains historical; current source proof is media ledger');const ledger=await json(path.join(updatedProject,'media-source-ledger.json'));assert.equal(ledger.sources.find(x=>x.sound==='sound-1-Pluck').sha256,derivedSha);for(let i=0;i<16;i++){const row=prov.sources[i],expected=i===1?derivedSha:row.sha256;assert.equal(hash(await readFile(path.join(updatedProject,row.path))),expected);}
  const arrangement=d=>({states:d.states.map(s=>({...s,layers:s.layers.map(l=>({...l,path:undefined}))})),edges:d.edges,route:d.route,cue:d.cue_timing});
  assert.deepEqual(arrangement(updated.draft),arrangement(target.draft));assert.deepEqual(await tree(savedProject),savedTree);assert.deepEqual(await tree(project),sourceTree);
  const updatedBuild=await buildExport(update,updated,label+'-updated');await update.stop();
  completed.push({label,preparation,savedPreparation,preparationRoot:path.join(owner.config.workRoot,'operations',preparation.id),restored,createdBuild,updatedBuild,project,savedProject,updatedProject,derivedSha,sourceTree,savedTree,productionPreparationAndTransferExecuted:true,productionCreateAndUpdateExecuted:true,explicitAssignment:true,manualDownloadReselect:false,oldHandleRejected:true});await persist('completed.json',completed);
 }
 assert.deepEqual(await identities(),before,'Production changed during acceptance; rerun frozen final source');
 for(const [name,expected] of Object.entries(harnesses))assert.equal(hash(await readFile(path.join(here,name))),expected);for(const pin of Object.values(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256);assert.equal(hash(await readFile(path.join(root,'authoring-intentions.json'))),frozenAuthoringIntentions);assert.equal(hash(await readFile(path.join(path.dirname(recipePath),baselineStem.path))),hash(baseline));
 await persist('report.json',{status:'passed',completed,browserExecution:false,physicalListening:false,sourceStable:true,independentPCMOracle:false,pins,originalFixture:original});
}catch(error){await persist('failure.json',{message:String(error),stack:error.stack,completed});throw error;}finally{const cleanup=[];for(const c of contexts)try{await c.stop();cleanup.push({name:c.name,status:'stopped'});}catch(e){cleanup.push({name:c.name,status:'unconfirmed',error:String(e)});}await persist('cleanup.json',cleanup);assert.ok(cleanup.every(c=>c.status==='stopped'));}
