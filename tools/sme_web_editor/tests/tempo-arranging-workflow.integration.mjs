/** Explicit constant-tempo HTTP/native workflow. PREPARATION ONLY until authorized.
 * Usage: PRODUCT_EDITOR_ROOT=/absolute/editor node tempo-arranging-workflow.integration.mjs FRESH_ROOT PINS_JSON RETAINED_PREPARATION_ROOT FROZEN_COUNTS_JSON
 * PRODUCT_EDITOR_ROOT defaults to the adjacent editor; may point at a relocated kit editor.
 * PRODUCT_NATIVE_SOURCE_ROOT optionally names the native source directory to seal.
 * For a source-free relocated kit, set it to /absolute/repo/tools/sme_authoring;
 * otherwise it defaults to ../sme_authoring relative to PRODUCT_EDITOR_ROOT.
 * Real workspace_core init/start APIs, HTTP operations, no injected server dependencies.
 * Retained prepared input identity is checked before any invocation.
 * Build-render PCM oracles and fresh runtime consumers require separate frozen 8-call execution.
 * Expectations are authored and sealed BEFORE any server or native invocation.
 * No production validation helpers, fake executables, fixture graph reuse or browser claims.
 */
import assert from 'node:assert/strict';
import {fork} from 'node:child_process';
import {readFile,writeFile,mkdir,readdir} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath,pathToFileURL} from 'node:url';
import {createHash,randomUUID} from 'node:crypto';


assert.equal(process.argv.length,6,'FRESH_ROOT PINS_JSON RETAINED_PREPARATION_ROOT FROZEN_COUNTS_JSON');
const here=path.dirname(fileURLToPath(import.meta.url)),root=path.resolve(process.argv[2]);
const editorRoot=path.resolve(process.env.PRODUCT_EDITOR_ROOT||path.join(here,'..'));
process.umask(0o077);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(process.argv[3],'utf8')).executables;
const inputRoot=path.resolve(process.argv[4]);
const budget=JSON.parse(await readFile(process.argv[5],'utf8')),counts=budget.operations;
const hash=b=>createHash('sha256').update(b).digest('hex'),delay=ms=>new Promise(r=>setTimeout(r,ms));
const persist=(name,value)=>writeFile(path.join(root,name),JSON.stringify(value,null,2)+'\n');
const json=async file=>JSON.parse(await readFile(file,'utf8'));
const httpPayloads=[],commandPayloads=[];const contexts=[],events=[],builds=[],profiles=[],checkpoints=[],operationCounts=[];
function deadline(p,ms,label){let timer;return Promise.race([p,new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error(label)),ms);})]).finally(()=>clearTimeout(timer));}
async function tree(dir){const rows=[];let bytes=0;async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const f=path.join(d,e.name);assert.ok(e.isDirectory()||e.isFile(),'No links or special files');if(e.isDirectory())await walk(f);else{const b=await readFile(f);bytes+=b.length;rows.push([path.relative(dir,f),hash(b)]);}}}await walk(dir);rows.sort((a,b)=>a[0].localeCompare(b[0]));return {sha256:hash(JSON.stringify(rows)),bytes,files:rows};}
async function identities(){const base=editorRoot,names=(await readdir(base)).filter(n=>/\.(ts|js|css|html|mjs)$/.test(n));for(const n of await readdir(path.join(base,'web')))if(/\.(ts|js|css|html|mjs)$/.test(n))names.push(`web/${n}`);return Object.fromEntries(await Promise.all(names.sort().map(async n=>[n,hash(await readFile(path.join(base,n)))])));}

assert.equal(budget.schema,'bugu.sme.tempo-arranging-execution-budget/v1');
assert.equal(budget.automaticRetries,0);assert.equal(budget.maximumNativeInvocations,90);assert.equal(budget.unexpectedFailureBudget,0);
const exactCounts={create:5,command:1,'draft-audition':3,'save-as':3,restore:1,'build-custom':3,'inspect-build':1,'inspect-runtime':0,export:0,'export-runtime':0,import:1};
assert.deepEqual(counts,exactCounts);assert.equal(budget.productionNativeInvocations,61);
// Source-derived budget: create=preflight/create/init/read/preview; each command
// previews once; draft and saved custom-route builds both preview/build/render.
// SaveAs=save/verified-preview/reopen-preview; recovery=restore/custom/inspect.
const exactOwners=[{bpm:128,create:24,recovery:5,import:1,authorActions:13},{bpm:150,create:25,recovery:5,import:1,authorActions:14}];
assert.deepEqual(budget.owners,exactOwners);
for(const owner of exactOwners){
 assert.equal(owner.create,counts.create+owner.authorActions*counts.command+counts['draft-audition']+counts['save-as']);
 assert.equal(owner.recovery,counts.restore+counts['build-custom']+counts['inspect-build']);
 assert.equal(owner.import,counts.import);
}
assert.equal(exactOwners.reduce((n,o)=>n+o.create+o.recovery+o.import,0),budget.productionNativeInvocations);
assert.deepEqual(budget.separateOracleBudget,{freshRuntimeConsumers:2,pcmCalls:6,total:8,automaticRetries:0});
assert.ok(budget.productionNativeInvocations+budget.separateOracleBudget.total<=budget.maximumNativeInvocations);

await persist('frozen-native-budget.json',budget);
const before=await identities(),original=await tree(inputRoot),nativeSourceRoot=path.resolve(process.env.PRODUCT_NATIVE_SOURCE_ROOT||path.join(editorRoot,'../sme_authoring')),nativeSource=await tree(nativeSourceRoot);
for(const [role,pin]of Object.entries(pins)){const b=await readFile(pin.path);assert.equal(hash(b),pin.sha256,role);assert.equal(b.subarray(0,4).toString('hex'),'7f454c46');}
const selections=[],reviews=[],runtimeExports=[];
for(const bpm of [128,150]){
 const set=await json(path.join(inputRoot,`tempo-${bpm}-selected-sources.json`));
 assert.equal(set.bpm,bpm);assert.equal(set.sources.length,16);
 set.uploadFile=path.join(inputRoot,`tempo-${bpm}-selected.bin`);const bytes=await readFile(set.uploadFile);
 assert.equal(hash(bytes),set.uploadSha256);assert.equal(bytes.subarray(0,8).toString(),'BUGUSTM1');
 const length=bytes.readUInt32LE(8),manifest=JSON.parse(bytes.subarray(12,12+length));assert.deepEqual(manifest,set.manifest);
 let offset=12+length;for(const [i,want] of set.sources.entries()){
  const row=manifest.scenes[Math.floor(i/4)].stems[i%4],wav=bytes.subarray(offset,offset+want.bytes);offset+=want.bytes;
  assert.equal(hash(wav),want.sha256);assert.equal(row.sha256,want.sha256);assert.equal(row.license,want.license);
  assert.equal(wav.length,44+set.facts.loop_frames*2);assert.equal(wav.subarray(0,4).toString(),'RIFF');assert.equal(wav.readUInt32LE(24),48000);
 }assert.equal(offset,bytes.length);
 set.states=['explore','tension','combat','dialogue'];set.editedEdges=structuredClone(set.initialEdges);
 set.editedEdges[0].to='combat';set.initialState='combat';set.layout={schema:'bugu.sme.canvas-layout/v1',positions:[{state:bpm===128?'interlude':'explore',x:320,y:180}]};
 set.editedLayers=structuredClone(set.initialLayers);
 if(bpm===128){
  set.states.push('interlude');set.editedLayers=set.editedLayers.slice(2);
  set.editedLayers.find(l=>l.id==='layer-4-harmony').sound='sound-0-harmony';
  set.editedLayers.push({id:'layer-0-harmony',sound:'sound-4-harmony',gainDb:0,segment:'interlude-segment'},{id:'arranged-bass',sound:'sound-1-bass',gainDb:-6,segment:'interlude-segment'});
  set.editedEdges.push({id:'arranged-interlude',from:'explore',to:'interlude'},{id:'interlude-tension',from:'interlude',to:'tension'});
  set.expectedStateTrackCounts=[2,4,4,4,2];set.customRoute=['combat','dialogue','explore','interlude','tension','combat'];set.authorActions=13;
 }else{
  set.editedEdges[0]={id:'edge-0-explore',from:'combat',to:'tension'};set.editedLayers=[...set.initialLayers.slice(2,4),set.initialLayers[0],...set.initialLayers.slice(4)].map(x=>({...x}));set.editedLayers.splice(3,0,{id:'arranged-bass',sound:'sound-1-bass',gainDb:-6,segment:'segment-0-explore'});
  set.expectedStateTrackCounts=[4,4,4,4];set.customRoute=['combat','tension','combat','dialogue','explore'];set.authorActions=14;
 }
 set.customEdges=set.customRoute.slice(1).map((to,i)=>set.editedEdges.find(e=>e.from===set.customRoute[i]&&e.to===to).id);
 set.expectedRouteTrackOccurrences=set.customRoute.reduce((n,id)=>n+set.expectedStateTrackCounts[set.states.indexOf(id)],0);
 await persist(set.label+'-custom-expected-route.json',set.customRoute);selections.push(set);
}
const intentions={schema:'bugu.sme.constant-tempo-arranging-acceptance/v1',selections,budget,buildNames:selections.flatMap(s=>[s.label+'-draft',s.label+'-custom'])};
await persist('test-intentions.json',intentions);const intentionsSha256=hash(await readFile(path.join(root,'test-intentions.json')));
// Observe real native launches without replacing the command, argv, or output.
// The child itself checks PID and process-group absence in its own namespace.
const entry=path.join(root,'observed-owner.mjs');
await writeFile(entry,`import cp from 'node:child_process';import {syncBuiltinESMExports} from 'node:module';import {readFile} from 'node:fs/promises';
const observed=[],original=cp.spawn;cp.spawn=function(command,args,options){if(observed.length>=config.nativeBudget)throw Error('Frozen owner native budget exhausted');if(!Object.values(config.seed.executables).some(p=>p.path===command))throw Error('Unpinned executable');const c=original.call(this,command,args,options);c.once('spawn',()=>{observed.push(c.pid);process.send({nativeSpawn:{pid:c.pid,command,args}});});c.once('close',(code,signal)=>process.send({nativeClose:{pid:c.pid,code,signal}}));return c;};syncBuiltinESMExports();
const {initWorkspaceFromSeed,startWorkspace}=await import(${JSON.stringify(pathToFileURL(path.join(editorRoot,'workspace_core.mjs')).href)});const config=JSON.parse(await readFile(process.argv[2],'utf8'));if(!config.recoverRun)await initWorkspaceFromSeed(config.workspace,config.seed);const server=await startWorkspace(config.workspace,config.recoverRun);const access=JSON.parse(await readFile(server.handoff,'utf8'));if(access.schema!=='bugu.sme.web-launch-access/v1'||access.origin!==server.origin||access.pid!==process.pid)throw Error('Invalid workspace launch access');const token=new URL(access.url).hash.slice('#token='.length);process.send({origin:server.origin,token,pid:process.pid,runId:server.runId,workRoot:config.workspace+'/runs/'+server.runId+'/work'});
process.on('message',async m=>{if(m==='stop'){await server.close();const absent=observed.map(pid=>{const gone=id=>{try{process.kill(id,0);return false;}catch(e){return e.code==='ESRCH';}};return {pid,pidAbsent:gone(pid),processGroupAbsent:gone(-pid)};});process.send({custody:absent});process.disconnect();}});
`);
await writeFile(path.join(root,'frozen-harness.mjs'),await readFile(fileURLToPath(import.meta.url)));
const harnessSha256=hash(await readFile(fileURLToPath(import.meta.url))),observerSha256=hash(await readFile(entry));
const oracleHelpers=Object.fromEntries(await Promise.all(['tempo-arranging-workflow.oracles.py','media-update-workflow.oracles.py','runtime-export-v3.oracles.py','portable-export-v3.oracles.py'].map(async n=>[path.join(here,n),hash(await readFile(path.join(here,n)))])));
await persist('source-freeze.json',{oracleHelpers,backend:before,pins,pinsFileSha256:hash(await readFile(process.argv[3])),budget,harnessSha256,observerSha256,intentionsSha256,inputIdentity:original,nativeSourceRoot,nativeSource,createdBeforeAnyServer:true});
const freezeSha256=hash(await readFile(path.join(root,'source-freeze.json')));
async function api(c,url,body,status=body===undefined?200:202){if(body!==undefined){httpPayloads.push({owner:c.name,url,body});await persist('http-payloads.json',httpPayloads);}const r=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':c.token,...(body===undefined?{}:{Origin:c.origin,'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(20000)}),v=await r.json();assert.equal(r.status,status,`${c.name} ${url}: ${JSON.stringify(v)}`);return v;}
async function launch(name,options={}){
 assert.ok(contexts.every(c=>c.stopped),'Only one active owner is permitted');
 const config={nativeBudget:name.endsWith('-create')?(name.startsWith('tempo-128')?24:25):name.endsWith('-recovery')?5:1,workspace:path.join(root,name+'-workspace'),seed:{executables:pins,projects:[],recipes:[],port:0},...options},configFile=path.join(root,`${name}-config.json`);await writeFile(configFile,JSON.stringify(config)+'\n');
 const child=fork(entry,[configFile],{stdio:['ignore','pipe','pipe','ipc']});let stdout='',stderr='',stopPromise;child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);
 const exited=new Promise(resolve=>{child.once('exit',(code,signal)=>resolve({code,signal}));child.once('error',e=>resolve({code:null,signal:null,error:String(e)}));});
 const c={name,config,child,pid:child.pid,nativeSpawns:[],nativeCloses:[],custody:[],async stop(){if(stopPromise)return stopPromise;stopPromise=(async()=>{
  let outcome;if(child.exitCode===null&&child.signalCode===null){assert.ok(child.connected,`Lost owner ${child.pid}; preserve its work root`);child.send('stop');outcome=await deadline(exited,960000,`Graceful stop ${name} timed out; preserve owner`);}else outcome=await exited;
  const redact=v=>c.token?v.split(c.token).join('[REDACTED-LAUNCH-TOKEN]'):v;await writeFile(path.join(root,`${name}-stdout.log`),redact(stdout));await writeFile(path.join(root,`${name}-stderr.log`),redact(stderr));
  // Redact tokens from persisted owner logs even on an unexpected leak.
  if(c.token){assert.ok(!stdout.includes(c.token));assert.ok(!stderr.includes(c.token));}
  const inventory=await tree(config.workRoot||config.workspace);await persist(`${name}-custody.json`,{spawn:c.nativeSpawns,close:c.nativeCloses,custody:c.custody,ownerExit:outcome,workBytes:inventory.bytes});
  assert.equal(outcome.code,0,`${name}: ${stderr}`);c.stopped=true;assert.ok(inventory.bytes<256*1024*1024,'Work root budget exceeded');
  assert.deepEqual(c.nativeSpawns.map(x=>x.pid).sort((a,b)=>a-b),c.nativeCloses.map(x=>x.pid).sort((a,b)=>a-b));assert.ok(c.nativeCloses.every(x=>x.code===0&&x.signal===null));assert.equal(c.custody.length,c.nativeSpawns.length);assert.ok(c.custody.every(x=>x.pidAbsent&&x.processGroupAbsent),'Native process/group still active');
  assert.ok(c.runId,'Owner never reached readiness');assert.deepEqual(await json(path.join(config.workspace,'runs',c.runId,'closed.json')),{schema:'bugu.sme.local-workspace/v1',runId:c.runId});assert.ok(!(await readdir(config.workspace)).includes('active'),'Workspace lease remains');
  events.push({event:'stopped',owner:name,pid:c.pid,workBytes:inventory.bytes,nativeSpawns:c.nativeSpawns.length,allNativeClosedAndAbsent:true});await persist('events.json',events);
 })();return stopPromise;}};
 child.on('message',m=>{if(m.nativeSpawn)c.nativeSpawns.push(m.nativeSpawn);if(m.nativeClose)c.nativeCloses.push(m.nativeClose);if(m.custody)c.custody=m.custody;});contexts.push(c);await persist('owners.json',contexts.map(c=>({name:c.name,pid:c.pid,workRoot:c.config.workRoot})));
 const ready=new Promise((resolve,reject)=>{child.on('message',m=>{if(m.origin)resolve(m);});child.once('error',reject);});
 Object.assign(c,await deadline(Promise.race([ready,exited.then(v=>{throw Error(`Owner startup ${name}: ${JSON.stringify(v)} ${stderr}`);})]),30000,`Startup deadline ${name}`));config.workRoot=c.workRoot;c.instanceId=(await api(c,'/api/recovery')).instanceId;assert.equal(c.nativeSpawns.length,0,'Workspace startup must not invoke native');
 await persist('owners.json',contexts.map(c=>({name:c.name,pid:c.pid,workspace:c.config.workspace,runId:c.runId,workRoot:c.config.workRoot})));
 events.push({event:'launch',owner:name,pid:c.pid,instanceId:c.instanceId,tokenSha256:hash(c.token)});await persist('events.json',events);return c;
}
async function terminal(c,id,succeeds=true){const end=Date.now()+960000;while(Date.now()<end){const r=await api(c,`/api/operations/${id}`);if(r.status!=='running'&&r.receiptStatus!=='pending'){await persist(`${c.name}-${id}.json`,r);events.push({event:'operation',owner:c.name,id,kind:r.kind,status:r.status,diagnostics:r.diagnostics});await persist('events.json',events);if(succeeds)assert.equal(r.status,'succeeded',JSON.stringify(r));return r;}await delay(70);}throw Error(`Operation deadline ${id}; owner retained`);}
async function counted(c,r,key,n){const launches=c.nativeSpawns.slice(n);assert.equal(launches.length,counts[key],key+' frozen native count');for(const x of launches)assert.ok(Object.values(pins).some(p=>p.path===x.command),'Unpinned native command');operationCounts.push({owner:c.name,id:r.id,key,expected:counts[key],observed:launches.length,launches});await persist('operation-counts.json',operationCounts);return r;}
const op=async(c,url,body)=>{const n=c.nativeSpawns.length;const r=await terminal(c,(await api(c,url,body)).operationId);let key=url.endsWith('/commands')?'command':url.split('/').at(-1);if(key==='build')key+='-'+(body.route?'custom':'default');return counted(c,r,key,n);};
function headers(c,bytes,id,name,extra={}){return {'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/octet-stream','X-Bugu-Request-Id':id,'X-Bugu-Import-Name':encodeURIComponent(name),'X-Bugu-Archive-Sha256':hash(bytes),'X-Bugu-Archive-Bytes':String(bytes.length),'X-Bugu-Instance-Id':c.instanceId,...extra};}
async function upload(c,bytes,id,{name='Selected sixteen WAVs',extra={},status=202,importZip=false}={}){httpPayloads.push({owner:c.name,url:importZip?'/api/projects/import':'/api/projects/from-stems',requestId:id,archiveSha256:hash(bytes),archiveBytes:bytes.length,instanceId:extra['X-Bugu-Instance-Id']||c.instanceId});await persist('http-payloads.json',httpPayloads);const r=await fetch(c.origin+(importZip?'/api/projects/import':'/api/projects/from-stems'),{method:'POST',headers:headers(c,bytes,id,name,{...(importZip?{'Content-Type':'application/zip'}:{}),...extra}),body:bytes,signal:AbortSignal.timeout(30000)}),v=await r.json();assert.equal(r.status,status,`${id}: ${JSON.stringify(v)}`);return v;}
function projected(d){return {states:d.states.map(s=>({id:s.id,segment:s.segment_id,layers:s.layers.map(l=>({id:l.id,sound:l.sound_id,gainDb:l.gain_db,segment:s.segment_id}))})),edges:d.edges,route:d.route,initial:d.initial_state,cue:d.cue_timing?.states};}
function layers(d){return d.states.flatMap(s=>s.layers.map(l=>({id:l.id,sound:l.sound_id,gainDb:l.gain_db,segment:s.segment_id})));}
function facts(s){const d=s.draft;return {source:d.draft_sha256,policy:d.policy_sha256,authority:d.authority_sha256,saved:d.saved_revision,revision:d.document_revision,generation:d.generation,dirty:d.dirty,sourceDirty:d.source_dirty,historyDirty:d.history_dirty,canUndo:d.can_undo,canRedo:d.can_redo,projected:projected(d),layout:d.author_layout,script:d.script_sha256,routeBinding:d.route_binding_sha256};}
function assertIntention(s,set,initial=false){const d=s.draft;assert.deepEqual(d.states.map(s=>s.id),initial?['explore','tension','combat','dialogue']:set.states);assert.deepEqual(d.states.map(s=>s.layers.length),initial?[4,4,4,4]:set.expectedStateTrackCounts);assert.deepEqual(layers(d),initial?set.initialLayers:set.editedLayers);assert.deepEqual(d.edges,initial?set.initialEdges:set.editedEdges);assert.equal(d.initial_state,initial?'explore':set.initialState);assert.deepEqual(d.constant_tempo,set.facts);assert.deepEqual(d.constant_tempo_edit,{schema:'bugu.sme.constant-tempo-edit/v1'});assert.equal(Boolean(d.cue_timing),false);if(!initial)assert.deepEqual(d.author_layout,set.layout);assert.ok(s.actionCount<=15&&d.generation<=8);}
function bound(s,type,fields={}){return {type,...fields,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};}
async function command(c,s,action,id){const body={requestId:id,expectedRevision:s.revision,action};commandPayloads.push({owner:c.name,body});await persist('command-payloads.json',commandPayloads);const next=(await op(c,`/api/sessions/${s.id}/commands`,body)).session;assert.ok(next.actionCount<=15&&next.draft.generation<=8);return next;}
async function save(c,s,name){const r=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:`save-${name}`,expectedRevision:s.revision,name});assert.equal(r.publication.status,'observed');assert.equal(r.publication.registered,true);assert.equal(r.session.draft.dirty,false);return r.session;}
const expectedPolicy=set=>({schema:'bugu.sme.scene-author/v3',profile:'bounded-directed-constant-tempo/v1',generator:'bugu.sme.graph-constant-tempo-preview/v1',default_route:'lowest-edge-id/v1',bpm:set.bpm});
const receiptHash=value=>Array.isArray(value)?Buffer.from(value).toString('ascii'):value;
async function verifySources(project,set){assert.deepEqual(await json(path.join(project,'author-spec.json')),expectedPolicy(set));const provenance=await json(path.join(project,'source-provenance.json'));assert.equal(provenance.license_scope,'user_declarations_not_independently_verified');assert.equal(provenance.sources.length,16);assert.deepEqual((await readdir(path.join(project,'audio'))).sort(),set.sources.map(s=>path.basename(s.projectPath)).sort());for(const [i,want] of set.sources.entries()){const b=await readFile(path.join(project,want.projectPath)),got=provenance.sources[i];assert.equal(hash(b),want.sha256);assert.equal(b.length,want.bytes);assert.deepEqual(got,{scene:want.scene,stem:want.stem,sound:want.sound,original_path:want.capturedPath,path:want.projectPath,bytes:want.bytes,sha256:want.sha256,license:want.license});}return {project,tree:await tree(project),provenanceSha256:hash(await readFile(path.join(project,'source-provenance.json')))};}
async function build(c,s,set,kind){
 assertIntention(s,set);const draft=kind==='draft',route=set.customRoute,name=`${set.label}-${kind}`,expectedRoute=path.join(root,`${set.label}-custom-expected-route.json`),body={requestId:`build-${name}`,expectedRevision:s.revision,...(draft?{expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256}:{}),route:{stateIds:route,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}};
 const baseline=facts(s),catalog=(await api(c,'/api/bootstrap')).projects,n=c.nativeSpawns.length;
 const r=await op(c,`/api/sessions/${s.id}/${draft?'draft-audition':'build'}`,body),dir=path.join(c.config.workRoot,'operations',r.id);assertIntention(r.session,set);
 assert.deepEqual(facts(r.session),baseline);assert.deepEqual((await api(c,'/api/bootstrap')).projects,catalog);
 assert.deepEqual(c.nativeSpawns.slice(n).map(x=>x.command===pins.runtimeV3.path?'runtime':x.args[x.args.indexOf('--operation')+1]),['preview','build','runtime']);
 const a=r.artifact;assert.equal(Boolean(a.draftAudition),draft);assert.deepEqual(a.routeAudition.stateIds,route);assert.deepEqual(a.routeAudition.edgeIds,set.customEdges);assert.equal(a.routeAudition.mode,'custom');
 const response=await fetch(c.origin+a.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(response.status,200);const wav=Buffer.from(await response.arrayBuffer());assert.equal(hash(wav),a.sha256);
 const runtime=await json(path.join(dir,'render/report.json'));assert.equal(runtime.result,'passed');assert.equal(runtime.host_completion_count,set.expectedRouteTrackOccurrences);assert.equal(runtime.provider_opened,16);assert.equal(runtime.provider_closed,16);
 for(const key of ['worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','host_completion_observation_complete'])assert.equal(runtime[key],true);
 for(const key of ['shutdown_sample_leases','shutdown_live_instances','provider_live','host_completion_dropped'])assert.equal(runtime[key],0);
 const b={name,bpm:set.bpm,mode:'custom',kind:draft?'draft-audition':'build',status:r.status,profile:set.profile,project:draft?null:path.join(dir,'input-project'),capturedProject:path.join(dir,'input-project'),bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,intendedStateIds:route,expectedLayers:set.editedLayers,expectedStateTrackCounts:set.expectedStateTrackCounts,sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,wavSha256:a.sha256,routeAudition:a.routeAudition};builds.push(b);await persist('builds.json',builds);return r.session;
}
async function restore(c,prior,previous,set,label){assert.notEqual(c.pid,previous.pid);assert.notEqual(c.token,previous.token);assert.notEqual(c.instanceId,previous.instanceId);const view=await api(c,'/api/recovery');assert.equal(view.diskRecovery.status,'available');assert.deepEqual(view.diskRecovery.issues,[]);assert.deepEqual(await readdir(path.join(c.config.workRoot,'operations')),[]);await upload(c,await readFile(set.uploadFile),`stale-${label}`,{extra:{'X-Bugu-Instance-Id':previous.instanceId},status:409});assert.deepEqual(await readdir(path.join(c.config.workRoot,'operations')),[]);const candidate=view.diskRecovery.candidates.find(x=>x.id===prior.id);assert.ok(candidate&&!candidate.blocked,JSON.stringify(view));const body={candidateId:prior.id,requestId:`restore-${label}`},r=await op(c,'/api/recovery/restore',body);assert.deepEqual(facts(r.session),facts(prior));assert.equal(r.session.actionCount,prior.actionCount);assert.equal(r.session.draft.can_undo,true);assert.equal(r.session.draft.can_redo,true);assert.equal(r.session.artifact,null);assert.equal(r.session.validation.status,'not_run');assertIntention(r.session,set);checkpoints.push({label,priorOwner:previous.name,owner:c.name,sessionId:r.session.id,facts:facts(r.session),noAutoBuildOrArtifact:true});await persist('checkpoints.json',checkpoints);return r.session;}
async function downloaded(c,info,name){const r=await fetch(c.origin+info.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(r.status,200);const b=Buffer.from(await r.arrayBuffer());assert.equal(hash(b),info.sha256);assert.equal(b.length,info.bytes);assert.ok(!b.includes(Buffer.from(c.token)));const p=path.join(root,name);await writeFile(p,b);return {path:p,bytes:b};}
const binding=s=>({requestId:'binding-'+randomUUID(),expectedRevision:s.revision,artifactId:s.artifact.id,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});
async function inspect(c,s,b){const before=await api(c,`/api/sessions/${s.id}`),q=await op(c,`/api/sessions/${s.id}/inspect-build`,binding(s)),t=await op(c,`/api/sessions/${s.id}/inspect-runtime`,binding(s));assert.equal(q.buildQuality.summary.sources,16);assert.equal(q.buildQuality.storedMediaProvenanceChecked,true);assert.deepEqual(q.buildQuality.constantTempo,s.draft.constant_tempo);assert.equal(t.runtimeTimeline.timing,'constant-tempo');assert.deepEqual(t.runtimeTimeline.constantTempo,s.draft.constant_tempo);assert.equal(t.runtimeTimeline.routeMode,b.mode);assert.deepEqual(t.runtimeTimeline.occurrences.map(o=>o.stateId),b.intendedStateIds);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);const output=path.join(root,b.name+'-timeline.json');await writeFile(output,JSON.stringify(t.runtimeTimeline,null,2)+'\n');reviews.push({build:b,quality:q.buildQuality,output,timeline:t.runtimeTimeline});await persist('reviews.json',reviews);}
async function arrange(c,s,set){
 const act=async(type,fields={})=>{s=await command(c,s,['undo','redo'].includes(type)?{type}:bound(s,type,fields),`${set.bpm}-action-${commandPayloads.length}`);};
 await act('split-state',{stateId:'explore',layerId:'layer-0-harmony',newStateId:'interlude',newEdgeId:'arranged-interlude'});
 if(set.bpm===150)await act('merge-state',{stateId:'interlude',expectedPredecessorId:'explore',expectedEdgeId:'arranged-interlude'});
 await act('remove-layer',{stateId:'explore',segmentId:'segment-0-explore',layerId:'layer-1-bass',expectedSoundId:'sound-1-bass',expectedGainDb:0,expectedLayerCount:set.bpm===128?3:4});
 const stateId=set.bpm===128?'interlude':'explore',segmentId=set.bpm===128?'interlude-segment':'segment-0-explore';
 await act('add-layer',{stateId,segmentId,layerId:'arranged-bass',soundId:'sound-1-bass',expectedLayerCount:set.bpm===128?1:3});
 if(set.bpm===128){
  await act('swap-layer-sounds',{stateAId:'interlude',segmentAId:'interlude-segment',layerAId:'layer-0-harmony',expectedSoundAId:'sound-0-harmony',stateBId:'tension',segmentBId:'segment-1-tension',layerBId:'layer-4-harmony',expectedSoundBId:'sound-4-harmony'});
  await act('add-edge',{edgeId:'interlude-tension',fromId:'interlude',toId:'tension'});
 }else{await act('add-edge',{edgeId:'temporary-shortcut',fromId:'dialogue',toId:'tension'});await act('remove-edge',{edgeId:'temporary-shortcut',expectedFrom:'dialogue',expectedTo:'tension'});}
 // Every intermediate graph must remain reachable: at 150 BPM retargeting first
 // removes explore's only outgoing edge while it is still the initial state.
 await act('set-initial-state',{expectedInitialStateId:'explore',initialStateId:'combat'});
 await act('retarget',{edgeId:'edge-0-explore',expectedFrom:'explore',expectedTo:'tension',newFrom:set.bpm===128?'explore':'combat',newTo:set.bpm===128?'combat':'tension'});
 await act('set-node-position',{stateId,x:320,y:180});
 await act('set-layer-gain',{stateId,segmentId,layerId:'arranged-bass',expectedGainDb:0,gainDb:-6});
 assertIntention(s,set);return s;
}
async function invalidateAndHistory(c,s,set){
 const artifact=s.artifact,source=s.draft.draft_sha256,stateId=set.bpm===128?'interlude':'explore',segmentId=set.bpm===128?'interlude-segment':'segment-0-explore';
 s=await command(c,s,bound(s,'set-layer-gain',{stateId,segmentId,layerId:'arranged-bass',expectedGainDb:-6,gainDb:-9}),'invalidate');
 assert.equal(s.artifact,null);const r=await fetch(c.origin+artifact.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(r.status,409);await r.arrayBuffer();const changed=s.draft.draft_sha256;assert.notEqual(changed,source);
 for(const type of ['undo','redo','undo']){s=await command(c,s,{type},type+'-'+commandPayloads.length);assert.equal(s.draft.draft_sha256,type==='redo'?changed:source);assert.equal(s.artifact,null);}
 assert.equal(s.draft.can_redo,true);assert.equal(s.actionCount,set.authorActions);return s;
}

try{
 for(const set of selections){
  const a=await launch(set.label+'-create');const start=a.nativeSpawns.length;
  const created=await terminal(a,(await upload(a,await readFile(set.uploadFile),'create-'+set.bpm)).operationId);
  await counted(a,created,'create',start);assert.equal(created.publication.registered,true);assert.equal(created.stemCheck.status,'passed');
  const createDir=path.join(a.config.workRoot,'operations',created.id),preflightRecord=await json(path.join(createDir,'stem-check-receipt.json')),preflight=preflightRecord.nativeReceipt,stageReceipt=await json(path.join(createDir,'create.stdout.log'));
  assert.equal(preflightRecord.schema,'bugu.sme.stem-check-receipt/v1');assert.equal(preflightRecord.archiveSha256,set.uploadSha256);assert.deepEqual(preflightRecord.result,created.stemCheck);
  assert.equal(preflight.schema,'bugu.sme.stem-preflight/constant-tempo-v1');assert.equal(preflight.scope,'constant_tempo_inputs_not_published');assert.equal(preflight.published,false);assert.equal(preflight.runtime_executed,false);assert.deepEqual(preflight.constant_tempo,set.facts);
  assert.equal(stageReceipt.schema,'bugu.sme.create-scene-result/constant-tempo-v1');assert.equal(stageReceipt.scope,'ordinary_project_not_runtime_qualified');assert.deepEqual(stageReceipt.constant_tempo,set.facts);
  assert.equal(stageReceipt.source_count,16);assert.equal(stageReceipt.source_bytes,set.sources.reduce((n,x)=>n+x.bytes,0));
  const stagePolicy=await readFile(path.join(createDir,'recipe-stage','constant-tempo-author.json'));assert.deepEqual(JSON.parse(stagePolicy),expectedPolicy(set));assert.ok(!(await readdir(path.join(createDir,'recipe-stage'))).includes('scene-author-v1.json'));assert.equal(receiptHash(stageReceipt.spec_sha256),hash(stagePolicy));
  for(const key of ['recipe_sha256','project_sha256','spec_sha256','script_sha256'])assert.equal(receiptHash(stageReceipt[key]),preflight[key]);
  assert.equal(preflight.sources.length,16);for(const [i,x]of preflight.sources.entries()){const want=set.sources[i];assert.deepEqual(x,{scene_index:Math.floor(i/4),stem_index:i%4,scene:want.scene,stem:want.stem,sound:want.sound,original_path:want.capturedPath,path:want.projectPath,bytes:want.bytes,sha256:want.sha256,sample_rate_hz:48000,channels:1,source_frames:set.facts.loop_frames});}
  let s=created.session;assertIntention(s,set,true);const createdProject=path.join(a.config.workRoot,created.project.location);await verifySources(createdProject,set);
  s=await arrange(a,s,set);s=await build(a,s,set,'draft');const audition=builds.at(-1);s=await invalidateAndHistory(a,s,set);
  s=await save(a,s,set.label+'-saved');assertIntention(s,set);const saved=s;
  const savedProject=path.join(a.config.workRoot,s.projectLocation);assert.equal(hash(await readFile(path.join(savedProject,'project.toml'))),audition.sourceSha256);
  audition.project=savedProject;audition.sourceWitness='Later explicitly saved identical source hash; no extra native save for oracle';await persist('builds.json',builds);await a.stop();
  const b=await launch(set.label+'-recovery',{workspace:a.config.workspace,recoverRun:a.runId});s=await restore(b,s,a,set,'saved');assert.deepEqual(s.draft.constant_tempo,saved.draft.constant_tempo);
  s=await build(b,s,set,'custom');await inspect(b,s,builds.at(-1));
  const custom=builds.at(-1);
  const re=await op(b,`/api/sessions/${s.id}/export-runtime`,binding(s));const runtimeFile=await downloaded(b,re.runtimeExport,set.label+'-runtime.zip');
  const entry={name:custom.name,zip:runtimeFile.path,extract:path.join(root,set.label+'-consumer'),export:re.runtimeExport,session:s,pins,build:custom,forbidden:[root,editorRoot,'#token=','X-Bugu-Token']};entry.inputPath=path.join(root,set.label+'-consumer-input.json');await writeFile(entry.inputPath,JSON.stringify(entry,null,2)+'\n');runtimeExports.push(entry);await persist('handoffs.json',runtimeExports);
  const ex=await op(b,`/api/sessions/${s.id}/export`,binding(s));const portable=await downloaded(b,ex.portableExport,set.label+'-portable.zip');const exportSession=s;await b.stop();
  const c=await launch(set.label+'-import'),n=c.nativeSpawns.length;
  const imported=await terminal(c,(await upload(c,portable.bytes,'import-'+set.bpm,{importZip:true})).operationId);await counted(c,imported,'import',n);assert.deepEqual(facts(imported.session),facts(exportSession));assert.deepEqual(imported.session.draft.constant_tempo,set.facts);assert.equal(imported.session.artifact,null);assertIntention(imported.session,set);
  const importedProject=path.join(c.config.workRoot,imported.project.location);await verifySources(importedProject,set);await c.stop();
  profiles.push({bpm:set.bpm,createdProject,importedProject,portable:portable.path,portableExport:ex.portableExport,constantTempo:set.facts,arrangementSaveAsHistoryRecovered:true});await persist('profiles.json',profiles);
 }
 assert.deepEqual(await identities(),before);assert.deepEqual(await tree(inputRoot),original);assert.deepEqual(await tree(nativeSourceRoot),nativeSource);assert.equal(hash(await readFile(path.join(root,'test-intentions.json'))),intentionsSha256);
 assert.equal(hash(await readFile(fileURLToPath(import.meta.url))),harnessSha256);assert.equal(hash(await readFile(entry)),observerSha256);assert.equal(hash(await readFile(path.join(root,'source-freeze.json'))),freezeSha256);for(const [f,h]of Object.entries(oracleHelpers))assert.equal(hash(await readFile(f)),h);
 assert.equal(hash(await readFile(process.argv[3])),(await json(path.join(root,'source-freeze.json'))).pinsFileSha256);assert.equal(commandPayloads.length,27);
 const total=contexts.reduce((n,c)=>n+c.nativeSpawns.length,0);assert.equal(total,budget.productionNativeInvocations);assert.equal(contexts.length,6);assert.deepEqual(builds.map(b=>b.name),intentions.buildNames);
 assert.equal(operationCounts.length,47);assert.equal(operationCounts.reduce((n,r)=>n+r.observed,0),total);assert.equal(reviews.length,2);assert.equal(runtimeExports.length,2);
 for(const [role,pin]of Object.entries(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256,role);
 await persist('report.json',{limitations:['HTTP/native acceptance, not browser or device listening.','Fresh runtime ZIP consumers and independent PCM comparison require separate 8-call qualification.','Undo/redo executed before SaveAs; restart checks retained history authority and undo/redo availability, not a fresh post-restart history mutation.'],status:'passed',launchMode:'workspace-core',editorRoot,intentions,pins,backend:before,profiles,builds,reviews,runtimeExports,operationCounts,productionNativeInvocations:total,allOwnersAndNativeClosedAndAbsent:true,retainedPreparationInputsUnchanged:true,commandPayloads,httpPayloads,renderPcmOracleRun:false,musicalQualityClaimed:false,deviceAudioOrListeningClaimed:false,heldBoundaryProofRun:false,browserExecution:false});
}catch(e){await persist('failure.json',{error:String(e),stack:e.stack,events,builds,profiles});throw e;}finally{const cleanup=[];for(const c of contexts){try{await c.stop();cleanup.push({pid:c.pid,status:'stopped'});}catch(e){cleanup.push({pid:c.pid,status:'unconfirmed',error:String(e)});}}await persist('cleanup.json',cleanup);assert.ok(cleanup.every(x=>x.status==='stopped'));}
