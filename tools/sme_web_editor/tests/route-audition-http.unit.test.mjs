/** Real HTTP and pinned subprocess wiring, SYNTHETIC fixtures only.
 * These tests are not native authoring, runtime, or audible-audio evidence.
 * All fixtures and subprocess logs are retained by fixtureDirectory.
 */
import test from 'node:test';
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import assert from 'node:assert/strict';
import path from 'node:path';
import {mkdir,readFile,writeFile,readdir,chmod,realpath} from 'node:fs/promises';
import {startServer} from '../server.ts';
import {sha256} from '../safety.ts';
import {initialV3Plan} from '../graph_v3.ts';
import {fixtureDirectory} from './test-helpers.mjs';
const pause=ms=>new Promise(resolve=>setTimeout(resolve,ms));
const policy={schema:'bugu.sme.scene-author/v3',profile:'bounded-directed-scene/v1',generator:'bugu.sme.graph-preview/v1',default_route:'lowest-edge-id/v1'};
async function fixture(t,{mode='valid',runtime=true,cue=false,overlay=false}={}){
 const root=path.resolve(await fixtureDirectory('route-audition-http')),project=path.join(root,'project'),workRoot=path.join(root,'work'),callsFile=path.join(root,'calls.jsonl');
 await mkdir(project);const source='name = "Synthetic route guard fixture"\n',policyText=JSON.stringify(cue?{...policy,profile:'bounded-directed-cue-exit/v1',generator:'bugu.sme.graph-cue-preview/v1'}:policy)+'\n';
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
 states:['one','two','three'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,path:`media/${id}.wav`,gain_db:-6}]})),
 edges:[{id:'e-one',from:'one',to:'two'},{id:'e-two',from:'two',to:'three'},{id:'e-three',from:'one',to:'three'},{id:'e-four',from:'three',to:'two'}],initial_state:'one',route:{state_ids:['one','two','three'],edge_ids:['e-one','e-two']},script_sha256:'d'.repeat(64),provenance_sha256:'e'.repeat(64),route_binding_sha256:'f'.repeat(64)};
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
if(operation==='build'){process.stderr.write('Synthetic build intentionally stops before bundle/runtime.\\n');process.exit(23);}
if(planText)raw.plan_sha256=crypto.createHash('sha256').update(planText).digest('hex');
if(plan?.route){
 raw.route.state_ids=plan.route;raw.route.edge_ids=plan.route.slice(1).map((id,i)=>raw.edges.find(e=>e.from===plan.route[i]&&e.to===id).id);
 raw.script_sha256='1'.repeat(64);raw.provenance_sha256='2'.repeat(64);raw.route_binding_sha256='3'.repeat(64);
 if(mode==='alternative')raw.route={state_ids:['one','two','three'],edge_ids:['e-one','e-two']};
 if(mode==='gain')raw.states[0].layers[0].gain_db=-12;
 if(mode==='history')raw.can_undo=false;
 if(mode==='generation')raw.generation++;
 if(mode==='layout')raw.author_layout={schema:'bugu.sme.canvas-layout/v1',positions:[]};
 if(mode==='capability')raw.layer_gain_edit={schema:'bugu.sme.layer-gain-edit/v1',min_db:-60,max_db:0,step_db:1};
 if(mode==='cue'){raw.cue_timing.states[0].tick+=1;raw.cue_timing.states[0].frame+=25;}
 if(mode==='plan-tamper')fs.appendFileSync(planFile,' ');
 if(mode==='capture-tamper')fs.appendFileSync(arg('--project')+'/project.toml','# tampered\\n');
 if(mode==='sleep')await new Promise(resolve=>setTimeout(resolve,30000));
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
 const server=await startServer({workRoot,projects:[{id:'graph',name:'Synthetic graph',path:project}],executables:{author:pin,preview:pin,runtime:pin,projectV3:pin,...(runtime?{runtimeV3:pin}:{})}});
 t.after(()=>server.close());
 async function api(url,body){const response=await fetch(server.origin+url,{method:body===undefined?'GET':'POST',headers:{'X-Bugu-Token':server.token,...(body===undefined?{}:{Origin:server.origin,'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(5000)});return {status:response.status,value:await response.json()};}
 async function terminal(id){const end=Date.now()+10000;while(Date.now()<end){const result=await api('/api/operations/'+id);assert.equal(result.status,200);if(result.value.status!=='running')return result.value;await pause(20);}throw Error('Mock operation did not terminate: '+id);}
 const opened=await api('/api/sessions',{projectId:'graph',requestId:'open'});assert.equal(opened.status,202,JSON.stringify(opened));const operation=await terminal(opened.value.operationId);assert.equal(operation.status,'succeeded',JSON.stringify(operation));const session=operation.session;
 const route={stateIds:['one','three','two'],expectedSourceSha256:draft.draft_sha256,expectedPolicySha256:draft.policy_sha256};
 async function calls(){return (await readFile(callsFile,'utf8')).trim().split('\n').filter(Boolean).map(JSON.parse);}
 return {root,project,workRoot,api,terminal,session,route,calls,build:'/api/sessions/'+session.id+'/build',body:(patch={})=>({requestId:'build',expectedRevision:session.revision,route,...patch}),async unchanged(){const current=(await api('/api/sessions/'+session.id)).value;assert.deepEqual(current.draft,session.draft);assert.equal(current.revision,session.revision);assert.equal(current.actionCount,0);assert.equal(current.artifact,null);assert.equal(await readFile(path.join(project,'project.toml'),'utf8'),source);assert.equal(await readFile(path.join(project,'source-provenance-v3.json'),'utf8'),history);const persisted=JSON.parse(await readFile(path.join(workRoot,'sessions',session.id+'.restart.json'),'utf8'));assert.deepEqual(persisted.plan,plan);assert.equal(Object.hasOwn(persisted.plan,'route'),false);}};
}

test('route capability requires both V3 pins',async t=>{for(const runtime of [false,true]){const f=await fixture(t,{runtime});const b=await f.api('/api/bootstrap');assert.equal(b.value.capabilities.graphRouteBuildV3,runtime);}});

test('malformed, stale and disconnected routes reject before operation directories or native processes',async t=>{
 const f=await fixture(t),before=await readdir(path.join(f.workRoot,'operations')),calls=await f.calls();
 const invalid=[null,{}, {...f.route,extra:true},{...f.route,stateIds:[]},{...f.route,stateIds:['two']},{...f.route,stateIds:['one','missing']},{...f.route,stateIds:['one','one']},{...f.route,stateIds:['one','two','one']},{...f.route,stateIds:Array(10).fill('one')},{...f.route,stateIds:['one',42]},{...f.route,expectedSourceSha256:'a'.repeat(64)},{...f.route,expectedPolicySha256:'b'.repeat(64)}];
 for(const [i,route] of invalid.entries()){const r=await f.api(f.build,f.body({requestId:'invalid-'+i,route}));assert.ok(r.status>=400&&r.status<500,JSON.stringify(r));}
 const stale=await f.api(f.build,f.body({requestId:'stale-revision',expectedRevision:999}));assert.equal(stale.status,409);assert.equal(stale.value.error.code,'stale_revision');
 assert.deepEqual(await readdir(path.join(f.workRoot,'operations')),before);assert.deepEqual(await f.calls(),calls);await f.unchanged();
});

test('unavailable V3 route build rejects before admission or process launch',async t=>{const f=await fixture(t,{runtime:false}),before=await f.calls(),dirs=await readdir(path.join(f.workRoot,'operations'));const r=await f.api(f.build,f.body());assert.equal(r.status,409,JSON.stringify(r));assert.deepEqual(await f.calls(),before);assert.deepEqual(await readdir(path.join(f.workRoot,'operations')),dirs);});

for(const mode of ['alternative','gain','history','generation','layout','capability','cue'])test('custom preview rejects '+mode+' change without launching build',async t=>{
 const f=await fixture(t,{mode,cue:mode==='cue'});const accepted=await f.api(f.build,f.body());assert.equal(accepted.status,202,JSON.stringify(accepted));const op=await f.terminal(accepted.value.operationId);assert.equal(op.status,'failed',JSON.stringify(op));assert.ok(JSON.stringify(op).includes('route_preview_mismatch'),JSON.stringify(op));const calls=await f.calls();assert.equal(calls.some(c=>c.operation==='build'),false);assert.equal(calls.filter(c=>c.plan?.route).length,1);await f.unchanged();
});

test('custom route uses the same captured project and exact frozen plan for preview and build, without persisting route',async t=>{
 const f=await fixture(t),accepted=await f.api(f.build,f.body());assert.equal(accepted.status,202,JSON.stringify(accepted));const op=await f.terminal(accepted.value.operationId);assert.equal(op.status,'failed');const calls=(await f.calls()).filter(c=>c.plan?.route);assert.deepEqual(calls.map(c=>c.operation),['preview','build']);assert.deepEqual(calls[0].plan.route,f.route.stateIds);assert.equal(calls[0].planFile,calls[1].planFile);assert.equal(calls[0].planText,calls[1].planText);assert.equal(calls[0].project,calls[1].project);assert.notEqual(calls[0].project,f.project);assert.equal(calls[0].plan.actions.length,0);await f.unchanged();
});

test('default build retains original empty plan and does not add a custom preview',async t=>{
 const f=await fixture(t),before=(await f.calls()).length,body=f.body();delete body.route;const accepted=await f.api(f.build,body);assert.equal(accepted.status,202);const op=await f.terminal(accepted.value.operationId);assert.equal(op.status,'failed');const calls=(await f.calls()).slice(before);assert.deepEqual(calls.map(c=>c.operation),['build']);assert.equal(Object.hasOwn(calls[0].plan,'route'),false);assert.deepEqual(calls[0].plan.actions,[]);await f.unchanged();
});

test('exact retry deduplicates, changed route conflicts, cancellation retains source and restart plan',async t=>{
 const f=await fixture(t,{mode:'sleep'}),body=f.body(),accepted=await f.api(f.build,body);assert.equal(accepted.status,202);const id=accepted.value.operationId;
 assert.deepEqual((await f.api(f.build,body)).value,accepted.value);
 const changed=await f.api(f.build,{...body,route:{...f.route,stateIds:['one','two','three']}});assert.equal(changed.status,409);assert.equal(changed.value.error.code,'request_id_conflict');
 const end=Date.now()+5000;while(!(await f.calls()).some(c=>c.plan?.route)&&Date.now()<end)await pause(20);assert.ok((await f.calls()).some(c=>c.plan?.route));
 assert.equal((await f.api('/api/operations/'+id+'/cancel',{})).status,200);const op=await f.terminal(id);assert.equal(op.status,'cancelled',JSON.stringify(op));assert.equal((await f.calls()).some(c=>c.operation==='build'),false);assert.deepEqual((await f.api(f.build,body)).value,accepted.value);assert.equal((await readdir(path.join(f.workRoot,'operations'))).length,2);await f.unchanged();
});


test('exit-Cue custom route reaches build with unchanged timing and operation-local plan',async t=>{
 const f=await fixture(t,{cue:true}),accepted=await f.api(f.build,f.body());assert.equal(accepted.status,202,JSON.stringify(accepted));const op=await f.terminal(accepted.value.operationId);assert.equal(op.status,'failed');const calls=(await f.calls()).filter(c=>c.plan?.route);assert.deepEqual(calls.map(c=>c.operation),['preview','build']);assert.equal(calls[0].planText,calls[1].planText);await f.unchanged();
});


for(const mode of ['plan-tamper','capture-tamper'])test('custom preview '+mode+' cannot reach build',async t=>{
 const f=await fixture(t,{mode}),accepted=await f.api(f.build,f.body());assert.equal(accepted.status,202);const op=await f.terminal(accepted.value.operationId);assert.equal(op.status,'failed');assert.ok(JSON.stringify(op).includes('route_input_changed'),JSON.stringify(op));assert.equal((await f.calls()).some(c=>c.operation==='build'),false);await f.unchanged();
});


test('Stinger profile rejects custom routes before trigger handling, admission or process launch',async t=>{
 const f=await fixture(t,{overlay:true}),before=await f.calls(),dirs=await readdir(path.join(f.workRoot,'operations'));const rejected=await f.api(f.build,f.body());assert.equal(rejected.status,409);assert.equal(rejected.value.error.code,'unsupported_route_audition');assert.deepEqual(await f.calls(),before);assert.deepEqual(await readdir(path.join(f.workRoot,'operations')),dirs);await f.unchanged();
});
