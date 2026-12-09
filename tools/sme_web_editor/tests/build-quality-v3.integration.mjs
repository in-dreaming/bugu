/** Genuine saved Build quality review, independent raw JSON projection and consumer replay.
 * Usage: node build-quality-v3.integration.mjs FRESH_ROOT PINS_JSON FIXTURES_JSON
 * No compilation, fake native receipts, original-input writes or device audio.
 * Owned derivative media/history/WAV are temporarily tampered and restored for guards.
 * All intended route/count/binding facts are frozen before native invocation.
 * Follow with portable-export-v3.oracles.py for independent decoded PCM proof.
 */
import assert from 'node:assert/strict';
import {fork,spawn} from 'node:child_process';
import {readFile,writeFile,mkdir,cp,readdir} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';

assert.equal(process.argv.length,5,'Usage: build-quality-v3.integration.mjs FRESH_ROOT PINS_JSON FIXTURES_JSON');
const here=path.dirname(fileURLToPath(import.meta.url));
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const pins=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
const fixtures=JSON.parse(await readFile(path.resolve(process.argv[4]),'utf8'));
const hash=b=>createHash('sha256').update(b).digest('hex');
const delay=ms=>new Promise(r=>setTimeout(r,ms));
const readJson=async p=>JSON.parse(await readFile(p,'utf8'));
const persist=async(name,value)=>writeFile(path.join(root,name),JSON.stringify(value,null,2)+'\n');
const STATES=['explore','tension','combat','dialogue'];
const RING=[...STATES,...STATES,'explore'];
const BRANCH_A=['explore','tension','dialogue'];
const BRANCH_B=['explore','combat','dialogue'];
const PREFIX=['explore','tension'];
const ZERO=['explore'];
const CYCLE=['explore','combat','dialogue','explore','tension','dialogue','explore','combat','dialogue'];
const TICKS={explore:3001,tension:3607,combat:4093,dialogue:3840};
// FNV-1a is independently used ONLY to compare author identities to receipts.
function stable(id){let n=14695981039346656037n;for(const b of Buffer.from(id))n=BigInt.asUintN(64,(n^BigInt(b))*1099511628211n);return n.toString(16).padStart(16,'0');}
async function tree(dir){const files=[];let bytes=0;async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const file=path.join(d,e.name);if(e.isDirectory())await walk(file);else{assert.ok(e.isFile(),'Evidence inputs must not contain symlinks.');const data=await readFile(file);bytes+=data.length;files.push([path.relative(dir,file),hash(data)]);}}}await walk(dir);files.sort((a,b)=>a[0].localeCompare(b[0]));return {sha256:hash(JSON.stringify(files)),bytes,files};}
const originals={};for(const name of ['ordinary','cue'])originals[name]=await tree(fixtures[name]);
for(const [role,pin] of Object.entries(pins)){const bytes=await readFile(pin.path);assert.equal(hash(bytes),pin.sha256,role);assert.equal(bytes.subarray(0,4).toString('hex'),'7f454c46');}
const backendNames=(await readdir(path.join(here,'..'))).filter(f=>f.endsWith('.ts')).sort();
async function backendIdentity(){return Object.fromEntries(await Promise.all(backendNames.map(async f=>[f,hash(await readFile(path.join(here,'..',f)))])));}
const backendBefore=await backendIdentity();
const harnessNames=['build-quality-v3.integration.mjs','build-quality-v3.oracles.py'];const harnessBefore=Object.fromEntries(await Promise.all(harnessNames.map(async f=>[f,hash(await readFile(path.join(here,f)))])));await mkdir(path.join(root,'frozen-harnesses'));for(const f of harnessNames)await writeFile(path.join(root,'frozen-harnesses',f),await readFile(path.join(here,f)));
await persist('input-identities.json',{fixtures,originals,executables:pins,backendBefore,harnessBefore});

const contexts=[],events=[],builds=[],rejections=[],checkpoints=[];let cleanupFailed=false;
// Observe genuine native spawn/close events in the test owner. This changes no
// native argv, executable, output, timing or production code. Polling /proc is
// unreliable when the execution service presents separate PID namespaces.
const childEntry=path.join(root,'observed-native-owner.mjs');
await writeFile(childEntry,`import cp from 'node:child_process';
import {syncBuiltinESMExports} from 'node:module';
import {writeFileSync,readFileSync} from 'node:fs';
import path from 'node:path';
let failNative=false,failPostflight=false;
import fs,{readFile} from 'node:fs/promises';
let failReceipt=false,holdReceipt=false,releaseReceipt;const rename=fs.rename;fs.rename=async function(from,to){if(holdReceipt&&String(to).endsWith('/operation.json')){const value=JSON.parse(await readFile(from,'utf8'));if(value.kind==='inspect-build'&&value.status==='succeeded'&&value.buildQuality){holdReceipt=false;process.send({receiptPaused:{operationId:value.id}});await new Promise(resolve=>releaseReceipt=resolve);}}if(failReceipt&&String(to).endsWith('/operation.json')){const value=JSON.parse(await readFile(from,'utf8'));if(value.kind==='inspect-build'&&value.status==='succeeded'){failReceipt=false;process.send({receiptFailure:{operationId:value.id,qualityPresent:!!value.buildQuality}});throw Object.assign(Error('Synthetic build quality receipt EIO'),{code:'EIO'});}}return rename.call(this,from,to);};
const original=cp.spawn;
cp.spawn=function(command,args,options){if(failNative&&args.includes('inspect')){failNative=false;writeFileSync(path.join(options.cwd,'bank.smebank'),Buffer.from('Synthetic corrupt operation-owned bank'));process.send({nativeFaultInjected:true});}const child=original.call(this,command,args,options);if(failPostflight&&args.includes('inspect')){failPostflight=false;child.once('close',code=>{if(code===0){const file=path.join(options.cwd,'bank.smebank'),bytes=readFileSync(file);bytes[bytes.length-1]^=1;writeFileSync(file,bytes);process.send({postflightFaultInjected:true});}});}child.once('spawn',()=>process.send({nativeSpawn:{pid:child.pid,command,args}}));child.once('close',(code,signal)=>{const gone=id=>{try{process.kill(id,0);return false;}catch(e){return e.code==='ESRCH';}};process.send({nativeClose:{pid:child.pid,code,signal,processAbsent:gone(child.pid),groupAbsent:gone(-child.pid)}});});return child;};
syncBuiltinESMExports();
const {startServer}=await import(${JSON.stringify(new URL('../server.ts',import.meta.url).href)});
const server=await startServer(JSON.parse(await readFile(process.argv[2],'utf8')));
process.send({origin:server.origin,token:server.token,pid:process.pid});
process.on('message',async msg=>{if(msg?.holdSuccessfulReceipt){holdReceipt=true;process.send({receiptHoldArmed:true});}if(msg?.releaseSuccessfulReceipt){releaseReceipt?.();releaseReceipt=undefined;}if(msg?.injectPostflightFailure){failPostflight=true;process.send({postflightFailureArmed:true});}if(msg?.injectNativeFailure){failNative=true;process.send({nativeFailureArmed:true});}if(msg?.injectReceiptFailure){failReceipt=true;process.send({receiptFailureArmed:true});}if(msg==='stop'){await server.close();process.send({stopped:true});process.disconnect();}});
`);

function deadline(promise,ms,label){let timer;return Promise.race([promise,new Promise((_,reject)=>{timer=setTimeout(()=>reject(Error(label)),ms);})]).finally(()=>clearTimeout(timer));}
async function api(c,url,body,status=body===undefined?200:202){const response=await fetch(c.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':c.token,...(body===undefined?{}:{Origin:c.origin,'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(15000)});const value=await response.json();assert.equal(response.status,status,`${c.name} ${url}: ${JSON.stringify(value)}`);return value;}
async function launch(name,{recoverFrom,executables=pins,recipe=undefined,projects=[]}={}){
 const config={workRoot:path.join(root,name),executables,projects,recipes:[],...(recoverFrom?{recoverFrom}:{})};
 const configPath=path.join(root,`${name}-config.json`);await writeFile(configPath,JSON.stringify(config)+'\n');
 const child=fork(childEntry,[configPath],{stdio:['ignore','pipe','pipe','ipc']});let stdout='',stderr='',stopPromise;
 child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);
 const exited=new Promise(resolve=>child.once('exit',(code,signal)=>resolve({code,signal})));
 const c={name,config,child,pid:child.pid,nativeSpawns:[],nativeCloses:[],receiptFailures:[],async stop(){if(stopPromise)return stopPromise;stopPromise=(async()=>{
  if(child.exitCode===null&&child.signalCode===null){assert.ok(child.connected,`Lost IPC owner ${child.pid}; preserve root.`);child.send('stop');const result=await deadline(exited,960000,`Owner ${child.pid} graceful cleanup timed out.`);assert.equal(result.code,0,`${name}: ${JSON.stringify(result)} ${stderr}`);}
  await writeFile(path.join(root,`${name}-stdout.log`),stdout);await writeFile(path.join(root,`${name}-stderr.log`),stderr);
  assert.deepEqual(c.nativeSpawns.map(v=>v.pid).sort((a,b)=>a-b),c.nativeCloses.map(v=>v.pid).sort((a,b)=>a-b),'Every real native process must close before its owner stops');assert.ok(c.nativeCloses.every(x=>x.processAbsent&&x.groupAbsent),'Native process/group survived closure');await persist(`${name}-native-processes.json`,{spawned:c.nativeSpawns,closed:c.nativeCloses});
  const inventory=await tree(config.workRoot);assert.ok(inventory.bytes<256*1024*1024,`${name} exceeded bounded root`);
  events.push({event:'stopped',name,pid:child.pid,workBytes:inventory.bytes});await persist('events.json',events);
 })();return stopPromise;}};
 child.on('message',m=>{if(m?.nativeSpawn)c.nativeSpawns.push(m.nativeSpawn);if(m?.nativeClose)c.nativeCloses.push(m.nativeClose);if(m?.receiptFailure)c.receiptFailures.push(m.receiptFailure);});
 contexts.push(c);await persist('owners.json',contexts.map(c=>({name:c.name,pid:c.pid,workRoot:c.config.workRoot})));
 const ready=new Promise((resolve,reject)=>{child.on('message',m=>{if(m?.origin&&m?.token)resolve(m);});child.once('error',reject);});
 Object.assign(c,await deadline(Promise.race([ready,exited.then(r=>{throw Error(`Startup ${name}: ${JSON.stringify(r)} ${stderr}`);})]),30000,`Startup ${name} timed out`));
 c.instanceId=(await api(c,'/api/recovery')).instanceId;events.push({event:'launch',name,pid:c.pid,instanceId:c.instanceId,tokenSha256:hash(c.token)});await persist('events.json',events);return c;
}
async function terminal(c,id,succeeds=true){const until=Date.now()+960000;while(Date.now()<until){const result=await api(c,`/api/operations/${id}`);if(result.status!=='running'&&result.receiptStatus!=='pending'){
 await persist(`${c.name}-${id}.json`,result);events.push({event:'operation',owner:c.name,id,kind:result.kind,status:result.status,phase:result.phase,diagnostics:result.diagnostics});await persist('events.json',events);if(succeeds)assert.equal(result.status,'succeeded',JSON.stringify(result));return result;
 }await delay(50);}throw Error(`Native operation deadline ${id}; retain owner.`);}
const op=async(c,url,body,succeeds=true)=>terminal(c,(await api(c,url,body)).operationId,succeeds);
function facts(s){return {projectId:s.projectId,revision:s.revision,actionCount:s.actionCount,generation:s.generation,saved:s.saved,draft:s.draft};}
const durable=async(c,s)=>readJson(path.join(c.config.workRoot,'sessions',`${s.id}.restart.json`));
function durableFacts(d){return {project:d.project,revision:d.revision,draftHash:d.draftHash,dirty:d.dirty,generation:d.generation,plan:d.plan,v3:d.v3};}
function routeRequest(s,states){return {stateIds:states,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};}
function buildBody(s,name,states){return {requestId:`build-${name}`,expectedRevision:s.revision,...(states?{route:routeRequest(s,states)}:{})};}
async function reject(c,s,label,body,status=400){const before=await readdir(path.join(c.config.workRoot,'operations')),beforeSession=await api(c,`/api/sessions/${s.id}`);const result=await api(c,`/api/sessions/${s.id}/build`,body,status);assert.ok(result.error?.code);assert.deepEqual(await readdir(path.join(c.config.workRoot,'operations')),before,`${label} allocated an operation`);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),beforeSession,`${label} changed session`);rejections.push({label,status,code:result.error.code,beforeOperation:true});await persist('rejections.json',rejections);return result;}
async function command(c,s,type,fields,label){return (await op(c,`/api/sessions/${s.id}/commands`,{requestId:label,expectedRevision:s.revision,action:{type,...fields,...(['undo','redo'].includes(type)?{}:{expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256})}})).session;}
async function save(c,s,name){const result=await op(c,`/api/sessions/${s.id}/save-as`,{requestId:`save-${name.replaceAll(" ","-")}`,expectedRevision:s.revision,name});assert.equal(result.publication.status,'observed');assert.equal(result.publication.registered,true);assert.equal(result.session.draft.dirty,false);return result.session;}
async function create(c,profile,name){const result=await op(c,'/api/projects/create',{recipeId:'recipe',requestId:`create-${name}`,name,profile});assert.equal(result.publication.registered,true);return result;}
async function build(c,s,name,intended,{custom=true,conflictingRoute,negativeRoute,expectedLayers,expectedCounts,expectedTicks}={}){
 assert.ok(intended.length>=1&&intended.length<=9);const expectedRoute=path.join(root,`${name}-expected-route.json`);await writeFile(expectedRoute,JSON.stringify(intended)+'\n');
 let negativeExpectedRoute;if(negativeRoute){assert.equal(negativeRoute.length,intended.length);negativeExpectedRoute=path.join(root,`${name}-wrong-valid-route.json`);await writeFile(negativeExpectedRoute,JSON.stringify(negativeRoute)+'\n');}
 const baseline=facts(s),priorDurable=durableFacts(await durable(c,s)),body=buildBody(s,name,custom?intended:undefined);
 let probe;if(c.downloadProbe)probe=new Promise(resolve=>{const listener=m=>{if(m?.nativeSpawn){c.child.off('message',listener);resolve(m.nativeSpawn);}};c.child.on('message',listener);});
 const accepted=await api(c,`/api/sessions/${s.id}/build`,body);if(probe){const native=await deadline(probe,30000,'Native admission probe');const response=await fetch(c.origin+c.downloadProbe.url,{headers:{'X-Bugu-Token':c.token}});const denied=await response.json();assert.equal(response.status,409);assert.equal(denied.error.code,'download_busy');guards.push({label:name+'-download-blocked-during-native-build',native,noNativeDownload:true});c.downloadProbe=undefined;}assert.equal((await api(c,`/api/sessions/${s.id}/build`,body)).operationId,accepted.operationId);
 if(conflictingRoute)await reject(c,s,`${name}-inflight-changed-route`,{...body,route:routeRequest(s,conflictingRoute)},409);
 const result=await terminal(c,accepted.operationId,false),dir=path.join(c.config.workRoot,'operations',result.id);
 const expectedEdges=intended.slice(1).map((to,i)=>{const edge=s.draft.edges.find(e=>e.from===intended[i]&&e.to===to);assert.ok(edge);return edge.id;});
 const expectedExitTicks=expectedTicks;
 const expectedStop=Math.floor(intended.slice(0,-1).reduce((sum,id)=>sum+(expectedExitTicks?expectedExitTicks[s.draft.states.findIndex(st=>st.id===id)]*25:96000),0)/256)*256+51200;
 const selected=expectedLayers;assert.ok(selected?.length);assert.deepEqual(s.draft.states.map(st=>st.layers.length),expectedCounts);const actual=s.draft.states.flatMap(st=>st.layers.map(l=>({id:l.id,sound:l.sound_id,gainDb:l.gain_db,segment:st.segment_id})));assert.deepEqual(actual,selected,'Authored bindings must match predeclared intentions before build');await persist(`${name}-frozen-expectations.json`,{intended,expectedCounts,expectedLayers,expectedTicks});
 const evidence={name,status:result.status,operationId:result.id,revision:s.revision,mode:custom?'custom':'default',project:path.join(dir,'input-project'),bundle:path.join(dir,'bundle'),render:path.join(dir,'render'),expectedRoute,intendedStateIds:intended,intendedEdgeIds:expectedEdges,negativeExpectedRoute,expectedExitTicks,expectedStateTrackCounts:expectedCounts,expectedLayers:selected,expectedStopAtFrame:expectedStop,sourceSha256:s.draft.draft_sha256,policySha256:s.draft.policy_sha256,wavSha256:null,independentPcmOracleRun:false};
 builds.push(evidence);await persist('builds-progress.json',builds);assert.equal(result.status,'succeeded',JSON.stringify(result));
 assert.deepEqual(facts(result.session),baseline,'Custom build changed source, default draft, revision or history');assert.deepEqual(durableFacts(await durable(c,s)),priorDurable,'Audition leaked into durable plan/history');assert.equal((await durable(c,s)).plan.route,undefined);
 assert.equal((await api(c,`/api/sessions/${s.id}/build`,body)).operationId,result.id);
 if(conflictingRoute)await reject(c,result.session,`${name}-completed-changed-route`,{...body,route:routeRequest(s,conflictingRoute)},409);
 const artifact=result.artifact;assert.ok(artifact);assert.deepEqual(artifact,result.session.artifact);
 const a=artifact.routeAudition;assert.deepEqual(Object.keys(a).sort(),['schema','mode','stateIds','edgeIds','sourceSha256','policySha256','scriptSha256','provenanceSha256','routeBindingSha256','planSha256','stopAtFrame'].sort());
 assert.equal(a.schema,'bugu.sme.route-audition/v1');assert.equal(a.mode,evidence.mode);assert.deepEqual(a.stateIds,intended);assert.deepEqual(a.edgeIds,expectedEdges);assert.equal(a.sourceSha256,evidence.sourceSha256);assert.equal(a.policySha256,evidence.policySha256);assert.equal(a.stopAtFrame,expectedStop);
 const planBytes=await readFile(path.join(dir,'build-plan.json')),plan=JSON.parse(planBytes);assert.equal(hash(planBytes),a.planSha256);assert.deepEqual(plan.route,custom?intended:undefined);assert.deepEqual(plan.actions,[]);
 if(custom){const preview=await readJson(path.join(dir,'route-preview.stdout.log'));assert.deepEqual(preview.route,{state_ids:intended,edge_ids:expectedEdges});assert.equal(preview.plan_sha256,a.planSha256);assert.equal(preview.draft_sha256,a.sourceSha256);assert.equal(preview.policy_sha256,a.policySha256);assert.equal(preview.script_sha256,a.scriptSha256);assert.equal(preview.provenance_sha256,a.provenanceSha256);assert.equal(preview.route_binding_sha256,a.routeBindingSha256);}
 const scriptBytes=await readFile(path.join(evidence.bundle,'scene-script.json')),provenanceBytes=await readFile(path.join(evidence.bundle,'preview-provenance.json')),script=JSON.parse(scriptBytes),provenance=JSON.parse(provenanceBytes);
 assert.equal(hash(scriptBytes),a.scriptSha256);assert.equal(hash(provenanceBytes),a.provenanceSha256);assert.equal(provenance.route_binding_sha256,a.routeBindingSha256);assert.deepEqual(provenance.route_state_ids,intended.map(stable));assert.deepEqual(provenance.route_edge_ids,expectedEdges.map(stable));
 assert.equal(script.actions.at(-1).action,'stop');assert.equal(script.actions.at(-1).at_frame,expectedStop);assert.equal(script.actions.at(-1).deadline_frame,expectedStop+50944);
 const runtime=await readJson(path.join(evidence.render,'report.json'));assert.equal(runtime.result,'passed');assert.equal(runtime.route_state_count,intended.length);assert.equal(runtime.route_edge_count,intended.length-1);assert.deepEqual(runtime.route_state_ids,intended.map(stable));assert.equal(runtime.script_actions_completed,intended.length+1);
 const stop=runtime.requests.at(-1);assert.equal(stop.operation,'stop');assert.equal(stop.terminal,'executed');assert.ok(stop.submitted_frame>=expectedStop&&stop.settled_frame<=expectedStop+50944);
 for(const key of ['worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','host_completion_observation_complete'])assert.equal(runtime[key],true,key);
 for(const key of ['shutdown_sample_leases','shutdown_live_instances','provider_live','host_completion_dropped'])assert.equal(runtime[key],0,key);
 assert.equal(runtime.provider_opened,16);assert.equal(runtime.provider_closed,16);assert.equal(runtime.host_completion_count,intended.reduce((n,id)=>n+expectedCounts[s.draft.states.findIndex(st=>st.id===id)],0));
 const response=await fetch(c.origin+artifact.url,{headers:{'X-Bugu-Token':c.token},signal:AbortSignal.timeout(15000)});assert.equal(response.status,200);const wav=Buffer.from(await response.arrayBuffer());assert.equal(hash(wav),artifact.sha256);assert.equal(hash(wav),runtime.output_sha256);assert.equal(wav.subarray(8,12).toString(),'WAVE');
 Object.assign(evidence,{wavSha256:hash(wav),routeAudition:a,stopReceipt:stop,renderedFrames:runtime.rendered_frames,allSixteenSourcesResolved:runtime.resolved_sources.length===16,stopAndDrainageVerified:true});await persist('builds-progress.json',builds);return {s:result.session,evidence,artifact};
}
const STEMS=['harmony','bass','motif','percussion'];
const BASE=STATES.flatMap((state,i)=>STEMS.map((stem,j)=>({id:`layer-${i*4+j}-${stem}`,sound:`sound-${i*4+j}-${stem}`,gainDb:0,segment:`segment-${i}-${state}`})));
const REMOVED=BASE.slice(1),ADDED=[...BASE.slice(1,4),{id:'membership-harmony',sound:'sound-0-harmony',gainDb:0,segment:'segment-0-explore'},...BASE.slice(4)];
const GAIN=ADDED.map(l=>l.id==='membership-harmony'?{...l,gainDb:-12}:l);

function layer(s,id){const st=s.draft.states.find(st=>st.layers.some(l=>l.id===id));assert.ok(st);return {st,l:st.layers.find(l=>l.id===id)};}
function removeFields(s,id){const {st,l}=layer(s,id);return {stateId:st.id,segmentId:st.segment_id,layerId:id,expectedSoundId:l.sound_id,expectedGainDb:l.gain_db,expectedLayerCount:st.layers.length};}
function invariant(s){const cap=s.draft.layer_membership_edit;assert.equal(cap.schema,'bugu.sme.layer-membership-edit/v1');assert.equal(cap.min_tracks,1);assert.equal(cap.max_tracks,4);assert.equal(cap.max_total_tracks,16);const active=s.draft.states.flatMap(st=>st.layers.map(l=>l.sound_id));assert.equal(new Set([...active,...cap.available_sound_ids]).size,16);assert.equal(active.length+cap.available_sound_ids.length,16);}
async function member(c,s,type,fields,name){const next=await command(c,s,type,fields,name);invariant(next);assert.equal(next.draft.document_revision,s.draft.document_revision+1);assert.equal(next.artifact,null);return next;}

const ROUTE=['explore','tension','combat'];
const PORTABLE=REMOVED.map(l=>l.id==='layer-1-bass'?{...l,gainDb:-12}:l);
const intentions={routes:{default:RING,custom:ROUTE},layers:PORTABLE,counts:[3,4,4,4],cueTicks:[3001,3840,3840,3840],buildNames:['ordinary-default','ordinary-custom','cue-default','cue-custom']};
await persist('test-intentions.json',{...intentions,quality:{schema:'bugu.sme.build-quality/v1',sourceCount:16,assignedSources:15,unassignedSources:1,sourceQuality:'not_reported',nativeBankGeneration:81,sourceGeneration:1,storedStageCount:32,rawParsing:'Independent Python exact integers; all projected metrics compared directly',requiredGuards:['revision','source','policy','artifact','path','raw','route','exact-retry','request-collision','Build-input-custody','source-custody','retained-quality-custody','cancel','synthetic-native-failure','synthetic-final-receipt-EIO','dirty','draft-audition','history-only','old-review'],limitations:['No genuine composed fixtures supplied','DC warning is a genuine native observation from a generated source; silence/short availability parser guards remain synthetic','No browser/device/Live claim','No new native compilation or PCM oracle']}});
const exportsEvidence=[],guards=[];
function exportBody(s,id){return {requestId:id,expectedRevision:s.revision,artifactId:s.artifact?.id??'no-current-artifact',expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};}
async function rejectExport(c,s,label,body=exportBody(s,label)){
 const before=await api(c,`/api/sessions/${s.id}`),spawns=c.nativeSpawns.length;
 const r=await fetch(c.origin+`/api/sessions/${s.id}/export-runtime`,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/json'},body:JSON.stringify(body)}),v=await r.json();
 if(r.status===202){const t=await terminal(c,v.operationId,false);assert.equal(t.status,'failed',label);assert.equal(t.runtimeExport,undefined);assert.equal((await fetch(c.origin+`/api/runtime-exports/${t.id}`,{headers:{'X-Bugu-Token':c.token}})).status,404);}
 else assert.ok([400,409,422].includes(r.status),`${label}: ${r.status} ${JSON.stringify(v)}`);
 assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.equal(c.nativeSpawns.length,spawns);
 guards.push({label,httpStatus:r.status,code:v.error?.code??'failed-operation',noNativeWork:true,unchangedSession:true});await persist('guards.json',guards);
}
async function tamperGuard(c,s,file,label,descriptor){const original=await readFile(file);try{const changed=Buffer.from(original);changed[changed.length-1]^=1;await writeFile(file,changed);await rejectExport(c,s,label);if(descriptor){const r=await fetch(c.origin+descriptor.url,{headers:{'X-Bugu-Token':c.token}});assert.notEqual(r.status,200,label+' download');}}finally{await writeFile(file,original);}assert.equal(hash(await readFile(file)),hash(original));}
async function python(args,label){const child=spawn('python3',[path.join(here,'runtime-export-v3.oracles.py'),...args],{stdio:['ignore','pipe','pipe']});let stdout='',stderr='';child.stdout.on('data',b=>stdout+=b);child.stderr.on('data',b=>stderr+=b);const result=await deadline(new Promise((resolve,reject)=>{child.once('error',reject);child.once('close',(code,signal)=>resolve({code,signal}));}),960000,'Independent qualification deadline');await writeFile(path.join(root,`${label}-python.log`),stdout+stderr);assert.equal(result.code,0,stdout+stderr);}
async function performExport(c,s,b){
 const name=b.name,project=(await durable(c,s)).project.path,sourceBefore=await tree(project),before=await api(c,`/api/sessions/${s.id}`),diskBefore=durableFacts(await durable(c,s)),spawns=c.nativeSpawns.length;
 const body=exportBody(s,`export-${name}`),url=`/api/sessions/${s.id}/export-runtime`,accepted=await api(c,url,body);assert.equal((await api(c,url,body)).operationId,accepted.operationId);
 const result=await terminal(c,accepted.operationId),e=result.runtimeExport;assert.ok(e);assert.equal(result.kind,'runtime-export');assert.equal(e.schema,'bugu.sme.runtime-export/v1');assert.equal(e.mediaType,'application/zip');assert.equal(e.revision,s.revision);assert.equal(e.artifactId,s.artifact.id);assert.equal(e.sourceSha256,s.draft.draft_sha256);assert.equal(e.routeBindingSha256,s.artifact.routeAudition.routeBindingSha256);
 assert.equal((await api(c,url,body)).operationId,result.id);await rejectExport(c,s,`${name}-request-collision`,{...body,expectedRevision:s.revision+1});assert.equal(c.nativeSpawns.length,spawns);
 assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.deepEqual(durableFacts(await durable(c,s)),diskBefore);assert.deepEqual(await tree(project),sourceBefore);
 assert.equal((await fetch(c.origin+e.url)).status,401);const download=await fetch(c.origin+e.url,{headers:{'X-Bugu-Token':c.token}});assert.equal(download.status,200);const bytes=Buffer.from(await download.arrayBuffer());assert.equal(bytes.length,e.bytes);assert.equal(hash(bytes),e.sha256);assert.ok(bytes.length<=24*1024*1024);assert.equal(bytes.includes(Buffer.from(c.token)),false);
 const zip=path.join(root,`${name}.zip`);await writeFile(zip,bytes);const extract=path.join(root,`${name}-extracted`),input={name,zip,extract,sourceProject:project,build:b,session:s,export:e,pins,forbidden:[root,fixtures.ordinary,fixtures.cue,pins.projectV3.path]};
 const inputPath=path.join(root,`${name}-inspection-input.json`);await writeFile(inputPath,JSON.stringify(input,null,2)+'\n');await python(['inspect',inputPath],name);
 exportsEvidence.push({...input,forbidden:undefined,inspection:path.join(extract,'inspection.json'),noNativeWorkers:true,unchangedSourceSessionHistory:true});await persist('exports.json',exportsEvidence);return {...e,operationId:result.id};
}
const reviews=[];
const inspectBody=exportBody;
async function rejectInspect(c,s,label,body=inspectBody(s,'quality-guard-'+hash(label).slice(0,24))){
 const before=await api(c,`/api/sessions/${s.id}`),spawns=c.nativeSpawns.length;
 const r=await fetch(c.origin+`/api/sessions/${s.id}/inspect-build`,{method:'POST',headers:{'X-Bugu-Token':c.token,Origin:c.origin,'Content-Type':'application/json'},body:JSON.stringify(body)}),v=await r.json();
 if(r.status===202){const t=await terminal(c,v.operationId,false);assert.equal(t.status,'failed',label);assert.equal(t.buildQuality,undefined);}
 else {assert.ok([400,409,422].includes(r.status),`${label}: ${r.status} ${JSON.stringify(v)}`);assert.notEqual(v.error?.code,'invalid_id',label+' must reach intended guard');if(!label.endsWith('request-collision'))assert.notEqual(v.error?.code,'request_id_conflict',label+' must not collide with another request');}
 assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.equal(c.nativeSpawns.length,spawns);
 guards.push({label,httpStatus:r.status,code:v.error?.code??'failed-operation',noNativeWork:true,unchangedSession:true});await persist('guards.json',guards);
}
async function inspect(c,s,b){
 const before=await api(c,`/api/sessions/${s.id}`),diskBefore=durableFacts(await durable(c,s)),spawns=c.nativeSpawns.length;
 const body=inspectBody(s,`inspect-${b.name}`),url=`/api/sessions/${s.id}/inspect-build`,accepted=await api(c,url,body);
 assert.equal((await api(c,url,body)).operationId,accepted.operationId);
 const result=await terminal(c,accepted.operationId);assert.equal(result.kind,'inspect-build');assert.ok(result.buildQuality);assert.equal(result.buildQuality.schema,'bugu.sme.build-quality/v1');
 assert.equal((await api(c,url,body)).operationId,result.id);await rejectInspect(c,s,`${b.name}-request-collision`,{...body,expectedRevision:s.revision+1});
 assert.equal(c.nativeSpawns.length,spawns+1,'One genuine inspector, no build/runtime replay');const native=c.nativeSpawns.at(-1);assert.equal(native.command,pins.author.path);assert.ok(native.args.includes('inspect'));
 assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);assert.deepEqual(durableFacts(await durable(c,s)),diskBefore);
 const dir=path.join(c.config.workRoot,'operations',result.id),files=await tree(dir);
 const logs=files.files.filter(([f])=>f.endsWith('.stdout.log'));assert.equal(logs.length,1);const raw=path.join(dir,logs[0][0]);
 const captured=files.files.filter(([f])=>f.endsWith('.smebank'));assert.equal(captured.length,1);const bank=path.join(dir,captured[0][0]);
 const record={name:b.name,raw,bank,operation:result,session:s,build:b,pins,project:(await durable(c,s)).project.path,native};const input=path.join(root,`${b.name}-quality-input.json`);await persist(`${b.name}-quality-input.json`,record);
 const child=spawn('python3',[path.join(here,'build-quality-v3.oracles.py'),input],{stdio:['ignore','pipe','pipe']});let output='';child.stdout.on('data',b=>output+=b);child.stderr.on('data',b=>output+=b);const code=await deadline(new Promise((resolve,reject)=>{child.once('error',reject);child.once('close',resolve);}),30000,'Python quality verification');await writeFile(path.join(root,`${b.name}-quality-python.log`),output);assert.equal(code,0,output);
 reviews.push({name:b.name,operationId:result.id,raw,bank,independentPython:true,all16Sources:true,unchangedSourceSessionHistory:true});await persist('reviews.json',reviews);return result;
}
try{
 for(const name of ['ordinary','cue']){
  const owned=path.join(root,`${name}-owned-source`);await cp(fixtures[name],owned,{recursive:true,errorOnExist:true});const sourceBefore=await tree(owned);
  const c=await launch(`${name}-owner`,{projects:[{id:name,name,path:owned}]});assert.equal((await api(c,'/api/bootstrap')).capabilities.buildQualityV1,true);let s=(await op(c,'/api/sessions',{projectId:name,requestId:`open-${name}`})).session;
  await rejectInspect(c,s,`${name}-no-build`);let oldReview;
  for(const mode of ['default','custom']){
   const id=`${name}-${mode}`,built=await build(c,s,id,intentions.routes[mode],{custom:mode==='custom',expectedLayers:PORTABLE,expectedCounts:intentions.counts,expectedTicks:name==='cue'?intentions.cueTicks:undefined});s=built.s;
   for(const [label,change] of [['revision',{expectedRevision:s.revision+1}],['source',{expectedSourceSha256:'0'.repeat(64)}],['policy',{expectedPolicySha256:'0'.repeat(64)}],['artifact',{artifactId:'00000000-0000-0000-0000-000000000000'}],['path',{bankPath:'/tmp/escape.smebank'}],['raw',{rawReport:{}}],['route',{route:ROUTE}]])await rejectInspect(c,s,`${id}-invalid-${label}`,{...inspectBody(s,`${id}-${label}`),...change});
   if(oldReview){assert.notEqual(oldReview.buildQuality.artifactId,s.artifact.id);assert.equal((await api(c,`/api/sessions/${s.id}`)).buildQuality,undefined);assert.equal((await api(c,`/api/operations/${oldReview.id}`)).buildQuality,undefined);guards.push({label:`${id}-old-review-is-not-current-session`});}
   oldReview=await inspect(c,s,built.evidence);
   const reviewDir=path.join(c.config.workRoot,'operations',oldReview.id);
   for(const filename of ['bank.smebank','inspect-bank.stdout.log','inspect-diagnostics.json','quality-review.json','operation.json']){
    const file=path.join(reviewDir,filename),original=await readFile(file);try{const changed=Buffer.from(original);changed[changed.length-1]^=1;await writeFile(file,changed);const historical=await api(c,`/api/operations/${oldReview.id}`);assert.equal(historical.buildQuality,undefined,filename);assert.ok(historical.diagnostics.some(d=>d.code==='build_quality_unavailable'));}finally{await writeFile(file,original);}assert.deepEqual((await api(c,`/api/operations/${oldReview.id}`)).buildQuality,oldReview.buildQuality);guards.push({label:`${id}-quality-custody-${filename}`,restored:true});
   }
   // Existing runtime export consumer is reused once per fixture, not four PCM oracles.
   if(mode==='custom')await performExport(c,s,built.evidence);
   const dir=path.dirname(built.evidence.bundle);
   for(const [index,file] of [path.join(built.evidence.bundle,'bank.smebank'),path.join(built.evidence.bundle,'scene-script.json'),path.join(built.evidence.render,'report.json'),path.join(dir,'build-plan.json'),path.join(dir,'build-v3.stdout.log'),path.join(dir,'operation.json'),path.join(built.evidence.project,s.draft.states[0].layers[0].path),path.join(owned,s.draft.states[0].layers[0].path),path.join(owned,'source-provenance-v3.json')].entries()){
    const original=await readFile(file);try{const changed=Buffer.from(original);changed[changed.length-1]^=1;await writeFile(file,changed);await rejectInspect(c,s,`${id}-tamper-${index}-${path.basename(file)}`);}finally{await writeFile(file,original);}assert.equal(hash(await readFile(file)),hash(original));
   }
   const before=await api(c,`/api/sessions/${s.id}`),cancelled=await api(c,`/api/sessions/${s.id}/inspect-build`,inspectBody(s,`${id}-cancel`));await api(c,`/api/operations/${cancelled.operationId}/cancel`,{},200);const cancellation=await terminal(c,cancelled.operationId,false);assert.equal(cancellation.status,'cancelled');assert.equal(cancellation.buildQuality,undefined);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);guards.push({label:`${id}-cancelled-no-quality`});
  }
  if(name==='ordinary'){
   const holdBefore=await api(c,`/api/sessions/${s.id}`);const holdArm=new Promise(resolve=>{const listener=m=>{if(m?.receiptHoldArmed){c.child.off('message',listener);resolve();}};c.child.on('message',listener);});c.child.send({holdSuccessfulReceipt:true});await deadline(holdArm,5000,'Receipt hold arm');const paused=new Promise(resolve=>{const listener=m=>{if(m?.receiptPaused){c.child.off('message',listener);resolve(m.receiptPaused);}};c.child.on('message',listener);});const holding=await api(c,`/api/sessions/${s.id}/inspect-build`,inspectBody(s,'synthetic-delayed-success-receipt'));const pause=await deadline(paused,30000,'Successful receipt hold');assert.equal(pause.operationId,holding.operationId);try{const mid=await api(c,`/api/operations/${holding.operationId}`);assert.equal(mid.status,'running');assert.equal(mid.buildQuality,undefined);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),holdBefore);}finally{c.child.send({releaseSuccessfulReceipt:true});}const published=await terminal(c,holding.operationId);assert.ok(published.buildQuality);assert.equal(published.receiptStatus,'persisted');assert.deepEqual(await api(c,`/api/sessions/${s.id}`),holdBefore);guards.push({label:'synthetic-delayed-successful-receipt-never-exposes-unpersisted-review',synthetic:true,midFinalizationStatus:'running',midFinalizationReview:false,finalPersistedReview:true});
   const nativeBefore=await api(c,`/api/sessions/${s.id}`);const nativeArm=new Promise(resolve=>{const listener=m=>{if(m?.nativeFailureArmed){c.child.off('message',listener);resolve();}};c.child.on('message',listener);});c.child.send({injectNativeFailure:true});await deadline(nativeArm,5000,'Native corruption fault arm');const nativeFailed=await op(c,`/api/sessions/${s.id}/inspect-build`,inspectBody(s,'synthetic-corrupt-captured-bank'),false);assert.equal(nativeFailed.status,'failed');assert.equal(nativeFailed.buildQuality,undefined);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),nativeBefore);assert.notEqual(c.nativeCloses.at(-1).code,0);guards.push({label:'synthetic-operation-owned-bank-corruption-real-native-failure',synthetic:true,nativeExit:c.nativeCloses.at(-1),sourceUntouched:true});
   const postflightBefore=await api(c,`/api/sessions/${s.id}`);const postflightArm=new Promise(resolve=>{const listener=m=>{if(m?.postflightFailureArmed){c.child.off('message',listener);resolve();}};c.child.on('message',listener);});c.child.send({injectPostflightFailure:true});await deadline(postflightArm,5000,'Postflight corruption fault arm');const postflightFailed=await op(c,`/api/sessions/${s.id}/inspect-build`,inspectBody(s,'synthetic-postflight-captured-bank'),false);assert.equal(postflightFailed.status,'failed');assert.equal(postflightFailed.buildQuality,undefined);assert.ok(postflightFailed.diagnostics.some(d=>d.code==='quality_report_changed'));assert.deepEqual(await api(c,`/api/sessions/${s.id}`),postflightBefore);assert.equal(c.nativeCloses.at(-1).code,0);guards.push({label:'synthetic-successful-native-postflight-bank-corruption',synthetic:true,nativeExit:c.nativeCloses.at(-1),sourceUntouched:true,noReviewExposed:true});
   const before=await api(c,`/api/sessions/${s.id}`);const armed=new Promise(resolve=>{const listener=m=>{if(m?.receiptFailureArmed){c.child.off('message',listener);resolve();}};c.child.on('message',listener);});c.child.send({injectReceiptFailure:true});await deadline(armed,5000,'Receipt injection arm');const failed=await op(c,`/api/sessions/${s.id}/inspect-build`,inspectBody(s,'synthetic-receipt-eio'),false);assert.equal(failed.status,'failed');assert.equal(failed.receiptStatus,'failed');assert.equal(failed.buildQuality,undefined);assert.ok(failed.diagnostics.some(d=>d.code==='receipt_persistence_failed'));assert.equal(c.receiptFailures.length,1);assert.deepEqual(await api(c,`/api/sessions/${s.id}`),before);guards.push({label:'synthetic-final-receipt-EIO',synthetic:true,fault:c.receiptFailures[0]});
  }
  s=await command(c,s,'set-layer-gain',{stateId:'explore',segmentId:'segment-0-explore',layerId:'layer-1-bass',expectedGainDb:-12,gainDb:-9},`${name}-dirty`);await rejectInspect(c,s,`${name}-dirty`);
  s=await command(c,s,'undo',{},`${name}-undo-history-only`);assert.equal(s.draft.source_dirty,false);assert.equal(s.draft.history_dirty,true);await rejectInspect(c,s,`${name}-history-only-dirty`);
  const audition=await op(c,`/api/sessions/${s.id}/draft-audition`,{requestId:`${name}-draft-audition`,expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,route:routeRequest(s,ROUTE)});s=audition.session;assert.ok(s.artifact.draftAudition);await rejectInspect(c,s,`${name}-draft-audition-artifact`);
  await c.stop();assert.deepEqual(await tree(owned),sourceBefore);
  const restart=await launch(`${name}-restart`,{recoverFrom:c.config.workRoot,projects:[{id:name,name,path:owned}]});assert.equal(restart.nativeSpawns.length,0);const recovery=await api(restart,'/api/recovery');if(name==='ordinary'){assert.equal(recovery.diskRecovery.status,'blocked');}else{assert.equal(recovery.diskRecovery.status,'available');const candidate=recovery.diskRecovery.candidates.find(x=>x.id===s.id);assert.ok(candidate&&!candidate.blocked);const restored=(await op(restart,'/api/recovery/restore',{candidateId:candidate.id,requestId:`restore-${name}`})).session;assert.equal(restored.artifact,null);await rejectInspect(restart,restored,`${name}-history-only`);}await restart.stop();guards.push({label:`${name}-restart-no-inspect-no-automatic-build`});
 }
 // Genuine native warning observation from a generated test signal, not an injected report.
 const warningOwned=path.join(root,'warning-owned-source');await cp(fixtures.ordinary,warningOwned,{recursive:true,errorOnExist:true});const warningOriginal=await tree(warningOwned);
 const wc=await launch('warning-owner',{projects:[{id:'warning',name:'Warning fixture original',path:warningOwned}]});let ws=(await op(wc,'/api/sessions',{projectId:'warning',requestId:'warning-open'})).session;
 const signal=Buffer.alloc(44+384000*2);signal.write('RIFF');signal.writeUInt32LE(signal.length-8,4);signal.write('WAVEfmt ',8);signal.writeUInt32LE(16,16);signal.writeUInt16LE(1,20);signal.writeUInt16LE(1,22);signal.writeUInt32LE(48000,24);signal.writeUInt32LE(96000,28);signal.writeUInt16LE(2,32);signal.writeUInt16LE(16,34);signal.write('data',36);signal.writeUInt32LE(384000*2,40);for(let n=44;n<signal.length;n+=2)signal.writeInt16LE(3277,n);await writeFile(path.join(root,'generated-dc-warning.wav'),signal);
 const manifest={schema:'bugu.sme.media-update-upload/v1',requestId:'warning-media-update',name:'DC warning test copy',expectedRevision:ws.revision,expectedDraftSha256:ws.draft.draft_sha256,expectedPlanSha256:ws.draft.plan_sha256,acknowledged:true,soundId:'sound-1-bass',filename:'generated-dc-warning.wav',bytes:signal.length,sha256:hash(signal),license:'Generated constant test signal for local qualification; no third-party recording'};
 const mb=Buffer.from(JSON.stringify(manifest)),head=Buffer.alloc(12);head.write('BUGUMED1');head.writeUInt32LE(mb.length,8);const upload=Buffer.concat([head,mb,signal]);
 const response=await fetch(wc.origin+`/api/sessions/${ws.id}/update-media`,{method:'POST',headers:{Origin:wc.origin,'Content-Type':'application/octet-stream','X-Bugu-Token':wc.token,'X-Bugu-Request-Id':manifest.requestId,'X-Bugu-Import-Name':encodeURIComponent(manifest.name),'X-Bugu-Instance-Id':wc.instanceId,'X-Bugu-Archive-Bytes':String(upload.length),'X-Bugu-Archive-Sha256':hash(upload),'X-Bugu-Media-Manifest':encodeURIComponent(JSON.stringify(manifest))},body:upload,signal:AbortSignal.timeout(20000)});const accepted=await response.json();assert.equal(response.status,202,JSON.stringify(accepted));const update=await terminal(wc,accepted.operationId);ws=update.session;assert.equal(ws.draft.dirty,false);assert.notEqual((await durable(wc,ws)).project.path,warningOwned);
 const warningBuilt=await build(wc,ws,'ordinary-native-warning',ROUTE,{custom:true,expectedLayers:PORTABLE,expectedCounts:intentions.counts});ws=warningBuilt.s;const warningReview=await inspect(wc,ws,warningBuilt.evidence);const warningSound=warningReview.buildQuality.sounds.find(x=>x.soundId==='sound-1-bass');assert.equal(warningSound.assignments.length,1);assert.equal(warningSound.sourceSha256,hash(signal));assert.equal(warningSound.normalized.verdict,'warn');assert.ok(warningSound.normalized.warnings>0);assert.ok(warningSound.normalized.dc.value>0.09);assert.ok(warningReview.buildQuality.summary.warningStages>0);await persist('genuine-warning.json',{manifest,operationId:update.id,buildOperationId:warningBuilt.evidence.operationId,inspectionOperationId:warningReview.id,nativeWarnings:warningReview.buildQuality.summary.warningStages,sound:warningSound,generatedTestSignal:true,syntheticReport:false,assignedSource:true});await wc.stop();assert.deepEqual(await tree(warningOwned),warningOriginal);
 for(const name of ['ordinary','cue'])assert.deepEqual(await tree(fixtures[name]),originals[name]);for(const pin of Object.values(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256);
 assert.deepEqual(await backendIdentity(),backendBefore,'Backend changed during qualification; rerun fresh.');assert.deepEqual(Object.fromEntries(await Promise.all(harnessNames.map(async f=>[f,hash(await readFile(path.join(here,f)))]))),harnessBefore,'Harness changed during qualification; rerun fresh.');
 const auditFiles=(await tree(root)).files;for(const [relative] of auditFiles){const bytes=await readFile(path.join(root,relative));for(const c of contexts)assert.equal(bytes.includes(Buffer.from(c.token)),false,`Launch token leaked into ${relative}`);}await persist('token-audit.json',{status:'passed',filesChecked:auditFiles.length,launchTokensChecked:contexts.length,secretMaterialStored:false});
 await persist('report.json',{status:'passed',reviews,builds,exports:exportsEvidence,guards,events,limitations:['No new PCM oracle; existing extracted consumer verifies report and WAV identity.','No device/browser/Live claims.','Genuine DC-warning source covered; silence/short availability guards are separately labeled synthetic parser tests.']});console.log('PASS: genuine saved Build inspection, independent Python raw provenance projection, runtime handoff.');
}catch(error){await persist('failure.json',{error:String(error),stack:error.stack,builds,reviews,guards,events});throw error;}finally{const cleanup=[];for(const c of contexts){try{await c.stop();cleanup.push({name:c.name,pid:c.pid,status:'stopped'});}catch(error){cleanupFailed=true;cleanup.push({name:c.name,pid:c.pid,status:'unconfirmed',error:String(error)});}}await persist('cleanup.json',cleanup);if(cleanupFailed)throw Error('Unconfirmed cleanup; preserve evidence.');}
