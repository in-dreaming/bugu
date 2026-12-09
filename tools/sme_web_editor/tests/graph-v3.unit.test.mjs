import {parseOverlayDefinition,validateOverlayAudio,triggerFrame} from '../stinger_source.ts';
import {validateStingerBundle,validateStingerRuntime,validateStingerArtifacts,exactInventory,RENDER_FILES} from '../stinger_bundle.ts';
/** Wire-guard tests only. Synthetic receipts are never native/runtime evidence. */
import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import {writeFile,mkdir,symlink,readFile} from 'node:fs/promises';
import {parseCommand,commandToPlanAction,projectPlanSchema,planFor,initialPlan,validateDraft} from '../server.ts';
import {parseStartupConfig} from '../config.ts';
import {RESTART_SCHEMA,parseDurable,loadCatalog,verifyCatalog} from '../restart.ts';
import {V3_PLAN,V3_DRAFT,parseV3Policy,parseV3Plan,v3CommandToAction,v3RecoveryBinding,initialV3Plan,validateV3Bundle,validateV3Runtime} from '../graph_v3.ts';
import {sha256} from '../safety.ts';
import {retarget as fixtureRetarget} from './v3-fixture.mjs';
import {fixtureDirectory,apiError} from './test-helpers.mjs';
const h=c=>c.repeat(64);
const policy={schema:'bugu.sme.scene-author/v3',profile:'bounded-directed-scene/v1',generator:'bugu.sme.graph-preview/v1',default_route:'lowest-edge-id/v1'};
const instance='11111111-1111-1111-1111-111111111111',session='22222222-2222-2222-2222-222222222222',operation='33333333-3333-3333-3333-333333333333';
function fixture(){
 const plan=initialV3Plan(h('a'),h('b'),h('c'),7),planHash=sha256(JSON.stringify(plan)+'\n');
 const raw={schema:V3_DRAFT,base_project_sha256:h('a'),draft_sha256:h('a'),policy_sha256:h('b'),authority_sha256:h('c'),plan_sha256:planHash,document_revision:7,saved_revision:7,dirty:false,source_dirty:false,history_dirty:false,can_undo:true,can_redo:true,published:false,validation_status:'not_run',generation:2,
 states:['one','two','three'].map((id,i)=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:`Layer ${i}`,sound_id:`sound-${id}`,sound_name:`Sound ${i}`,path:`media/${id}.wav`,gain_db:-6}]})),
 edges:[{id:'e-one',from:'one',to:'two'},{id:'e-two',from:'two',to:'three'},{id:'e-three',from:'three',to:'one'}],initial_state:'one',route:{state_ids:['one','two','three','one'],edge_ids:['e-one','e-two','e-three']},script_sha256:h('d'),provenance_sha256:h('e'),route_binding_sha256:h('f')};return {raw,plan,planHash};
}
const command=()=>({type:'retarget',edgeId:'e-three',expectedFrom:'three',expectedTo:'one',newFrom:'three',newTo:'two',expectedSourceSha256:h('a'),expectedPolicySha256:h('b')});
function dirtyFixture(){const f=fixture();f.plan.actions=[v3CommandToAction(command(),f.raw)];Object.assign(f.raw,{draft_sha256:h('9'),document_revision:8,dirty:true,source_dirty:true,history_dirty:true,can_redo:false});f.planHash=sha256(JSON.stringify(f.plan)+'\n');f.raw.plan_sha256=f.planHash;return f;}
function durable(f=dirtyFixture()){return {schema:RESTART_SCHEMA,instanceId:instance,sessionId:session,project:{id:'original',name:'Graph',path:'/tmp/v3-original',seal:h('7'),baseHash:f.plan.expected_project_sha256,planSchema:V3_PLAN,derived:false},revision:3,snapshotHash:sha256('snapshot'),draftHash:f.raw.draft_sha256,dirty:f.raw.dirty,generation:f.raw.generation,operationId:null,plan:f.plan,v3:v3RecoveryBinding(f.raw)};}
test('explicit policy parser accepts exact bytes without normalizing policy identity',()=>{for(const text of [JSON.stringify(policy),JSON.stringify(policy,null,2)+'\n','\n'+JSON.stringify(policy)+'\t'])parseV3Policy(text);assert.notEqual(sha256(JSON.stringify(policy)),sha256(JSON.stringify(policy)+'\n'));});
test('policy rejects missing/extra/duplicate/escaped-duplicate fields and unknown values',()=>{
 const encoded=JSON.stringify(policy);
 for(const bad of ['', '{}','null','[]',encoded.slice(0,-1)+',"extra":"x"}',encoded.slice(0,-1)+',"schema":"bugu.sme.scene-author/v3"}',encoded.replace('"profile":','"schema":"bugu.sme.scene-author/v3","profile":'),encoded.replace('"profile":','"\\u0073chema":"bugu.sme.scene-author/v3","profile":'),encoded.replace('bounded-directed-scene/v1','other'),encoded.replace('scene-author/v3','scene-author/v2'),encoded+' trailing',encoded.replace(':',':\u00a0'),encoded.replace(':',':\ufeff'),encoded.replace('"generator":','"generator":false,"unused":')])assert.throws(()=>parseV3Policy(bad));
});
test('only new author-spec marker selects V3; old metadata and unknown legacy shapes retain old behavior',async()=>{
 const root=await fixtureDirectory('v3-marker');assert.equal(await projectPlanSchema(root),'bugu.sme.scene-edit/v1');
 for(const schema of ['bugu.sme.scene-author/v1','bugu.sme.scene-author/v3','unknown']){await writeFile(path.join(root,'scene-author-v1.json'),JSON.stringify({schema}));assert.equal(await projectPlanSchema(root),'bugu.sme.scene-edit/v1');}
 await writeFile(path.join(root,'scene-author-v1.json'),JSON.stringify({schema:'bugu.sme.scene-author/v2'}));assert.equal(await projectPlanSchema(root),'bugu.sme.scene-edit/v2');
 await writeFile(path.join(root,'author-spec.json'),JSON.stringify(policy));assert.equal(await projectPlanSchema(root),V3_PLAN);
 await writeFile(path.join(root,'author-spec.json'),JSON.stringify({...policy,schema:'future'}));await assert.rejects(projectPlanSchema(root),apiError('invalid_v3_policy'));
});
test('present V3 marker symlink cannot select a fallback legacy identity',async()=>{const root=await fixtureDirectory('v3-marker-link');await symlink('/not-existing',path.join(root,'author-spec.json'));await assert.rejects(projectPlanSchema(root),apiError('unsafe_path'));});
test('retarget command fields and authored identifiers are exact, byte bounded, hash bound',()=>{
 assert.deepEqual(parseCommand(command()),command());
 for(const key of Object.keys(command())){const bad=command();delete bad[key];assert.throws(()=>parseCommand(bad));}
 for(const patch of [{path:'/tmp/escape'},{type:'gain'},{edgeId:'é'.repeat(128)},{newTo:'bad\n'},{expectedPolicySha256:h('B')},{expectedSourceSha256:9},{newTo:'three'},{newTo:'one'}])assert.throws(()=>parseCommand({...command(),...patch}));
});
test('V3 action uses CURRENT draft source, policy, revision and old endpoints, not base hash for every action',()=>{
 const f=dirtyFixture();const current={...command(),expectedSourceSha256:h('9')};const second=v3CommandToAction(current,f.raw);assert.equal(second.expected_revision,8);assert.equal(second.expected_source_sha256,h('9'));assert.notEqual(second.expected_source_sha256,f.plan.expected_project_sha256);
 for(const patch of [{expectedSourceSha256:h('a')},{expectedPolicySha256:h('0')},{expectedFrom:'one'},{expectedTo:'two'},{edgeId:'no-edge'},{newTo:'unknown'}])assert.throws(()=>v3CommandToAction({...current,...patch},f.raw));
 const undo=v3CommandToAction({type:'undo'},f.raw);assert.deepEqual(undo,{operation:'undo',expected_revision:8,expected_source_sha256:h('9')});
});
test('V3 rejects every legacy musical action; legacy conversion rejects retarget',()=>{for(const type of ['gain','swap','exchange','add-track','remove-track'])assert.throws(()=>v3CommandToAction({type},fixture().raw),apiError('unsupported_command',409));assert.throws(()=>commandToPlanAction(command(),7),apiError('unsupported_command',409));});
test('V3 plan allows empty native preview and saved revisions beyond one without legacy save marker',()=>{const f=fixture();assert.deepEqual(parseV3Plan(f.plan),f.plan);assert.deepEqual(initialPlan({planSchema:V3_PLAN,baseHash:h('a'),policyHash:h('b'),authorityHash:h('c'),savedRevision:7}),f.plan);assert.deepEqual(planFor({project:{planSchema:V3_PLAN,baseHash:h('a')},actions:[],draft:f.raw}),f.plan);});
test('V3 plans reject route selection, mixed variant, forged fields, hashes and revision gaps',()=>{
 for(const mutate of [p=>delete p.expected_provenance_sha256,p=>p.route=['one'],p=>p.expected_revision='7',p=>p.actions[0].document_id=1,p=>p.actions[0].swap=null,p=>p.actions[0].expected_revision=8,p=>p.actions[0].expected_source_sha256=h('f'),p=>p.actions[0].operation='save',p=>p.actions[0].retarget.extra='x',p=>p.actions[0].retarget.new_to='three',p=>p.schema='bugu.sme.scene-edit/v2']){const f=dirtyFixture();mutate(f.plan);assert.throws(()=>parseV3Plan(f.plan));}
 const f=fixture();f.plan.actions=[{operation:'undo',expected_revision:7,expected_source_sha256:h('a'),retarget:command()}];assert.throws(()=>parseV3Plan(f.plan));
});
test('native V3 draft accepts dynamic state graph and persisted undo/redo facts',()=>{const f=fixture();assert.equal(validateDraft(f.raw,f.plan,f.planHash),f.raw);assert.equal(f.raw.states.length,3);assert.equal(f.raw.can_redo,true);});
test('V3 draft rejects identity/history/route/schema mismatch and legacy authority leakage',()=>{
 for(const mutate of [r=>r.schema='bugu.sme.web-draft/v2',r=>r.scenes=[],r=>delete r.states,r=>r.policy_sha256=h('0'),r=>r.authority_sha256=h('0'),r=>r.plan_sha256=h('0'),r=>r.base_project_sha256=h('0'),r=>r.document_revision++,r=>r.saved_revision++,r=>r.validation_status='passed',r=>r.published=true,r=>r.dirty=true,r=>r.history_dirty=true,r=>r.source_dirty=true,r=>r.generation=9,r=>r.states.push(r.states[0]),r=>r.states[0].layers[0].path='../escape.wav',r=>r.edges[0].to='missing',r=>r.edges[0].to='one',r=>r.initial_state='missing',r=>r.route.state_ids[0]='three',r=>r.route.edge_ids[0]='e-three',r=>r.route.extra='selected',r=>r.edges[0].label='pretend']){const f=fixture();mutate(f.raw);assert.throws(()=>validateDraft(f.raw,f.plan,f.planHash));}
});
test('returning source to saved bytes remains dirty when journal actions await publication',()=>{
 const f=fixture();f.plan.actions=[{operation:'undo',expected_revision:7,expected_source_sha256:h('a')},{operation:'redo',expected_revision:8,expected_source_sha256:h('9')}];Object.assign(f.raw,{document_revision:9,dirty:true,history_dirty:true});f.planHash=sha256(JSON.stringify(f.plan)+'\n');f.raw.plan_sha256=f.planHash;
 assert.equal(validateDraft(f.raw,f.plan,f.planHash).source_dirty,false);assert.equal(parseDurable(durable(f),'/tmp/prior',instance).dirty,true);
});
test('V3 durable state roundtrips complete replay and graph/history identity',()=>{const s=durable();assert.deepEqual(parseDurable(JSON.parse(JSON.stringify(s)),'/tmp/prior',instance),s);});
test('V3 durable source/policy/history/revision tamper and missing capability fail closed',()=>{
 for(const mutate of [s=>delete s.v3,s=>delete s.project.planSchema,s=>s.plan.expected_policy_sha256=h('0'),s=>s.v3.authorityHash=h('0'),s=>s.v3.savedRevision++,s=>s.v3.documentRevision++,s=>s.v3.canRedo=0,s=>s.v3.routeBindingHash='bad',s=>s.v3.rawSource='x',s=>s.dirty=false,s=>s.plan.actions[0].swap=null,s=>s.plan.actions[0].retarget.expected_from='bad\0']){const s=durable();mutate(s);assert.throws(()=>parseDurable(s,'/tmp/prior',instance));}
});
async function catalogFixture(extra={}){const root=await fixtureDirectory('v3-catalog');await mkdir(path.join(root,'sessions'));await mkdir(path.join(root,'operations'));await writeFile(path.join(root,'owner.json'),JSON.stringify({recoverySchema:RESTART_SCHEMA,instanceId:instance,pid:process.pid}));await writeFile(path.join(root,'shutdown.json'),JSON.stringify({schema:RESTART_SCHEMA,instanceId:instance,clean:true}));await writeFile(path.join(root,'sessions',`${session}.json`),'snapshot');await writeFile(path.join(root,'sessions',`${session}.restart.json`),JSON.stringify({...durable(),...extra}));return root;}
test('V3 catalog discovery is read-only and torn snapshots are not candidates',async()=>{const root=await catalogFixture(),catalog=await loadCatalog(root);assert.equal(catalog.view.candidates.length,1);await verifyCatalog(catalog);await writeFile(path.join(root,'sessions',`${session}.json`),'torn');await assert.rejects(verifyCatalog(catalog));const torn=await loadCatalog(root);assert.equal(torn.view.candidates.length,0);assert.equal(torn.view.issues[0].code,'prior_session_invalid');});
test('V3 pending session and unknown/running operations remain blocked rather than replayed',async()=>{
 const active=await loadCatalog(await catalogFixture({operationId:operation}));assert.equal(active.view.candidates[0].blocked,true);
 for(const patch of [{status:'running'},{receiptStatus:'pending'},{phase:'custody-unknown',publication:{status:'unknown'}}]){const root=await catalogFixture();await mkdir(path.join(root,'operations',operation));await writeFile(path.join(root,'operations',operation,'operation.json'),JSON.stringify({id:operation,status:'failed',receiptStatus:'persisted',phase:'failed',...patch}));const c=await loadCatalog(root);assert.equal(c.view.status,'blocked');assert.equal(c.view.candidates[0].blocked,true);}
});
test('V3 roles are separately pinned and cannot add arbitrary command arguments',()=>{const pin={path:'/tmp/tool',sha256:h('a')},config={workRoot:'/tmp/work',projects:[],executables:{author:pin,preview:pin,runtime:pin,projectV3:pin,runtimeV3:pin}};assert.deepEqual(parseStartupConfig(config).executables,config.executables);for(const patch of [{argv:['unsafe']},{sha256:h('G')},{path:'relative'}])assert.throws(()=>parseStartupConfig({...config,executables:{...config.executables,projectV3:{...pin,...patch}}}));});

function bundleFixture(){
 const f=fixture(),draft=f.raw;const id=n=>String(n).padStart(16,'0');
 const scriptActions=[0,1,2,3,4].map(i=>({action_id:i+1,action:i===0?'start':i===4?'stop':'state',state_id:i===4?null:id(i===3?1:i+1),at_frame:i===0?0:i===4?339200:49152+(i-1)*96000,deadline_frame:i===0?16384:i===4?390144:49152+(i-1)*96000+120064}));
 const files={'bank.smebank':Buffer.from('synthetic bank, not runtime evidence'),'scene-policy.json':Buffer.from(JSON.stringify(policy)),'scene-script.json':Buffer.from(JSON.stringify({schema:'bugu.sme.scene-graph-script/v1',actions:scriptActions})),'preview-provenance.json':null,'manifest.json':null};
 draft.policy_sha256=sha256(files['scene-policy.json']);draft.script_sha256=sha256(files['scene-script.json']);
 const provenance={schema:'bugu.sme.graph-preview-provenance/v1',source_sha256:draft.draft_sha256,policy_sha256:draft.policy_sha256,generator:'bugu.sme.graph-preview/v1',route_binding_sha256:draft.route_binding_sha256,script_sha256:draft.script_sha256,route_state_ids:[id(1),id(2),id(3),id(1)],route_edge_ids:[id(7),id(8),id(9)],covered_edge_ids:[id(7),id(8),id(9)],graph_edge_count:3,covers_all_graph_edges:true};
 files['preview-provenance.json']=Buffer.from(JSON.stringify(provenance));draft.provenance_sha256=sha256(files['preview-provenance.json']);
 const payload=file=>({file,bytes:files[file].length,sha256:sha256(files[file])});
 const manifest={schema:'bugu.sme.scene-bundle/v3',profile:'bounded_directed_scene_v3',quantum_frames:256,fade_frames:6000,bank:payload('bank.smebank'),policy:payload('scene-policy.json'),script:payload('scene-script.json'),preview_provenance:payload('preview-provenance.json'),project_sha256:draft.draft_sha256,content_sha256:h('8'),platform_profile_sha256:h('7'),initial_state_id:id(1),states:[1,2,3].map(n=>({id:id(n),segment_id:id(n+3),track_count:1})),edges:[{id:id(7),from:id(1),to:id(2)},{id:id(8),from:id(2),to:id(3)},{id:id(9),from:id(3),to:id(1)}],sources:Array.from({length:16},(_,i)=>({sound_id:id(i+20),path:`media/${i}.wav`,bytes:12,sha256:h('0')}))};files['manifest.json']=Buffer.from(JSON.stringify(manifest));
 const summary={schema:'bugu.sme.scene-author-result/v3',scope:'compiled_bundle_integrity_not_runtime_admission',bank_sha256:sha256(files['bank.smebank']),policy_sha256:draft.policy_sha256,script_sha256:draft.script_sha256,preview_provenance_sha256:draft.provenance_sha256,manifest_sha256:sha256(files['manifest.json']),state_count:3,edge_count:3,route_state_count:4,route_edge_count:3,bank_bytes:files['bank.smebank'].length,project_sha256:draft.draft_sha256,document_revision:draft.document_revision};
 return {draft,files,summary};
}
test('V3 bundle wire validator binds source policy route script manifest and exact payloads',()=>{const f=bundleFixture();assert.equal(validateV3Bundle(f.summary,f.draft,f.files).routeEdges.length,3);for(const mutate of [f=>f.summary.schema='bugu.sme.scene-author-result/v1',f=>f.summary.project_sha256=h('0'),f=>f.summary.document_revision++,f=>f.summary.script_sha256=h('0'),f=>f.files['scene-script.json']=Buffer.from('tampered'),f=>f.draft.route_binding_sha256=h('0'),f=>f.summary.state_count=4]){const bad=bundleFixture();mutate(bad);assert.throws(()=>validateV3Bundle(bad.summary,bad.draft,bad.files));}});
function runtimeFixture(){
 const f=bundleFixture(),bundle=validateV3Bundle(f.summary,f.draft,f.files),frames=339456,wav=Buffer.alloc(44+frames*4),id=n=>String(n).padStart(16,'0');wav.write('RIFF');wav.writeUInt32LE(wav.length-8,4);wav.write('WAVEfmt ',8);wav.writeUInt32LE(16,16);wav.writeUInt16LE(1,20);wav.writeUInt16LE(2,22);wav.writeUInt32LE(48000,24);wav.writeUInt32LE(192000,28);wav.writeUInt16LE(4,32);wav.writeUInt16LE(16,34);wav.write('data',36);wav.writeUInt32LE(wav.length-44,40);
 const requests=bundle.actions.map((a,i)=>{const effective=i===0?0:i===4?a.at_frame:i*96000,settled=i===0?1024:i===4?effective:effective+6144;return {action_id:i+1,request_id:id(i+1),operation:a.action,submitted_frame:a.at_frame,bank_context:id(10),asset_generation:id(11),accepted_count:1,accepted_control_tick:i,accepted_render_frame:a.at_frame,terminal:'executed',terminal_observed_frame:effective,effective_frame:effective,input_order:null,phase_context:id(10),phase_transport_epoch:id(12),phase_plan_id:id(13),phase_plan_epoch:id(14),phase_id:id(i+1),phase_asset_generation:id(11),settled_frame:settled};});
 const stages=bundle.routeStates.map((state,i)=>({state_id:state,track_count:1,entry_frame:i*96000,compare_start_frame:i*96000+(i===0?1024:6000),compare_end_frame:i===3?339200:(i+1)*96000,segment_id:bundle.segments[bundle.states.indexOf(state)],asset_generation:id(11),transport_epoch:id(12)}));
 const transitions=bundle.routeEdges.map((edge,i)=>({edge_id:edge,request_id:requests[i+1].request_id,from_state:stages[i].state_id,to_state:stages[i+1].state_id,source_segment:stages[i].segment_id,target_segment:stages[i+1].segment_id,onset_frame:stages[i+1].entry_frame,settled_frame:requests[i+1].settled_frame,overlap_frames:6000,retired_groups_at_onset:1,settled_window_count:1}));
 const report={schema:'bugu.sme.scene-project-report/v3',result:'passed',error_name:null,cleanup_error:null,worker_started:true,worker_joined:true,session_closed:true,provider_destroyed:true,shutdown_resources_observed:true,same_bank:true,same_session:true,content_metadata_observed:true,sfx_absence_observed:true,host_completion_observation_complete:true,shutdown_sample_leases:0,shutdown_live_instances:0,host_completion_dropped:0,provider_live:0,host_completion_capacity_reached:false,host_completion_loss_exhausted:false,provider_opened:16,provider_closed:16,provider_binds:1,provider_unbound:1,provider_read_attempts:1,cleanup_stage:'closed',bank_sha256:bundle.bankHash,bundle_manifest_sha256:bundle.manifestHash,content_sha256:bundle.contentHash,platform_profile_sha256:bundle.platformHash,script_sha256:f.draft.script_sha256,output_sha256:sha256(wav),resolved_state_ids:bundle.states,resolved_segment_ids:bundle.segments,resolved_transition_ids:bundle.edges,route_state_ids:bundle.routeStates,route_edge_ids:bundle.routeEdges,initial_state_id:bundle.initialState,state_count:3,edge_count:3,route_state_count:4,route_edge_count:3,expected_action_count:5,script_actions_completed:5,request_accepted:5,request_terminal:5,stages,transitions,requests,rendered_frames:frames,sample_rate:48000,channels:2,overlap_frames:6000,peak_music_instances:2,peak_stream_windows:2,host_completion_count:4,host_completions:Array.from({length:4},(_,index)=>({instance:{index,generation:1},reason:'stopped'})),resolved_sources:bundle.sources.map(s=>({sound_id:s.id,frames:384000,channels:1,source_sha256:s.hash}))};return {...f,bundle,wav,report};
}
test('V3 runtime guard accepts only explicit bound receipts with observed cleanup and canonical WAV',()=>{const f=runtimeFixture();validateV3Runtime(f.report,f.draft,f.bundle,f.wav);});
test('V3 runtime rejects legacy/stale/wrong-route/missing cleanup receipts and malformed WAV',()=>{for(const mutate of [f=>f.report.schema='bugu.sme.scene-project-report/v1',f=>f.report.bank_sha256=h('0'),f=>f.report.script_sha256=h('0'),f=>f.report.route_state_ids=[...f.bundle.routeStates].reverse(),f=>f.report.provider_destroyed=false,f=>f.report.shutdown_resources_observed=false,f=>f.report.provider_opened=0,f=>f.report.request_terminal=4,f=>f.report.transitions=[],f=>f.report.rendered_frames=2,f=>f.wav.writeUInt16LE(1,22),f=>f.wav=Buffer.from('not wav')]){const bad=runtimeFixture();mutate(bad);assert.throws(()=>validateV3Runtime(bad.report,bad.draft,bad.bundle,bad.wav));}});

test('V3 detailed execution guard rejects fabricated empty observations, wrong phases and partial route timing',()=>{for(const mutate of [f=>f.report.requests=Array(5).fill({}),f=>f.report.stages=Array(4).fill({}),f=>f.report.transitions=Array(3).fill({}),f=>f.report.requests[1].terminal='failed',f=>f.report.requests[1].accepted_count=2,f=>f.report.requests[1].phase_id=f.report.requests[0].phase_id,f=>f.report.requests[1].effective_frame=1,f=>f.report.stages[1].track_count=2,f=>f.report.stages[1].segment_id=f.bundle.segments[0],f=>f.report.transitions[0].overlap_frames=1,f=>f.report.transitions[0].edge_id=f.bundle.edges[1],f=>f.report.host_completions=[],f=>f.report.resolved_sources.pop(),f=>f.report.resolved_sources[0].source_sha256=h('1')]){const f=runtimeFixture();mutate(f);assert.throws(()=>validateV3Runtime(f.report,f.draft,f.bundle,f.wav));}});

test('self-consistent one-frame WAV and receipt cannot stand in for a complete V3 route',()=>{const f=runtimeFixture();f.wav=f.wav.subarray(0,48);f.wav.writeUInt32LE(40,4);f.wav.writeUInt32LE(4,40);f.report.output_sha256=sha256(f.wav);f.report.rendered_frames=1;assert.throws(()=>validateV3Runtime(f.report,f.draft,f.bundle,f.wav),apiError('wav_receipt_mismatch',422));});

test('runtime counts never coerce and completion reasons stay in the successful native enum',()=>{for(const mutate of [f=>f.report.provider_read_attempts='1',f=>f.report.provider_read_attempts=Infinity,f=>f.report.provider_read_attempts=1.5,f=>f.report.host_completions[0].reason='invented_success']){const f=runtimeFixture();mutate(f);assert.throws(()=>validateV3Runtime(f.report,f.draft,f.bundle,f.wav));}});

test('real-process fixture selector can retarget a four-state single-incoming cycle into the qualified branch',()=>{const states=['dawn','pursuit','siege','aftermath'];const d={schema:V3_DRAFT,states:states.map(id=>({id})),edges:states.map((from,i)=>({id:`edge-${i}`,from,to:states[(i+1)%states.length]})),initial_state:'dawn',draft_sha256:h('a'),policy_sha256:h('b')};const action=fixtureRetarget({draft:d});assert.deepEqual(action,{type:'retarget',edgeId:'edge-2',expectedFrom:'siege',expectedTo:'aftermath',newFrom:'dawn',newTo:'aftermath',expectedSourceSha256:h('a'),expectedPolicySha256:h('b')});const changed={...d,edges:d.edges.map(e=>e.id===action.edgeId?{...e,from:action.newFrom,to:action.newTo}:e),draft_sha256:h('9')};const successor=fixtureRetarget({draft:changed});assert.equal(successor.expectedSourceSha256,h('9'));assert.ok(successor.newFrom!==successor.expectedFrom||successor.newTo!==successor.expectedTo);});
test('fixture selector enumerates arbitrary native metadata, not four-state shapes',()=>{for(const n of [2,3,5,8]){const states=Array.from({length:n},(_,i)=>({id:`s${i}`})),edges=states.map((s,i)=>({id:`e${i}`,from:s.id,to:states[(i+1)%n].id}));const d={schema:V3_DRAFT,states,edges,initial_state:'s0',draft_sha256:h('a'),policy_sha256:h('b')};if(n===2){assert.throws(()=>fixtureRetarget({draft:d}));continue;}const action=fixtureRetarget({draft:d});assert.ok(states.some(s=>s.id===action.newFrom)&&states.some(s=>s.id===action.newTo));assert.notEqual(action.newFrom,action.newTo);}});

// New profile is explicit. Synthetic metadata below proves guards only, not PCM.
const timedPolicy={...policy,profile:'bounded-directed-cue-exit/v1',generator:'bugu.sme.graph-cue-preview/v1'};
function cueFixture(){const f=fixture();f.raw.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',sample_rate:48000,ppq:960,bpm:120,frames_per_tick:25,min_tick:2880,max_tick:4608,states:f.raw.states.map(s=>({state:s.id,segment:s.segment_id,cue:'exit-'+s.id,tick:3840,frame:96000}))};return f;}
function cueCommand(){return {type:'set-exit-cue',stateId:'one',segmentId:'segment-one',cueId:'exit-one',expectedTick:3840,tick:3001,expectedSourceSha256:h('a'),expectedPolicySha256:h('b')};}
test('Cue profile requires new exact policy pair and legacy policy entry still rejects it',async()=>{
 const {parseSupportedV3Policy}=await import('../graph_v3.ts');
 assert.equal(parseSupportedV3Policy(JSON.stringify(timedPolicy)),true);assert.equal(parseSupportedV3Policy(JSON.stringify(policy)),false);assert.throws(()=>parseV3Policy(JSON.stringify(timedPolicy)));
 for(const p of [{...timedPolicy,generator:policy.generator},{...policy,generator:timedPolicy.generator},{...timedPolicy,extra:'x'}])assert.throws(()=>parseSupportedV3Policy(JSON.stringify(p)));
});
test('Cue transaction requires explicit native timing, exact membership, old tick and changed bounded integer',()=>{
 const f=cueFixture(),command=cueCommand();validateDraft(f.raw,f.plan,f.planHash);assert.deepEqual(parseCommand(command),command);
 const action=v3CommandToAction(command,f.raw);assert.deepEqual(action,{operation:'set_exit_cue',expected_revision:7,expected_source_sha256:h('a'),set_exit_cue:{state:'one',segment:'segment-one',cue:'exit-one',expected_tick:3840,tick:3001}});
 f.plan.actions=[action];assert.deepEqual(parseV3Plan(f.plan),f.plan);
 assert.throws(()=>v3CommandToAction(command,fixture().raw));assert.throws(()=>commandToPlanAction(command,7));
 for(const patch of [{tick:2879},{tick:4609},{tick:3001.1},{tick:'3001'},{tick:3840},{expectedTick:3001},{stateId:'two'},{segmentId:'segment-two'},{cueId:'exit-two'},{expectedPolicySha256:h('0')},{expectedSourceSha256:h('0')},{frame:75025}])assert.throws(()=>v3CommandToAction({...command,...patch},f.raw));
});
test('Cue metadata strictly binds all state identities and tick-to-frame conversion; recovery includes it',()=>{
 const f=cueFixture();const original=v3RecoveryBinding(f.raw);f.raw.cue_timing.states[0].tick=3001;f.raw.cue_timing.states[0].frame=75025;assert.notEqual(v3RecoveryBinding(f.raw).graphHash,original.graphHash);
 for(const mutate of [r=>r.cue_timing=null,r=>r.cue_timing.extra=1,r=>r.cue_timing.frames_per_tick=24,r=>r.cue_timing.states.pop(),r=>r.cue_timing.states.push(r.cue_timing.states[0]),r=>r.cue_timing.states[0].state='two',r=>r.cue_timing.states[0].segment='segment-two',r=>r.cue_timing.states[0].cue=r.cue_timing.states[1].cue,r=>r.cue_timing.states[0].tick=2880.5,r=>r.cue_timing.states[0].frame=96001]){const bad=cueFixture();mutate(bad.raw);assert.throws(()=>validateDraft(bad.raw,bad.plan,bad.planHash));}
});
test('Cue plan rejects hidden derived fields and coercion before durable replay',()=>{
 for(const mutate of [p=>p.actions[0].set_exit_cue.frame=75025,p=>p.actions[0].set_exit_cue.expected_tick='3840',p=>p.actions[0].set_exit_cue.tick=4609,p=>p.actions[0].set_exit_cue.tick=3001.5,p=>p.actions[0].set_exit_cue.state='',p=>p.actions[0].set_exit_cue=null]){const f=cueFixture();f.plan.actions=[v3CommandToAction(cueCommand(),f.raw)];mutate(f.plan);assert.throws(()=>parseV3Plan(f.plan));}
});
function timedBundleFixture(){
 const f=bundleFixture();f.draft.cue_timing=cueFixture().raw.cue_timing;f.draft.cue_timing.states[0].tick=3001;f.draft.cue_timing.states[0].frame=75025;
 f.files['scene-policy.json']=Buffer.from(JSON.stringify(timedPolicy));
 const script=JSON.parse(f.files['scene-script.json']);const totals=[0,75025,171025,267025];
 script.actions.forEach((a,i)=>{a.at_frame=i===0?0:i===4?Math.floor(totals[3]/256)*256+51200:Math.floor(totals[i-1]/256)*256+49152;a.deadline_frame=i===0?16384:a.at_frame+(i===4?50944:120064);});
 f.files['scene-script.json']=Buffer.from(JSON.stringify(script));
 const provenance=JSON.parse(f.files['preview-provenance.json']);provenance.generator=timedPolicy.generator;
 provenance.policy_sha256=f.draft.policy_sha256=sha256(f.files['scene-policy.json']);provenance.script_sha256=f.draft.script_sha256=sha256(f.files['scene-script.json']);
 f.files['preview-provenance.json']=Buffer.from(JSON.stringify(provenance));f.draft.provenance_sha256=sha256(f.files['preview-provenance.json']);
 const manifest=JSON.parse(f.files['manifest.json']);manifest.profile='bounded_directed_cue_exit_v1';
 for(const [key,file] of [['policy','scene-policy.json'],['script','scene-script.json'],['preview_provenance','preview-provenance.json']])manifest[key]={file,bytes:f.files[file].length,sha256:sha256(f.files[file])};
 f.files['manifest.json']=Buffer.from(JSON.stringify(manifest));
 Object.assign(f.summary,{policy_sha256:f.draft.policy_sha256,script_sha256:f.draft.script_sha256,preview_provenance_sha256:f.draft.provenance_sha256,manifest_sha256:sha256(f.files['manifest.json'])});return f;
}
test('Cue bundle guard derives nonquantized cumulative schedule only under matching explicit capability',()=>{
 const f=timedBundleFixture(),facts=validateV3Bundle(f.summary,f.draft,f.files);assert.deepEqual(facts.routeExitFrames,[75025,96000,96000,75025]);assert.equal(facts.actions[2].at_frame,124160);assert.equal(facts.actions.at(-1).at_frame,318208);
 for(const mutate of [f=>delete f.draft.cue_timing,f=>f.draft.cue_timing.states[0].frame=96000,f=>f.draft.cue_timing.states[1].frame=75025]){const bad=timedBundleFixture();mutate(bad);assert.throws(()=>validateV3Bundle(bad.summary,bad.draft,bad.files));}
 const fixed=bundleFixture();fixed.draft.cue_timing=cueFixture().raw.cue_timing;assert.throws(()=>validateV3Bundle(fixed.summary,fixed.draft,fixed.files));
});

test('resident overlay draft stays source-only, participates in recovery identity and rejects ordinary playback',()=>{
 const f=fixture(),before=v3RecoveryBinding(f.raw).graphHash;
 f.raw.stinger_overlay={definition:JSON.stringify(overlayDefinition()),runtime_qualified:false,requires_explicit_overlay_bundle:true};
 const parsed=validateDraft(f.raw,f.plan,f.planHash);assert.equal(parsed.stinger_overlay.runtime_qualified,false);
 assert.notEqual(v3RecoveryBinding(parsed).graphHash,before);
 for(const change of [x=>x.runtime_qualified=true,x=>x.requires_explicit_overlay_bundle=false,x=>x.definition='',x=>x.definition='x'.repeat(4097),x=>x.extra=true]){
  const bad=structuredClone(f.raw);change(bad.stinger_overlay);assert.throws(()=>validateDraft(bad,f.plan,f.planHash));
 }
 const timed=cueFixture();timed.raw.stinger_overlay=f.raw.stinger_overlay;assert.throws(()=>validateDraft(timed.raw,timed.plan,timed.planHash));
 const built=bundleFixture();built.draft.stinger_overlay=f.raw.stinger_overlay;assert.throws(()=>validateV3Bundle(built.summary,built.draft,built.files));
});

function overlayDefinition(){return {schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:'ffffffffffffffff',source_path:'media/stinger.wav',audio_sha256:'a'.repeat(64),frames:12,sync:'next_bar'};}
function overlayFixture(){const f=fixture();f.raw.stinger_overlay={definition:JSON.stringify(overlayDefinition()),runtime_qualified:false,requires_explicit_overlay_bundle:true};return f;}
test('overlay source parser rejects duplicates coercion unknown fields unsafe paths and unsupported sync',()=>{
 const valid=JSON.stringify(overlayDefinition());assert.equal(parseOverlayDefinition(valid).stinger_id,'ffffffffffffffff');
 for(const value of [valid.replace('"frames":12','"frames":1e1'),valid.replace('"frames":12','"frames":12.0'),valid.replace('"frames":12','"frames":"12"'),valid.replace('"frames":12','"frames":0'),valid.replace('"frames":12','"frames":48001'),valid.replace('"sync":"next_bar"','"sync":"next_cue"'),valid.replace('media/stinger.wav','../escape.wav'),valid.replace('media/stinger.wav','C:/escape.wav'),valid.replace('media/stinger.wav','media/音.wav'),valid.replace('{','{\u00a0'),valid.replace('"sync":"next_bar"','"frames":12'),valid.replace('"sync":"next_bar"','"\\u0066rames":12'),valid.replace('"frames":12','"extra":12'),valid+'x',valid.replace('ffffffffffffffff','0000000000000000')])assert.throws(()=>parseOverlayDefinition(value));
 for(const v of [0,-256,257,1048576,'32768',NaN,Infinity])assert.throws(()=>triggerFrame(v));assert.equal(triggerFrame(32768),32768);
});
test('overlay command edits only retained definition ID/sync and binds source policy and exact previous definition',()=>{
 const f=overlayFixture();const command={type:'set-stinger-overlay',expectedDefinition:f.raw.stinger_overlay.definition,stingerId:'0020000000000001',sync:'next_beat',expectedSourceSha256:f.raw.draft_sha256,expectedPolicySha256:f.raw.policy_sha256};
 assert.deepEqual(parseCommand(command),command);const action=v3CommandToAction(command,f.raw);const d=parseOverlayDefinition(action.set_stinger_overlay.definition);assert.equal(d.source_path,overlayDefinition().source_path);assert.equal(d.audio_sha256,overlayDefinition().audio_sha256);assert.equal(d.frames,12);assert.equal(d.stinger_id,'0020000000000001');assert.equal(d.sync,'next_beat');
 assert.throws(()=>commandToPlanAction(command,7));for(const patch of [{source_path:'other.wav'},{expectedDefinition:'{}'},{stingerId:9007199254740993},{expectedSourceSha256:h('b')},{expectedPolicySha256:h('a')}])assert.throws(()=>v3CommandToAction({...command,...patch},f.raw));
 const old=fixture();assert.throws(()=>v3CommandToAction(command,old.raw));f.raw.cue_timing={};assert.throws(()=>v3CommandToAction(command,f.raw));
});
test('overlay recovery plan retains strict native metadata action and unknown nested keys are rejected',()=>{
 const f=overlayFixture(),action=v3CommandToAction({type:'set-stinger-overlay',expectedDefinition:f.raw.stinger_overlay.definition,stingerId:'0020000000000001',sync:'next_beat',expectedSourceSha256:f.raw.draft_sha256,expectedPolicySha256:f.raw.policy_sha256},f.raw);f.plan.actions=[action];assert.deepEqual(parseV3Plan(f.plan),f.plan);f.plan.actions[0].set_stinger_overlay.extra=true;assert.throws(()=>parseV3Plan(f.plan));
});
test('explicit overlay executable pins do not require or substitute runtimeV3 and reject argv',()=>{
 const pin={path:'/tmp/tool',sha256:h('a')},c={workRoot:'/tmp/work',projects:[],executables:{author:pin,preview:pin,runtime:pin,projectV3:pin,stingerPublisherV1:pin,stingerRuntimeV1:pin}};assert.deepEqual(parseStartupConfig(c).executables,c.executables);for(const role of ['stingerPublisherV1','stingerRuntimeV1'])assert.throws(()=>parseStartupConfig({...c,executables:{...c.executables,[role]:{...pin,argv:['bad']}}}));
});
function mixedFixture(){
 const f=runtimeFixture(),project=Buffer.from('synthetic source binding, not native evidence');f.draft.draft_sha256=sha256(project);f.draft.dirty=false;
 const audio=Buffer.alloc(68);audio.write('RIFF');audio.writeUInt32LE(60,4);audio.write('WAVEfmt ',8);audio.writeUInt32LE(16,16);audio.writeUInt16LE(1,20);audio.writeUInt16LE(1,22);audio.writeUInt32LE(48000,24);audio.writeUInt32LE(96000,28);audio.writeUInt16LE(2,32);audio.writeUInt16LE(16,34);audio.write('data',36);audio.writeUInt32LE(24,40);
 const definition={...overlayDefinition(),audio_sha256:sha256(audio)};f.draft.stinger_overlay={definition:JSON.stringify(definition),runtime_qualified:false,requires_explicit_overlay_bundle:true};
 const provenance=JSON.parse(f.files['preview-provenance.json']);provenance.source_sha256=f.draft.draft_sha256;f.files['preview-provenance.json']=Buffer.from(JSON.stringify(provenance));f.draft.provenance_sha256=sha256(f.files['preview-provenance.json']);
 const manifest=JSON.parse(f.files['manifest.json']);manifest.project_sha256=f.draft.draft_sha256;manifest.preview_provenance={file:'preview-provenance.json',bytes:f.files['preview-provenance.json'].length,sha256:f.draft.provenance_sha256};f.files['manifest.json']=Buffer.from(JSON.stringify(manifest));
 const outer={'project.toml':project,'overlay.json':Buffer.from(f.draft.stinger_overlay.definition),'overlay.wav':audio};const p=(file,bytes)=>({file,bytes:bytes.length,sha256:sha256(bytes)});
 const envelope={schema:'bugu.sme.scene-stinger-bundle/v1',profile:'offline_fixed_v3_resident_stinger_v1',project:p('project.toml',project),overlay:p('overlay.json',outer['overlay.json']),audio:p('overlay.wav',audio),scene_manifest:p('scene/manifest.json',f.files['manifest.json']),trigger_at_frame:32768,max_real_voices:9,max_groups:3,max_stingers:1};outer['envelope.json']=Buffer.from(JSON.stringify(envelope));
 const summary={schema:'bugu.sme.scene-stinger-author-result/v1',scope:'compiled_bundle_integrity_not_runtime_admission',envelope_sha256:sha256(outer['envelope.json']),scene_manifest_sha256:sha256(f.files['manifest.json']),audio_sha256:sha256(audio),trigger_at_frame:32768};
 const facts=validateStingerBundle(summary,f.draft,outer,f.files,32768,project,audio);f.report.bundle_manifest_sha256=facts.scene.manifestHash;f.report.host_completions.push({instance:{index:19,generation:1},reason:'finished'});f.report.host_completion_count++;
 const first=f.report.requests[0],overlay={envelope_sha256:facts.envelopeHash,definition_sha256:facts.definitionHash,audio_sha256:facts.audioHash,event_id:definition.stinger_id,sync:definition.sync,requested_frame:32768,submitted_frame:32768,ticket_serial:1,binding_serial:1,asset_generation:first.asset_generation,transport_epoch:first.phase_transport_epoch,device_epoch:1,accepted_frame:32768,accepted_control_tick:2,accepted_input_order:2,phase_context:first.phase_context,phase_transport_epoch:first.phase_transport_epoch,phase_asset_generation:first.asset_generation,effective_frame:96000,phase_plan_id:'0000000000000099',phase_id:'0000000000000001',phase_plan_epoch:'0000000000000001',terminal_reason:'natural',boundary_frame:96012,last_sample_frame:96011,preparation_failure:null,drained_observed_frame:96256,acknowledged:true,real_voice_budget:9,group_budget:3,stinger_budget:1};
 const report={schema:'bugu.sme.scene-stinger-report/v1',scene:f.report,overlay};return {...f,outer,project,audio,summary,facts,report};
}
test('explicit overlay bundle verifies actual bytes and leaves legacy bundle validator closed',()=>{
 const f=mixedFixture();assert.equal(f.facts.definition.stinger_id,'ffffffffffffffff');assert.throws(()=>validateV3Bundle(f.summary,f.draft,f.files));
 for(const mutate of [f=>f.outer['overlay.wav'][44]^=1,f=>f.outer['project.toml']=Buffer.from('other'),f=>f.summary.trigger_at_frame=33024,f=>f.draft.cue_timing={},f=>f.outer['overlay.json']=Buffer.from('{}'),f=>f.summary.audio_sha256=h('0')]){const bad=mixedFixture();mutate(bad);assert.throws(()=>validateStingerBundle(bad.summary,bad.draft,bad.outer,bad.files,32768,bad.project,bad.audio));}
});
test('mixed runtime verifies onset identity natural end drain ack and ninth-voice completion without relaxing legacy runtime',()=>{
 const f=mixedFixture();assert.equal(validateStingerRuntime(f.report,f.draft,f.facts,f.wav).effectiveFrame,96000);assert.throws(()=>validateV3Runtime(f.report.scene,f.draft,f.facts.scene,f.wav));
 for(const mutate of [f=>f.report.overlay.event_id=123,f=>f.report.overlay.effective_frame++,f=>f.report.overlay.acknowledged=false,f=>f.report.overlay.preparation_failure='cancelled',f=>f.report.overlay.boundary_frame++,f=>f.report.overlay.drained_observed_frame=96001,f=>f.report.overlay.phase_asset_generation='0000000000000001',f=>f.report.scene.host_completion_count--,f=>f.report.scene.peak_music_instances=10,f=>f.report.scene.session_closed=false]){const bad=mixedFixture();mutate(bad);assert.throws(()=>validateStingerRuntime(bad.report,bad.draft,bad.facts,bad.wav));}
});
test('mixed output inventories require every bound input copy and exact listed hashes',()=>{
 const f=mixedFixture(),files={...f.outer,'output.wav':f.wav,'report.json':Buffer.from(JSON.stringify(f.report)),'script.json':f.files['scene-script.json'],'scene-policy.json':f.files['scene-policy.json'],'preview-provenance.json':f.files['preview-provenance.json'],'bundle-manifest.json':f.files['manifest.json']};const listed=Object.entries(files).map(([name,bytes])=>({name,bytes:bytes.length,sha256:sha256(bytes)}));files['artifacts.json']=Buffer.from(JSON.stringify({schema:'bugu.sme.scene-stinger-artifacts/v1',result:'passed',files:listed,listed_bytes:listed.reduce((n,f)=>n+f.bytes,0),output_budget_bytes:8*1024*1024,self_hash_excluded:true}));validateStingerArtifacts(files,f.outer,f.files);assert.throws(()=>exactInventory([...RENDER_FILES,'extra'],RENDER_FILES));assert.throws(()=>validateStingerArtifacts({...files,'overlay.wav':Buffer.alloc(68)},f.outer,f.files));assert.throws(()=>validateStingerArtifacts({...files,'report.json':Buffer.from('{}')},f.outer,f.files));
});

test('legacy runtime tolerates absent/null new timing but rejects constant tempo and held-loop witness facts',()=>{
 const f=runtimeFixture();validateV3Runtime({...f.report,constant_tempo:null,held_loop_boundary:false,loop_boundary_frame:null,loop_post_boundary_frames:0},f.draft,f.bundle,f.wav);
 for(const patch of [{constant_tempo:{}},{held_loop_boundary:true},{loop_boundary_frame:384000},{loop_post_boundary_frames:256}])assert.throws(()=>validateV3Runtime({...f.report,...patch},f.draft,f.bundle,f.wav));
});

test('new constant-tempo Stinger wire identity cannot silently enter fixed editor validators',()=>{
 // Synthetic protocol coverage only. Native qualification does not grant UI capability.
 for(const bpm of [120,125,128,144,150]){
  for(const includeBpm of [true,false]){
   const f=mixedFixture();
   const envelope={...JSON.parse(f.outer['envelope.json']),schema:'bugu.sme.scene-constant-tempo-stinger-bundle/v1',profile:'offline_constant_tempo_v3_resident_stinger_v1',...(includeBpm?{bpm}:{})};
   f.outer['envelope.json']=Buffer.from(JSON.stringify(envelope));
   f.summary={...f.summary,schema:'bugu.sme.scene-constant-tempo-stinger-author-result/v1',envelope_sha256:sha256(f.outer['envelope.json'])};
   assert.throws(()=>validateStingerBundle(f.summary,f.draft,f.outer,f.files,32768,f.project,f.audio));
  }
  const f=mixedFixture();
  const before=structuredClone(f.draft);
  const report={...f.report,schema:'bugu.sme.scene-constant-tempo-stinger-report/v1'};
  assert.throws(()=>validateStingerRuntime(report,f.draft,f.facts,f.wav));
  assert.deepEqual(f.draft,before);
 }
});
