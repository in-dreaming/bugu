/** Real HTTP and pinned subprocess wiring, SYNTHETIC fixtures only.
 * These tests are not native authoring, runtime, or audible-audio evidence.
 * All fixtures and subprocess logs are retained by fixtureDirectory.
 */
import {constantTempoFacts} from '../constant_tempo.ts';
import test from 'node:test';
import http from 'node:http';
import fsPromises from 'node:fs/promises';
import {syncBuiltinESMExports} from 'node:module';
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import assert from 'node:assert/strict';
import path from 'node:path';
import {mkdir,readFile,writeFile,readdir,chmod,realpath} from 'node:fs/promises';
import {startServer} from '../server.ts';
import {sha256} from '../safety.ts';
import {initialV3Plan} from '../graph_v3.ts';
import {OperationReceipt} from '../operation_receipt.ts';
import {fixtureDirectory} from './test-helpers.mjs';
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
const policy={schema:'bugu.sme.scene-author/v3',profile:'bounded-directed-scene/v1',generator:'bugu.sme.graph-preview/v1',default_route:'lowest-edge-id/v1'};
async function fixture(t,{mode='valid',runtime=true,cue=false,overlay=false,bpm,legacyTempo=false}={}){
 const root=path.resolve(await fixtureDirectory('draft-audition-http')),project=path.join(root,'project'),workRoot=path.join(root,'work'),callsFile=path.join(root,'calls.jsonl');
 await mkdir(project);const source='name = "Synthetic route guard fixture"\n',policyText=JSON.stringify(bpm?{...policy,profile:'bounded-directed-constant-tempo/v1',generator:'bugu.sme.graph-constant-tempo-preview/v1',bpm}:cue?{...policy,profile:'bounded-directed-cue-exit/v1',generator:'bugu.sme.graph-cue-preview/v1'}:policy)+'\n';
 // Native-shaped content bindings for the transparent mock. These tiny media
 // and history payloads remain synthetic, not native replay/audio evidence.
 await mkdir(path.join(project,'media'));await mkdir(path.join(project,'.sme-v3-history'));
 const sources=[];for(const id of ['one','two','three',...Array.from({length:13},(_,i)=>'unused-'+i)]){const bytes=Buffer.from('SYNTHETIC guard media '+id),name='media/'+id+'.wav';await writeFile(path.join(project,name),bytes);sources.push({sound:'sound-'+id,path:name,bytes:bytes.length,sha256:sha256(bytes)});}
 const origin=source,journal=JSON.stringify({schema:'bugu.sme.graph-project-history/v3',origin_source_sha256:sha256(origin),policy_sha256:sha256(policyText),generations:[5,7].map(revision=>({plan:JSON.stringify({schema:'bugu.sme.graph-project-plan/v3',expected_revision:revision-2,actions:[]}),after_project_sha256:sha256(source),after_revision:revision}))})+'\n';
 await writeFile(path.join(project,'.sme-v3-history/origin.toml'),origin);await writeFile(path.join(project,'.sme-v3-history/journal.json'),journal);
 const authority={schema:'bugu.sme.graph-project/v3',scope:'content_binding_and_complete_replay_not_signed_ancestry',project_sha256:sha256(source),origin_source_sha256:sha256(origin),policy_sha256:sha256(policyText),journal_sha256:sha256(journal),saved_revision:7,generation:2,sources,retained_files:sources.map(({sound,...entry})=>entry).sort((a,b)=>a.path<b.path?-1:1),retained_directories:['media']};
 let history=JSON.stringify(authority)+'\n';
 for(const [name,text] of Object.entries({'project.toml':source,'author-spec.json':policyText,'source-provenance-v3.json':history}))await writeFile(path.join(project,name),text);
 const plan=initialV3Plan(sha256(source),sha256(policyText),sha256(history),7);
 const draft={schema:'bugu.sme.web-draft/v3',base_project_sha256:sha256(source),draft_sha256:sha256(source),policy_sha256:sha256(policyText),authority_sha256:sha256(history),plan_sha256:sha256(JSON.stringify(plan)+'\n'),document_revision:7,saved_revision:7,dirty:false,source_dirty:false,history_dirty:false,can_undo:true,can_redo:true,published:false,validation_status:'not_run',generation:2,
 layer_gain_edit:{schema:'bugu.sme.layer-gain-edit/v1',min_db:-60,max_db:0,step_db:1},states:['one','two','three'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,path:`media/${id}.wav`,gain_db:-6}]})),
 edges:[{id:'e-one',from:'one',to:'two'},{id:'e-two',from:'two',to:'three'},{id:'e-three',from:'one',to:'three'},{id:'e-four',from:'three',to:'two'}],initial_state:'one',route:{state_ids:['one','two','three'],edge_ids:['e-one','e-two']},script_sha256:'d'.repeat(64),provenance_sha256:'e'.repeat(64),route_binding_sha256:'f'.repeat(64)};
 if(bpm){draft.constant_tempo=constantTempoFacts(bpm);if(!legacyTempo)draft.constant_tempo_edit={schema:'bugu.sme.constant-tempo-edit/v1'};}
 if(cue)draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',sample_rate:48000,ppq:960,bpm:120,frames_per_tick:25,min_tick:2880,max_tick:4608,states:draft.states.map((s,i)=>({state:s.id,segment:s.segment_id,cue:'cue-'+s.id,tick:2880+i*480,frame:(2880+i*480)*25}))};
 if(overlay){
  const wav=Buffer.alloc(46);wav.write('RIFF');wav.writeUInt32LE(38,4);wav.write('WAVEfmt ',8);wav.writeUInt32LE(16,16);wav.writeUInt16LE(1,20);wav.writeUInt16LE(1,22);wav.writeUInt32LE(48000,24);wav.writeUInt32LE(96000,28);wav.writeUInt16LE(2,32);wav.writeUInt16LE(16,34);wav.write('data',36);wav.writeUInt32LE(2,40);
  await writeFile(path.join(project,'stinger.wav'),wav);draft.stinger_overlay={definition:JSON.stringify({schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:'0000000000000101',source_path:'stinger.wav',audio_sha256:sha256(wav),frames:1,sync:'next_beat'}),runtime_qualified:false,requires_explicit_overlay_bundle:true};
 }
 // Include the optional retained overlay in the authority before pinning the
 // mock response and initial plan. No ledger is present in these legacy cases.
 if(overlay){const bytes=await readFile(path.join(project,'stinger.wav'));authority.retained_files.push({path:'stinger.wav',bytes:bytes.length,sha256:sha256(bytes)});history=JSON.stringify(authority)+'\n';await writeFile(path.join(project,'source-provenance-v3.json'),history);plan.expected_provenance_sha256=sha256(history);draft.authority_sha256=sha256(history);draft.plan_sha256=sha256(JSON.stringify(plan)+'\n');}
 const executable=path.join(root,'fake-native.mjs');
 const script=`#!${await realpath(process.execPath)}
import fs from 'node:fs';import crypto from 'node:crypto';
const args=process.argv.slice(2),arg=k=>args[args.indexOf(k)+1],operation=arg('--operation');
const planFile=args.includes('--plan')?arg('--plan'):null,planText=planFile?fs.readFileSync(planFile,'utf8'):null,plan=planText?JSON.parse(planText):null;
fs.appendFileSync(${JSON.stringify(callsFile)},JSON.stringify({operation,args,planFile,planText,plan,project:arg('--project'),pid:process.pid})+'\\n');
const raw=${JSON.stringify(draft)},mode=${JSON.stringify(mode)};
if(operation==='build'&&!mode.startsWith('success')){process.stderr.write('Synthetic build intentionally stops before bundle/runtime.\\n');process.exit(23);}
if(planText)raw.plan_sha256=crypto.createHash('sha256').update(planText).digest('hex');
const aud=arg('--project')?.endsWith('/input-project');
let gain=-6,history=[];
for(const action of plan?.actions||[]){
 if(action.operation==='set_layer_gain'){history.push(gain);gain=action.set_layer_gain.gain_db;}
 else if(action.operation==='undo')gain=history.pop()??-6;
 else if(action.operation==='redo')gain=-12;
}
raw.states[0].layers[0].gain_db=gain;raw.document_revision=raw.saved_revision+(plan?.actions.length||0);raw.history_dirty=Boolean(plan?.actions.length);raw.source_dirty=gain!==-6;raw.dirty=raw.source_dirty||raw.history_dirty;raw.draft_sha256=raw.source_dirty?crypto.createHash('sha256').update('synthetic gain '+gain).digest('hex'):raw.base_project_sha256;
if(plan?.route){
 raw.route.state_ids=plan.route;raw.route.edge_ids=plan.route.slice(1).map((id,i)=>raw.edges.find(e=>e.from===plan.route[i]&&e.to===id).id);
 raw.script_sha256='1'.repeat(64);raw.provenance_sha256='2'.repeat(64);raw.route_binding_sha256='3'.repeat(64);
}
if(aud){
 if(mode==='alternative')raw.route={state_ids:['one','three','two'],edge_ids:['e-three','e-four']};
 if(mode==='gain')raw.states[0].layers[0].gain_db=-17;
 if(mode==='history')raw.can_undo=false;
 if(mode==='generation')raw.generation++;
 if(mode==='layout')raw.author_layout={schema:'bugu.sme.canvas-layout/v1',positions:[]};
 if(mode==='capability')delete raw.layer_gain_edit;
 if(mode==='cue'){raw.cue_timing.states[0].tick+=1;raw.cue_timing.states[0].frame+=25;}
 if(mode==='script')raw.script_sha256='a'.repeat(64);
 if(mode==='plan-tamper')fs.appendFileSync(planFile,' ');
 if(mode==='capture-tamper')fs.appendFileSync(arg('--project')+'/project.toml','# tampered\\n');
 if(mode==='sleep')await new Promise(resolve=>setTimeout(resolve,30000));
}
if(mode.startsWith('success')){
 const {syntheticBundle,syntheticZeroHopRuntime}=await import(${JSON.stringify(new URL('./draft-audition-synthetic-fixture.mjs',import.meta.url).href)});
 if(args.includes('--bundle')){
  const dir=arg('--bundle'),files=Object.fromEntries(fs.readdirSync(dir).map(name=>[name,fs.readFileSync(dir+'/'+name)]));
  const {report,wav}=syntheticZeroHopRuntime(files);if(raw.constant_tempo){report.constant_tempo=raw.constant_tempo;report.held_loop_boundary=false;report.loop_boundary_frame=null;report.loop_post_boundary_frames=0;for(const source of report.resolved_sources)source.frames=raw.constant_tempo.loop_frames;}if(mode==='success-invalid-runtime')report.worker_joined=false;
  const out=arg('--output-dir');fs.mkdirSync(out);fs.writeFileSync(out+'/output.wav',wav);fs.writeFileSync(out+'/report.json',JSON.stringify(report));process.stdout.write('SYNTHETIC runtime only');process.exit(0);
 }
 const result=syntheticBundle(raw,${JSON.stringify(policyText)});Object.assign(raw,result.draft);
 if(operation==='build'){const out=arg('--output-dir');fs.mkdirSync(out);for(const [name,data]of Object.entries(result.files))fs.writeFileSync(out+'/'+name,data);process.stdout.write(JSON.stringify(result.summary));process.exit(0);}
}
process.stdout.write(JSON.stringify(raw)+'\\n');
`;
 await writeFile(executable,script);await chmod(executable,0o700);
 // Production accepts only ELF pins. This transparent test-owned launcher does
 // not weaken verification; its source, binary and Node script remain evidence.
 const launcher=path.join(root,'mock-native'),launcherSource=launcher+'.c';
 await writeFile(launcherSource,`#include <unistd.h>\n#include <stdlib.h>\nint main(int argc,char **argv){char **a=calloc(argc+2,sizeof(char*));a[0]=${JSON.stringify(await realpath(process.execPath))};a[1]=${JSON.stringify(executable)};for(int i=1;i<argc;i++)a[i+1]=argv[i];execv(a[0],a);return 127;}\n`);
 const compiled=await promisify(execFile)('cc',[launcherSource,'-O0','-o',launcher]);await writeFile(launcher+'.compile.log',compiled.stdout+compiled.stderr);
 const pin={path:launcher,sha256:sha256(await readFile(launcher))};
 const server=await startServer({workRoot,projects:[{id:'graph',name:'Synthetic graph',path:project}],executables:{author:pin,preview:pin,runtime:pin,projectV3:pin,prepareWavV1:pin,stemCheckV1:pin,...(runtime?{runtimeV3:pin}:{})}});
 let closePromise;const close=()=>closePromise??=server.close();t.after(close);
 async function api(url,body){const response=await fetch(server.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':server.token,...(body===undefined?{}:{Origin:server.origin,'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(5000)});return {status:response.status,value:await response.json()};}
 async function terminal(id){const end=Date.now()+10000;while(Date.now()<end){const result=await api('/api/operations/'+id);assert.equal(result.status,200);if(result.value.status!=='running')return result.value;await pause(20);}throw Error('Mock operation did not terminate: '+id);}
 const opened=await api('/api/sessions',{projectId:'graph',requestId:'open'});assert.equal(opened.status,202,JSON.stringify(opened));const operation=await terminal(opened.value.operationId);assert.equal(operation.status,'succeeded',JSON.stringify(operation));const session=operation.session;
 const route={stateIds:['one','three','two'],expectedSourceSha256:draft.draft_sha256,expectedPolicySha256:draft.policy_sha256};
 async function calls(){return (await readFile(callsFile,'utf8')).trim().split('\n').filter(Boolean).map(JSON.parse);}
 return {root,project,workRoot,server,close,api,terminal,session,route,calls,audition:'/api/sessions/'+session.id+'/draft-audition',body:(current=session,patch={})=>({requestId:'audition',expectedRevision:current.revision,expectedDraftSha256:current.draft.draft_sha256,expectedPlanSha256:current.draft.plan_sha256,...patch}),async unchanged(before=session){const current=(await api('/api/sessions/'+session.id)).value;assert.deepEqual(current.draft,before.draft);assert.equal(current.revision,before.revision);assert.equal(current.actionCount,before.actionCount);assert.deepEqual(current.validation,before.validation);assert.equal(current.artifact,null);assert.equal(await readFile(path.join(project,'project.toml'),'utf8'),source);assert.equal(await readFile(path.join(project,'source-provenance-v3.json'),'utf8'),history);const persisted=JSON.parse(await readFile(path.join(workRoot,'sessions',session.id+'.restart.json'),'utf8'));assert.equal(persisted.plan.actions.length,before.actionCount);assert.equal(Object.hasOwn(persisted.plan,'route'),false);const bootstrap=(await api('/api/bootstrap')).value;assert.equal(bootstrap.projects.length,1);}};
}
async function change(f,s,type='set-layer-gain',requestId='edit'){
 const action=type==='set-layer-gain'?{type,stateId:'one',segmentId:'segment-one',layerId:'layer-one',expectedGainDb:s.draft.states[0].layers[0].gain_db,gainDb:-12,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}:{type};
 const accepted=await f.api('/api/sessions/'+s.id+'/commands',{requestId,expectedRevision:s.revision,action});assert.equal(accepted.status,202,JSON.stringify(accepted));const done=await f.terminal(accepted.value.operationId);assert.equal(done.status,'succeeded',JSON.stringify(done));return done.session;
}
const routeFor=(s,stateIds=['one','three','two'])=>({stateIds,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});
async function attempted(f,s,patch={}){const accepted=await f.api(f.audition,f.body(s,patch));assert.equal(accepted.status,202,JSON.stringify(accepted));const done=await f.terminal(accepted.value.operationId);assert.equal(done.kind,'draft-audition');assert.equal(done.status,'failed',JSON.stringify(done));assert.equal(done.artifact,undefined);assert.equal(done.publication,undefined);assert.equal(done.receiptStatus,'persisted');await f.unchanged(s);return done;}

test('draft capability requires both pins, while saved Build remains saved-only',async t=>{
 for(const runtime of [true,false]){const f=await fixture(t,{runtime});const bootstrap=(await f.api('/api/bootstrap')).value;assert.equal(bootstrap.capabilities.draftAuditionV3,runtime);assert.equal(bootstrap.capabilities.buildSavedOnly,true);if(!runtime){const before=await f.calls(),dirs=await readdir(path.join(f.workRoot,'operations'));const r=await f.api(f.audition,f.body());assert.equal(r.status,409);assert.equal(r.value.error.code,'draft_audition_unavailable');assert.deepEqual(await f.calls(),before);assert.deepEqual(await readdir(path.join(f.workRoot,'operations')),dirs);}}
});
test('malformed identities, route fields, unsupported author inputs and stale draft reject before admission',async t=>{
 const f=await fixture(t),before=await f.calls(),dirs=await readdir(path.join(f.workRoot,'operations'));
 const invalid=[{plan:{}},{source:'x'},{triggerAtFrame:0},{extra:true},{expectedRevision:0},{expectedRevision:999},{expectedDraftSha256:'1'.repeat(64)},{expectedPlanSha256:'2'.repeat(64)},{expectedPlanSha256:'invalid'},...Object.keys(f.body()).map(k=>({[k]:undefined})),...([null,{}, {...f.route,extra:true},{...f.route,stateIds:[]},{...f.route,stateIds:['two']},{...f.route,stateIds:['one','missing']},{...f.route,stateIds:['one','one']},{...f.route,expectedSourceSha256:'0'.repeat(64)},{...f.route,expectedPolicySha256:'0'.repeat(64)}].map(route=>({route})))];
 for(const [i,patch] of invalid.entries()){const r=await f.api(f.audition,f.body(f.session,{requestId:'invalid-'+i,...patch}));assert.ok(r.status>=400&&r.status<500,JSON.stringify(r));}
 assert.deepEqual(await f.calls(),before);assert.deepEqual(await readdir(path.join(f.workRoot,'operations')),dirs);await f.unchanged();
});
test('unsupported Stinger rejects before any operation or process',async t=>{const f=await fixture(t,{overlay:true}),before=await f.calls(),dirs=await readdir(path.join(f.workRoot,'operations'));const r=await f.api(f.audition,f.body());assert.equal(r.status,409);assert.equal(r.value.error.code,'unsupported_draft_audition');assert.deepEqual(await f.calls(),before);assert.deepEqual(await readdir(path.join(f.workRoot,'operations')),dirs);});

for(const dirty of ['clean','source','history'])for(const custom of [false,true])test(`${dirty} draft ${custom?'custom':'default'} uses exactly one captured full plan for preview/build without authoring`,async t=>{
 const f=await fixture(t,{cue:true});let s=f.session;if(dirty!=='clean')s=await change(f,s);if(dirty==='history')s=await change(f,s,'undo','undo');assert.equal(s.draft.source_dirty,dirty==='source');assert.equal(s.draft.history_dirty,dirty!=='clean');
 const before=(await f.calls()).length;await attempted(f,s,custom?{route:routeFor(s)}:{});const calls=(await f.calls()).slice(before);assert.deepEqual(calls.map(c=>c.operation),['preview','build']);assert.equal(calls[0].project,calls[1].project);assert.notEqual(calls[0].project,f.project);assert.equal(calls[0].planFile,calls[1].planFile);assert.equal(calls[0].planText,calls[1].planText);assert.equal(calls[0].plan.actions.length,s.actionCount);assert.equal(Object.hasOwn(calls[0].plan,'route'),custom);
 const operationDir=path.dirname(calls[0].planFile),names=await readdir(operationDir);assert.ok(!names.includes('publication.json'));assert.ok(!names.includes('saved-project'));assert.ok(!names.includes('private-validation-candidate'));const input=JSON.parse(await readFile(path.join(operationDir,'draft-audition-input.json')));assert.equal(input.draftAudition.draftPlanSha256,s.draft.plan_sha256);assert.equal(input.draftAudition.documentRevision,s.draft.document_revision);
});
for(const mode of ['alternative','gain','history','generation','layout','capability','cue','script','plan-tamper','capture-tamper'])test('default native draft replay rejects '+mode+' before build',async t=>{
 const f=await fixture(t,{mode,cue:true}),s=await change(f,f.session),before=(await f.calls()).length;const done=await attempted(f,s);assert.ok(done.diagnostics.some(d=>['draft_preview_mismatch','route_preview_mismatch','draft_input_changed','invalid_preview','preview_mismatch'].includes(d.code)),JSON.stringify(done));assert.deepEqual((await f.calls()).slice(before).map(c=>c.operation),['preview']);
});
for(const stateIds of [['one'],['one','three','two','three','two']])test('dirty operation-local route preserves zero-hop or repeated authored occurrences',async t=>{const f=await fixture(t),s=await change(f,f.session),before=(await f.calls()).length;await attempted(f,s,{route:routeFor(s,stateIds)});const calls=(await f.calls()).slice(before);assert.deepEqual(calls.map(c=>c.operation),['preview','build']);assert.deepEqual(calls[0].plan.route,stateIds);assert.deepEqual(calls[0].plan.actions,calls[1].plan.actions);});

test('old exact request retries resolve after newer edits; changed bodies conflict and unknown stale requests allocate nothing',async t=>{
 const f=await fixture(t),body=f.body(),accepted=await f.api(f.audition,body);assert.equal(accepted.status,202);await f.terminal(accepted.value.operationId);const s=await change(f,f.session),before=await f.calls(),dirs=await readdir(path.join(f.workRoot,'operations'));
 assert.deepEqual((await f.api(f.audition,body)).value,accepted.value);const conflict=await f.api(f.audition,{...body,expectedPlanSha256:s.draft.plan_sha256});assert.equal(conflict.status,409);assert.equal(conflict.value.error.code,'request_id_conflict');const stale=await f.api(f.audition,{...body,requestId:'never-started'});assert.equal(stale.status,409);assert.equal(stale.value.error.code,'stale_revision');assert.deepEqual(await f.calls(),before);assert.deepEqual(await readdir(path.join(f.workRoot,'operations')),dirs);await f.unchanged(s);
});
test('draft cancellation during preview reaps subprocess, persists failure, prevents build and preserves retry owner',async t=>{
 const f=await fixture(t,{mode:'sleep'}),s=await change(f,f.session),body=f.body(s),before=(await f.calls()).length,accepted=await f.api(f.audition,body);assert.equal(accepted.status,202);const id=accepted.value.operationId;
 assert.deepEqual((await f.api(f.audition,body)).value,accepted.value);const until=Date.now()+5000;while((await f.calls()).length===before&&Date.now()<until)await pause(20);const running=(await f.api('/api/operations/'+id)).value;assert.equal(running.cancellable,true);
 const busy=await f.api(f.audition,{...body,requestId:'another'});assert.equal(busy.value.error.code,'operation_busy');assert.equal((await f.api('/api/operations/'+id+'/cancel',{})).status,200);const done=await f.terminal(id);assert.equal(done.status,'cancelled',JSON.stringify(done));assert.equal(done.receiptStatus,'persisted');assert.equal(done.artifact,undefined);assert.deepEqual((await f.calls()).slice(before).map(c=>c.operation),['preview']);assert.deepEqual((await f.api(f.audition,body)).value,accepted.value);await f.unchanged(s);
});
async function successful(f,s=f.session){const accepted=await f.api(f.audition,f.body(s,{route:routeFor(s,['one'])}));assert.equal(accepted.status,202,JSON.stringify(accepted));const done=await f.terminal(accepted.value.operationId);assert.equal(done.status,'succeeded',JSON.stringify(done));assert.ok(done.artifact?.draftAudition);const response=await fetch(f.server.origin+done.artifact.url,{headers:{'X-Bugu-Token':f.server.token}});assert.equal(response.status,200);assert.equal(sha256(Buffer.from(await response.arrayBuffer())),done.artifact.sha256);return done;}
async function rejectedFetch(f,artifact){const response=await fetch(f.server.origin+artifact.url,{headers:{'X-Bugu-Token':f.server.token}});assert.ok(response.status>=400,`Unexpected served audio ${response.status}`);return response.json();}
test('SYNTHETIC successful native-shaped boundary yields bound dirty audio, never portable or saved Build',async t=>{
 const f=await fixture(t,{mode:'success'}),s=await change(f,f.session),done=await successful(f,s),current=done.session;
 assert.deepEqual(current.draft,s.draft);assert.deepEqual(current.validation,s.validation);assert.equal(current.revision,s.revision);assert.equal(current.actionCount,s.actionCount);assert.equal(current.generation,s.generation);assert.equal((await f.api('/api/bootstrap')).value.projects.length,1);
 const rejected=await f.api('/api/sessions/'+s.id+'/export',{requestId:'export',expectedRevision:s.revision,artifactId:done.artifact.id,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});assert.equal(rejected.status,409);assert.equal(rejected.value.error.code,'draft_audition_not_exportable');
 const savedBuild=await f.api('/api/sessions/'+s.id+'/build',{requestId:'saved-build',expectedRevision:s.revision});const failed=await f.terminal(savedBuild.value.operationId);assert.equal(failed.status,'failed');assert.ok(failed.diagnostics.some(d=>d.code==='unsaved_draft'));
});
test('SYNTHETIC clean audition is still not portable; edits revoke its fetch',async t=>{const f=await fixture(t,{mode:'success'}),done=await successful(f);const r=await f.api('/api/sessions/'+f.session.id+'/export',{requestId:'export',expectedRevision:f.session.revision,artifactId:done.artifact.id,expectedSourceSha256:f.session.draft.draft_sha256,expectedPolicySha256:f.session.draft.policy_sha256});assert.equal(r.status,409);assert.equal(r.value.error.code,'draft_audition_not_exportable');await change(f,done.session);await rejectedFetch(f,done.artifact);});
for(const target of ['operation.json','input-project/project.toml','build-plan.json','draft-plan.json','draft-audition-input.json','bundle/manifest.json','render/report.json','render/output.wav'])test('SYNTHETIC completed draft fetch rejects changed '+target,async t=>{const f=await fixture(t,{mode:'success'}),done=await successful(f);const file=path.join(f.workRoot,'operations',done.id,target);await writeFile(file,Buffer.concat([await readFile(file),Buffer.from(' ')]));await rejectedFetch(f,done.artifact);});
test('SYNTHETIC invalid runtime closure cannot expose a new artifact',async t=>{const f=await fixture(t,{mode:'success-invalid-runtime'});const done=await attempted(f,f.session,{route:routeFor(f.session,['one'])});assert.ok(done.diagnostics.some(d=>d.code==='runtime_receipt_failed'));});
test('SYNTHETIC terminal receipt failure removes committed audio and locks new admission',async t=>{
 const f=await fixture(t,{mode:'success'}),original=OperationReceipt.prototype.write;
 t.mock.method(OperationReceipt.prototype,'write',function(value){if(value.kind==='draft-audition'&&value.status==='succeeded')return Promise.reject(Object.assign(new Error('Injected terminal receipt failure'),{code:'EIO'}));return original.call(this,value);});
 const accepted=await f.api(f.audition,f.body(f.session,{route:routeFor(f.session,['one'])}));assert.equal(accepted.status,202);const done=await f.terminal(accepted.value.operationId);assert.equal(done.status,'failed');assert.equal(done.receiptStatus,'failed');assert.equal(done.artifact,undefined);assert.equal(done.session.artifact,null);const current=(await f.api('/api/sessions/'+f.session.id)).value;assert.equal(current.artifact,null);
 const persisted=JSON.parse(await readFile(path.join(f.workRoot,'sessions',f.session.id+'.json')));assert.equal(persisted.artifact,null);assert.equal((await f.api(f.audition,f.body(f.session,{requestId:'fresh'}))).value.error.code,'custody_unknown');assert.deepEqual((await f.api(f.audition,f.body(f.session,{route:routeFor(f.session,['one'])}))).value,accepted.value);
});
test('SYNTHETIC artifact remains inaccessible until final receipt persistence finishes',async t=>{
 const f=await fixture(t,{mode:'success'}),original=OperationReceipt.prototype.write;let release,entered;const ready=new Promise(r=>entered=r),held=new Promise(r=>release=r);let artifact;
 t.mock.method(OperationReceipt.prototype,'write',async function(value){if(value.kind==='draft-audition'&&value.status==='succeeded'){artifact=value.artifact;entered();await held;}return original.call(this,value);});
 const accepted=await f.api(f.audition,f.body(f.session,{route:routeFor(f.session,['one'])}));assert.equal(accepted.status,202);await ready;
 try{const visible=(await f.api('/api/operations/'+accepted.value.operationId)).value;assert.equal(visible.status,'running');assert.equal(visible.phase,'saving-receipt');await rejectedFetch(f,artifact);}finally{release();}
 const done=await f.terminal(accepted.value.operationId);assert.equal(done.status,'succeeded');const response=await fetch(f.server.origin+artifact.url,{headers:{'X-Bugu-Token':f.server.token}});assert.equal(response.status,200);await response.arrayBuffer();
});
function latch(){let resolve;const promise=new Promise(r=>resolve=r);return {promise,resolve};}
async function pauseArtifactRead(t,f,done){
 const original=fsPromises.open,entered=latch(),release=latch();let count=0;
 const mocked=t.mock.method(fsPromises,'open',async function(file,...args){if(file===path.join(f.workRoot,'operations',done.id,'operation.json')&&count++===0){entered.resolve();await release.promise;}return original.call(this,file,...args);});syncBuiltinESMExports();
 t.after(()=>{release.resolve();mocked.mock.restore();syncBuiltinESMExports();});
 const controller=new AbortController(),closed=latch();f.server.server.once('request',(_req,res)=>res.once('close',closed.resolve));
 const request=fetch(f.server.origin+done.artifact.url,{headers:{'X-Bugu-Token':f.server.token},signal:controller.signal}).catch(e=>e);await entered.promise;
 return {release,closed,request,abort:()=>controller.abort(),restore(){mocked.mock.restore();syncBuiltinESMExports();},count:()=>count};
}
test('SYNTHETIC disconnect retains heavyweight download owner until paused filesystem work settles',async t=>{
 const f=await fixture(t,{mode:'success'}),done=await successful(f),held=await pauseArtifactRead(t,f,done),before=await f.calls();held.abort();await held.request;await held.closed.promise;
 try{
  for(let i=0;i<3;i++){const r=await rejectedFetch(f,done.artifact);assert.equal(r.error.code,'download_busy');}
  const denied=await f.api(f.audition,f.body(f.session,{requestId:'busy-new'}));assert.equal(denied.value.error.code,'download_busy');assert.equal(held.count(),1);
  const instanceId=(await f.api('/api/recovery')).value.instanceId,bytes=Buffer.alloc(24),common={'X-Bugu-Token':f.server.token,Origin:f.server.origin,'X-Bugu-Instance-Id':instanceId,'X-Bugu-Archive-Sha256':sha256(bytes),'X-Bugu-Archive-Bytes':'24','Content-Length':'24'};
  for(const [url,contentType,name] of [['/api/audio/prepare-wav','application/octet-stream',false],['/api/projects/from-stems','application/octet-stream',true],['/api/projects/check-stems','application/octet-stream',true],['/api/projects/import','application/zip',true]]){const r=await fetch(f.server.origin+url,{method:'POST',headers:{...common,'Content-Type':contentType,'X-Bugu-Request-Id':'busy-'+url.split('/').at(-1),...(name?{'X-Bugu-Import-Name':'Guard'}:{})},body:bytes});assert.equal(r.status,409);assert.equal((await r.json()).error.code,'operation_busy');}
  assert.deepEqual(await f.calls(),before);
 }finally{held.release.resolve();held.restore();}
 // Observe release through actual admission rather than assuming disconnect
 // cancelled the still-awaited file read.
 const until=Date.now()+5000;let accepted;do{accepted=await f.api(f.audition,f.body(f.session,{requestId:'after-read',route:routeFor(f.session,['one'])}));if(accepted.status===409)await new Promise(r=>setImmediate(r));}while(accepted.status===409&&Date.now()<until);
 assert.equal(accepted.status,202,JSON.stringify(accepted));assert.equal((await f.terminal(accepted.value.operationId)).status,'succeeded');
});
test('SYNTHETIC server close waits for disconnected draft filesystem ownership',async t=>{
 const f=await fixture(t,{mode:'success'}),done=await successful(f),held=await pauseArtifactRead(t,f,done);held.abort();await held.request;await held.closed.promise;let closed=false;const stopping=f.close().then(()=>closed=true);
 try{assert.equal((await f.api('/api/bootstrap')).status,200);assert.equal(closed,false);}finally{held.release.resolve();held.restore();}await stopping;assert.equal(closed,true);
});
for(const outcome of ['finish','error'])test('SYNTHETIC response '+outcome+' settles heavyweight owner only after response lifecycle',async t=>{
 const f=await fixture(t,{mode:'success'}),done=await successful(f),original=http.ServerResponse.prototype.end,entered=latch();let response,payload,first=true;
 const mocked=t.mock.method(http.ServerResponse.prototype,'end',function(data,...args){if(first&&this.getHeader('Content-Type')==='audio/wav'){first=false;response=this;payload=data;entered.resolve();return this;}return original.call(this,data,...args);});
 const request=fetch(f.server.origin+done.artifact.url,{headers:{'X-Bugu-Token':f.server.token}}).then(async r=>{await r.arrayBuffer();return r.status;},e=>e);await entered.promise;
 try{assert.equal((await rejectedFetch(f,done.artifact)).error.code,'download_busy');assert.equal((await f.api(f.audition,f.body(f.session,{requestId:'waiting-'+outcome}))).value.error.code,'download_busy');}finally{mocked.mock.restore();if(outcome==='finish')original.call(response,payload);else{response.emit('error',new Error('Injected response failure'));response.destroy();}}
 const result=await request;if(outcome==='finish')assert.equal(result,200);else assert.ok(result instanceof Error);
 const next=await fetch(f.server.origin+done.artifact.url,{headers:{'X-Bugu-Token':f.server.token}});assert.equal(next.status,200);await next.arrayBuffer();
});


for(const bpm of [120,125,128,144,150])test('SYNTHETIC constant-tempo '+bpm+' draft audio and exact retry stay separate from saved authority',async t=>{
 const f=await fixture(t,{bpm,mode:'success'}),s=await change(f,f.session),body=f.body(s,{route:routeFor(s,['one'])}),done=await successful(f,s);
 assert.deepEqual(done.session.draft.constant_tempo,constantTempoFacts(bpm));
 const blocked=await f.api('/api/sessions/'+s.id+'/export',{requestId:'tempo-export',expectedRevision:s.revision,artifactId:done.artifact.id,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});
 assert.equal(blocked.status,409);assert.equal(blocked.value.error.code,'draft_audition_not_exportable');
 const newer=await change(f,done.session,'undo','tempo-undo'),before=await f.calls();
 const retry=await f.api(f.audition,body);assert.equal(retry.status,202);assert.equal(retry.value.operationId,done.id);
 assert.equal((await f.api(f.audition,{...body,expectedPlanSha256:newer.draft.plan_sha256})).value.error.code,'request_id_conflict');
 assert.equal((await f.api(f.audition,{...body,requestId:'unknown-stale'})).value.error.code,'stale_revision');
 for(const [i,patch] of [{expectedPlanSha256:'0'.repeat(64)},{route:{...routeFor(newer),expectedSourceSha256:'0'.repeat(64)}},{route:{...routeFor(newer),expectedPolicySha256:'0'.repeat(64)}}].entries())assert.equal((await f.api(f.audition,f.body(newer,{requestId:'bad-tempo-'+i,...patch}))).status,409);
 assert.deepEqual(await f.calls(),before);await rejectedFetch(f,done.artifact);
});
test('legacy constant-tempo native drafts retain gain-only admission and no draft audition',async t=>{
 const f=await fixture(t,{bpm:125,legacyTempo:true}),s=await change(f,f.session),before=await f.calls(),dirs=await readdir(path.join(f.workRoot,'operations'));
 assert.equal((await f.api(f.audition,f.body(s))).value.error.code,'unsupported_draft_audition');
 const action={type:'remove-edge',edgeId:'e-three',expectedFrom:'one',expectedTo:'three',expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};
 const rejected=await f.api('/api/sessions/'+s.id+'/commands',{requestId:'legacy-structural',expectedRevision:s.revision,action});
 assert.equal(rejected.value.error.code,'unsupported_command');assert.deepEqual(await f.calls(),before);assert.deepEqual(await readdir(path.join(f.workRoot,'operations')),dirs);
});
