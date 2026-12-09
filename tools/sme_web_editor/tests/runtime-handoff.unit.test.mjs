/** Synthetic recipient protocol guards only. No native process or PCM oracle runs. */
import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import {existsSync} from 'node:fs';
import {mkdir,readFile,readdir,stat,symlink,writeFile} from 'node:fs/promises';
import {inspectRuntimeHandoff,validateHandoffRender,reproduceRuntimeHandoff,publishHandoffReceipt} from '../runtime_handoff.ts';
import {nativeStableId} from '../build_quality.ts';
import {constantTempoFacts} from '../constant_tempo.ts';
import {storedZip} from '../portable_export.ts';
import {RUNTIME_EXPORT_LIMITS} from '../runtime_export.ts';
import {RUNTIME_OUTPUT_FILES} from '../runtime_timeline.ts';
import {sha256} from '../safety.ts';
import {apiError,fileIdentity,fixtureDirectory} from './test-helpers.mjs';
import {fixture,h,jsonBytes,routeBinding,sealArchive,sealOutput} from './runtime-handoff-synthetic-fixture.mjs';

const inspect=f=>inspectRuntimeHandoff(f.archive,f.expectedSha256,f.runtimePin);
const rejectArchive=bytes=>assert.throws(()=>inspectRuntimeHandoff(bytes,sha256(bytes),{sha256:h('e')}));
const updateReport=(f,change)=>{change(f.report);f.output['report.json']=jsonBytes(f.report);sealOutput(f.output);};
const updateNative=(f,change)=>{change(f.native);f.files['manifest.json']=jsonBytes(f.native);sealArchive(f);};
function bindChangedPayload(f,name,key){
  f.native[key]={file:name,bytes:f.files[name].length,sha256:sha256(f.files[name])};
  f.files['manifest.json']=jsonBytes(f.native);sealArchive(f);
}
function zipRecords(bytes){
  const end=bytes.length-22,start=bytes.readUInt32LE(end+16),records=[];let cursor=start;
  for(let i=0;i<bytes.readUInt16LE(end+10);i++){
    const length=bytes.readUInt16LE(cursor+28),local=bytes.readUInt32LE(cursor+42);
    records.push({central:cursor,local,name:bytes.subarray(cursor+46,cursor+46+length).toString(),
      data:local+30+bytes.readUInt16LE(local+26),size:bytes.readUInt32LE(cursor+24)});
    cursor+=46+length;
  }
  return {end,start,records};
}

for(const mode of ['ordinary','constant','cue'])for(const hop of [false,true]){
  test(`synthetic ${mode} ${hop?'one-hop':'zero-hop'} archive and full output pass only bounded metadata guards`,()=>{
    const f=fixture({mode,hop,routeMode:hop?'custom':'default'}),inspection=inspect(f);
    assert.equal(inspection.scope,'archive_integrity_not_native_admission');
    assert.equal(inspection.archiveSha256,sha256(f.archive));
    assert.equal(inspection.archiveBytes,f.archive.length);
    assert.equal(inspection.profile,f.native.profile);
    assert.equal(inspection.routeMode,hop?'custom':'default');
    assert.deepEqual(inspection.stateIds,hop?['one','two']:['one']);
    assert.deepEqual(inspection.edgeIds,hop?['one-to-two']:[]);
    assert.deepEqual(f.native.states.map(s=>s.id),['one','two'].map(nativeStableId));
    assert.deepEqual(Object.keys(f.output).sort(),[...RUNTIME_OUTPUT_FILES].sort());
    assert.equal(JSON.parse(f.output['artifacts.json']).files.length,6);
    assert.doesNotThrow(()=>validateHandoffRender(inspection,f.output));
  });
}

test('wrong caller SHA and foreign runtime pin fail despite an otherwise canonical archive',()=>{
  const f=fixture();
  assert.throws(()=>inspectRuntimeHandoff(f.archive,h('0'),f.runtimePin),apiError('invalid_runtime_handoff'));
  assert.throws(()=>inspectRuntimeHandoff(f.archive,f.expectedSha256,{sha256:h('f')}),apiError('invalid_runtime_handoff'));
  assert.throws(()=>inspectRuntimeHandoff(f.archive,f.expectedSha256,{sha256:'NOT-SHA256'}),apiError('invalid_hash'));
});

const zipMutations=[
  ['central CRC', (b,r)=>b.writeUInt32LE((b.readUInt32LE(r.central+16)^1)>>>0,r.central+16)],
  ['local CRC', (b,r)=>b.writeUInt32LE((b.readUInt32LE(r.local+14)^1)>>>0,r.local+14)],
  ['compressed method in both headers', (b,r)=>{b.writeUInt16LE(8,r.local+8);b.writeUInt16LE(8,r.central+10);}],
  ['symlink Unix attributes', (b,r)=>{b.writeUInt16LE(0x0314,r.central+4);b.writeUInt32LE((0xa1ff<<16)>>>0,r.central+38);}],
  ['noncanonical file attributes', (b,r)=>b.writeUInt32LE(16,r.central+38)],
  ['local extra field', (b,r)=>b.writeUInt16LE(1,r.local+28)],
  ['central extra field', (b,r)=>b.writeUInt16LE(1,r.central+30)],
  ['central entry comment', (b,r)=>b.writeUInt16LE(1,r.central+32)],
  ['local/central filename disagreement', (b,r)=>b.writeUInt8('X'.charCodeAt(0),r.local+30)],
  ['local/central length disagreement', (b,r)=>b.writeUInt32LE(r.size+1,r.local+22)],
  ['local offset into directory', (b,r,z)=>b.writeUInt32LE(z.start,r.central+42)],
  ['entry payload beyond directory', (b,r)=>b.writeUInt32LE(0xffffffff,r.central+24)],
  ['excessive filename bound', (b,r)=>b.writeUInt16LE(65,r.central+28)],
  ['encrypted flags', (b,r)=>{b.writeUInt16LE(0x801,r.local+6);b.writeUInt16LE(0x801,r.central+8);}],
  ['data descriptor flags', (b,r)=>{b.writeUInt16LE(0x808,r.local+6);b.writeUInt16LE(0x808,r.central+8);}],
  ['noncanonical version', (b,r)=>b.writeUInt16LE(45,r.central+6)],
  ['nonzero EOCD disk', (b,r,z)=>b.writeUInt16LE(1,z.end+4)],
  ['wrong EOCD count', (b,r,z)=>b.writeUInt16LE(7,z.end+10)],
  ['wrong directory size', (b,r,z)=>b.writeUInt32LE(0,z.end+12)],
  ['unrecognized member path', (b,r)=>{b.write('bundle/evil.smebank',r.local+30);b.write('bundle/evil.smebank',r.central+46);}],
  ['non-ASCII member path', (b,r)=>b.writeUInt8(0xff,r.central+46)],
];
for(const [label,mutate] of zipMutations)test(`canonical ZIP rejects ${label} even with a fresh caller hash`,()=>{
  const f=fixture(),bytes=Buffer.from(f.archive),z=zipRecords(bytes),r=z.records.find(r=>r.name==='bundle/bank.smebank');
  mutate(bytes,r,z);rejectArchive(bytes);
});

test('canonical ZIP rejects duplicate entries, extra members, comments, truncation and oversize input',()=>{
  const f=fixture(),bytes=Buffer.from(f.archive),z=zipRecords(bytes);
  const first=z.records.find(r=>r.name==='bundle/preview-provenance.json'),last=z.records.find(r=>r.name==='handoff.json');
  // Duplicate a complete central record of a different length, preserving its local offset.
  const duplicate=Buffer.from(bytes.subarray(first.central,first.central+46+Buffer.byteLength(first.name)));
  const middle=Buffer.concat([bytes.subarray(z.start,last.central),duplicate]);
  const end=Buffer.from(bytes.subarray(z.end));end.writeUInt32LE(middle.length,12);
  rejectArchive(Buffer.concat([bytes.subarray(0,z.start),middle,end]));
  rejectArchive(storedZip([...f.entries,{path:'extra.txt',data:Buffer.from('extra')}]));
  rejectArchive(Buffer.concat([f.archive,Buffer.from('ZIP comment')]));
  rejectArchive(f.archive.subarray(0,f.archive.length-1));
  rejectArchive(Buffer.alloc(21));
  rejectArchive(Buffer.alloc(RUNTIME_EXPORT_LIMITS.zipBytes+1));
});

test('archive inventory rejects changed bytes even when ZIP CRC and outer SHA are current',()=>{
  const f=fixture(),entries=f.entries.map(e=>({...e,data:Buffer.from(e.data)}));
  entries.find(e=>e.path==='README.txt').data=Buffer.from('Uninventoried README edit.');
  rejectArchive(storedZip(entries));
});

test('handoff and bundle strict JSON reject duplicate keys despite resealed outer hashes',()=>{
  const f=fixture(),entries=f.entries.map(e=>({...e}));
  entries.at(-1).data=Buffer.from(f.entries.at(-1).data.toString().replace('"sessionRevision":3','"sessionRevision":3,"sessionRevision":3'));
  rejectArchive(storedZip(entries));
  const g=fixture();g.files['manifest.json']=Buffer.from(g.files['manifest.json'].toString().replace('"quantum_frames":256','"quantum_frames":256,"quantum_frames":256'));
  sealArchive(g);assert.throws(()=>inspect(g),apiError('invalid_build_quality'));
});

const handoffMutations=[
  ['saved/document revision disagreement',m=>m.project.documentRevision++],
  ['generation overflow',m=>m.project.generation=9],
  ['runtime tool from another kit',m=>m.tools.runtimeV3.sha256=h('9')],
  ['tree hash',m=>m.bundle.treeSha256=h('0')],
  ['bank hash',m=>m.bundle.bankSha256=h('0')],
  ['native manifest hash',m=>m.bundle.manifestSha256=h('0')],
  ['route source hash',m=>m.route.sourceSha256=h('0')],
  ['route policy hash',m=>m.route.policySha256=h('0')],
  ['route script hash',m=>m.route.scriptSha256=h('0')],
  ['route provenance hash',m=>m.route.provenanceSha256=h('0')],
  ['route binding hash',m=>m.route.routeBindingSha256=h('0')],
  ['route plan hash',m=>m.route.planSha256=h('0')],
  ['changed route mode with stale plan',m=>m.route.mode='custom'],
  ['foreign authored state',m=>m.route.stateIds[0]='foreign'],
  ['route hop cardinality',m=>m.route.edgeIds=['one-to-two']],
  ['route stop frame',m=>m.route.stopAtFrame+=256],
  ['unsupported route mode',m=>m.route.mode='live'],
  ['unsupported handoff scope',m=>m.scope='sdk'],
  ['unsafe route identity',m=>m.route.stateIds[0]='one\u0000'],
  ['preview bytes over limit',m=>m.preview.bytes=8*1024*1024+1],
];
for(const [label,change] of handoffMutations)test(`handoff rejects ${label}`,()=>{
  const f=fixture();sealArchive(f,change);assert.throws(()=>inspect(f),apiError('invalid_runtime_handoff'));
});

for(const [label,change] of [
  ['policy/profile mismatch',n=>n.profile='bounded_directed_cue_exit_v1'],
  ['undeclared constant tempo',n=>n.constant_tempo=constantTempoFacts(125)],
  ['unbound source hash',n=>n.project_sha256=h('0')],
  ['wrong bank payload hash',n=>n.bank.sha256=h('0')],
  ['wrong script payload bytes',n=>n.script.bytes++],
  ['duplicate state ID',n=>n.states[1].id=n.states[0].id],
  ['duplicate segment ID',n=>n.states[1].segment_id=n.states[0].segment_id],
  ['zero stable ID',n=>n.states[0].id='0'.repeat(16)],
  ['foreign initial state',n=>n.initial_state_id=n.states[1].id],
  ['self transition',n=>n.edges[0].to=n.edges[0].from],
  ['too few sources',n=>n.sources.pop()],
  ['duplicate source path',n=>n.sources[1].path=n.sources[0].path],
  ['traversing source path',n=>n.sources[0].path='../secret.wav'],
])test(`native manifest rejects ${label} after outer resealing`,()=>{
  const f=fixture();updateNative(f,change);assert.throws(()=>inspect(f),apiError('invalid_runtime_handoff'));
});

test('declared constant-tempo policy and native facts must agree exactly',()=>{
  const f=fixture({mode:'constant'});updateNative(f,n=>n.constant_tempo=constantTempoFacts(128));
  assert.throws(()=>inspect(f),apiError('invalid_runtime_handoff'));
});

test('authored route must follow native edge endpoints, even with a consistent route-binding digest',()=>{
  const f=fixture({hop:true});f.handoff.route.stateIds=['one','one'];
  f.handoff.route.routeBindingSha256=routeBinding(f.handoff.project.sourceSha256,f.handoff.project.policySha256,['one','one'].map(nativeStableId),[nativeStableId('one-to-two')]);
  sealArchive(f);assert.throws(()=>inspect(f),apiError('invalid_runtime_handoff'));
});

test('default route must take the deterministic outgoing edge rather than stop early',()=>{
  const f=fixture();updateNative(f,n=>{n.edges[0].from=n.states[0].id;n.edges[0].to=n.states[1].id;});
  assert.throws(()=>inspect(f),apiError('invalid_runtime_handoff'));
});

test('provenance generator and coverage remain checked after hashes are resealed',()=>{
  for(const change of [p=>p.generator='bugu.sme.graph-cue-preview/v1',p=>p.covers_all_graph_edges=true,p=>p.route_state_ids=['0000000000000001']]){
    const f=fixture();change(f.provenance);f.files['preview-provenance.json']=jsonBytes(f.provenance);
    f.handoff.route.provenanceSha256=sha256(f.files['preview-provenance.json']);
    bindChangedPayload(f,'preview-provenance.json','preview_provenance');assert.throws(()=>inspect(f),apiError('invalid_runtime_handoff'));
  }
});

test('ordinary script cadence is independently checked after every metadata hash is resealed',()=>{
  const f=fixture();f.actions[1].at_frame+=256;f.actions[1].deadline_frame+=256;
  f.files['scene-script.json']=jsonBytes({schema:'bugu.sme.scene-graph-script/v1',actions:f.actions});
  f.handoff.route.scriptSha256=sha256(f.files['scene-script.json']);f.handoff.route.stopAtFrame+=256;
  f.provenance.script_sha256=f.handoff.route.scriptSha256;f.files['preview-provenance.json']=jsonBytes(f.provenance);
  f.handoff.route.provenanceSha256=sha256(f.files['preview-provenance.json']);
  bindChangedPayload(f,'scene-script.json','script');bindChangedPayload(f,'preview-provenance.json','preview_provenance');
  assert.throws(()=>inspect(f),apiError('invalid_runtime_handoff'));
});

test('private inspection snapshot survives caller buffer/metadata edits and rejects copied or forged handles',()=>{
  const f=fixture(),inspection=inspect(f);
  f.archive.fill(0);Object.assign(inspection,{profile:'forged',previewSha256:h('0'),runtimeSha256:h('0')});
  inspection.stateIds.splice(0,1,'foreign');inspection.edgeIds.push('foreign');
  f.files['manifest.json'].fill(0);f.handoff.preview.sha256=h('0');
  assert.doesNotThrow(()=>validateHandoffRender(inspection,f.output));
  assert.throws(()=>validateHandoffRender({...inspection},f.output),apiError('invalid_runtime_handoff'));
  assert.throws(()=>validateHandoffRender(JSON.parse(JSON.stringify(inspection)),f.output),apiError('invalid_runtime_handoff'));
  updateReport(f,r=>r.output_sha256=h('0'));
  assert.throws(()=>validateHandoffRender(inspection,f.output),apiError('invalid_runtime_handoff'));
});

test('complete native receipt accepts ASCII SHA arrays without weakening exact byte bindings',()=>{
  const f=fixture(),inspection=inspect(f);
  updateReport(f,r=>{for(const key of ['bank_sha256','bundle_manifest_sha256','content_sha256','platform_profile_sha256','script_sha256','output_sha256'])r[key]=[...Buffer.from(r[key])];
    for(const source of r.resolved_sources)source.source_sha256=[...Buffer.from(source.source_sha256)];});
  assert.doesNotThrow(()=>validateHandoffRender(inspection,f.output));
});

for(const name of ['script.json','bundle-manifest.json','scene-policy.json','preview-provenance.json'])test(`output rejects changed retained ${name}, even with fresh inventory`,()=>{
  const f=fixture(),inspection=inspect(f);f.output[name]=Buffer.concat([f.output[name],Buffer.from(' ')]);sealOutput(f.output);
  assert.throws(()=>validateHandoffRender(inspection,f.output),apiError('invalid_runtime_output'));
});

test('output must have exactly seven files and a complete fresh six-member inventory',()=>{
  for(const change of [out=>delete out['script.json'],out=>out['extra.txt']=Buffer.from('extra'),out=>out['output.wav']=new Uint8Array(out['output.wav'])]){
    const f=fixture(),inspection=inspect(f);change(f.output);assert.throws(()=>validateHandoffRender(inspection,f.output),apiError('invalid_runtime_output'));
  }
  for(const change of [a=>a.files[1]=a.files[0],a=>a.files.pop(),a=>a.listed_bytes++,a=>a.self_hash_excluded=false,a=>a.files[0].sha256=h('0')]){
    const f=fixture(),inspection=inspect(f),inventory=JSON.parse(f.output['artifacts.json']);change(inventory);
    f.output['artifacts.json']=jsonBytes(inventory);assert.throws(()=>validateHandoffRender(inspection,f.output),apiError('invalid_runtime_output'));
  }
});

test('stale output inventory catches modified report and WAV before trusting report contents',()=>{
  for(const name of ['report.json','output.wav']){
    const f=fixture(),inspection=inspect(f);f.output[name]=Buffer.concat([f.output[name],Buffer.from(' ')]);
    assert.throws(()=>validateHandoffRender(inspection,f.output),apiError('invalid_runtime_output'));
  }
});

const reportMutations=[
  ['result failure',r=>r.result='failed'],['cleanup still open',r=>r.cleanup_stage='open'],
  ['missing worker join',r=>r.worker_joined=false],['leaked provider',r=>r.provider_live=1],
  ['missing provider close',r=>r.provider_closed=15],['lost completion',r=>r.host_completion_dropped=1],
  ['no read attempts',r=>r.provider_read_attempts=0],['held loop boundary',r=>r.held_loop_boundary=true],
  ['foreign bank hash',r=>r.bank_sha256=h('0')],['foreign manifest hash',r=>r.bundle_manifest_sha256=h('0')],
  ['foreign script hash',r=>r.script_sha256=h('0')],['foreign source hash',r=>r.resolved_sources[0].source_sha256=h('0')],
  ['incomplete source inventory',r=>r.resolved_sources.pop()],['duplicate source identity',r=>r.resolved_sources[1]=r.resolved_sources[0]],
  ['wrong source frames',r=>r.resolved_sources[0].frames++],['wrong rendered frames',r=>r.rendered_frames+=256],
  ['wrong sample rate',r=>r.sample_rate=44100],['undeclared tempo',r=>r.constant_tempo=constantTempoFacts(125)],
  ['wrong resolved segment',r=>r.resolved_segment_ids[0]=nativeStableId('foreign')],['wrong route state',r=>r.route_state_ids.reverse()],
  ['wrong route count',r=>r.route_state_count++],['missing accepted request',r=>r.request_accepted--],
  ['duplicate request identity',r=>r.requests[1].request_id=r.requests[0].request_id],
  ['out-of-order request identity',r=>r.requests[0].request_id='ffffffffffffffff'],
  ['wrong request action',r=>r.requests[1].operation='stop'],['early request frame',r=>r.requests[1].submitted_frame=0],
  ['late request settlement',r=>r.requests[1].settled_frame=999999],['foreign request context',r=>r.requests[1].bank_context='0000000000000009'],
  ['duplicate phase identity',r=>{for(const key of Object.keys(r.requests[0]).filter(k=>k.startsWith('phase_')))r.requests[1][key]=r.requests[0][key];}],
  ['wrong stage track ownership',r=>r.stages[1].track_count=1],['wrong stage window',r=>r.stages[1].compare_start_frame++],
  ['foreign transition edge',r=>r.transitions[0].edge_id=nativeStableId('foreign')],['wrong overlap',r=>r.transitions[0].overlap_frames=1],
  ['missing retired group',r=>r.transitions[0].retired_groups_at_onset=0],['wrong settled window count',r=>r.transitions[0].settled_window_count=1],
  ['duplicate completion',r=>r.host_completions[1]=r.host_completions[0]],['invalid completion reason',r=>r.host_completions[0].reason='unknown'],
  ['invalid peak instances',r=>r.peak_music_instances=9],['missing completion',r=>r.host_completions.pop()],
];
for(const [label,change] of reportMutations)test(`resealed native output rejects ${label}`,()=>{
  const f=fixture({hop:true}),inspection=inspect(f);updateReport(f,change);
  assert.throws(()=>validateHandoffRender(inspection,f.output),apiError('invalid_runtime_handoff'));
});

test('declared tempo must be present and exact in render receipts',()=>{
  for(const change of [r=>delete r.constant_tempo,r=>r.constant_tempo=constantTempoFacts(128)]){
    const f=fixture({mode:'constant'}),inspection=inspect(f);updateReport(f,change);
    assert.throws(()=>validateHandoffRender(inspection,f.output),apiError('invalid_runtime_handoff'));
  }
});

test('duplicate report JSON keys fail even when output inventory has been refreshed',()=>{
  const f=fixture(),inspection=inspect(f);f.output['report.json']=Buffer.from(f.output['report.json'].toString().replace('"result":"passed"','"result":"passed","result":"passed"'));
  sealOutput(f.output);assert.throws(()=>validateHandoffRender(inspection,f.output),apiError('invalid_build_quality'));
});

test('modified PCM cannot substitute for the author preview even with a matching output hash and inventory',()=>{
  const f=fixture(),inspection=inspect(f);f.output['output.wav'][44]=1;
  updateReport(f,r=>r.output_sha256=sha256(f.output['output.wav']));
  assert.throws(()=>validateHandoffRender(inspection,f.output),apiError('invalid_runtime_handoff'));
});

test('malformed WAV headers fail even if preview, report and output inventory all bind the malformed bytes',()=>{
  for(const change of [b=>b.writeUInt16LE(1,22),b=>b.writeUInt32LE(44100,24),b=>b.writeUInt32LE(0,40),b=>b.write('JUNK',36)]){
    const f=fixture();change(f.output['output.wav']);f.handoff.preview.sha256=sha256(f.output['output.wav']);
    updateReport(f,r=>r.output_sha256=f.handoff.preview.sha256);sealArchive(f);
    assert.throws(()=>validateHandoffRender(inspect(f),f.output),apiError('invalid_runtime_handoff'));
  }
});

async function reproductionFixture(){
  const base=await fixtureDirectory('runtime-handoff'),f=fixture(),archivePath=path.join(base,'handoff.zip'),kitRoot=path.join(base,'kit');
  await mkdir(kitRoot);await writeFile(archivePath,f.archive);
  let verifications=0,pinReads=0;
  const runtimePin={sha256:f.runtimePin.sha256,get path(){pinReads++;throw Error('Unexpected native executable access in guard-only test');}};
  const input={archivePath,expectedSha256:f.expectedSha256,output:path.join(base,'output'),kitRoot,kitManifestSha256:h('1'),
    runtimePin,control:{cancelRequested:false,logBytes:0},verifyKit:async()=>{verifications++;}};
  return {base,f,input,verifications:()=>verifications,assertNoNative:()=>assert.equal(pinReads,0)};
}

test('reproduction cancellation before kit verification leaves no output or native attempt',async()=>{
  const f=await reproductionFixture();f.input.control.cancelRequested=true;
  await assert.rejects(reproduceRuntimeHandoff(f.input),apiError('cancelled'));
  assert.equal(f.verifications(),0);assert.equal(existsSync(f.input.output),false);f.assertNoNative();
});

test('reproduction cancellation during kit verification leaves no output or native attempt',async()=>{
  const f=await reproductionFixture();f.input.verifyKit=async()=>{f.input.control.cancelRequested=true;};
  await assert.rejects(reproduceRuntimeHandoff(f.input),apiError('cancelled'));
  assert.equal(existsSync(f.input.output),false);f.assertNoNative();
});

test('reproduction integrity rejection happens before output and preserves archive bytes',async()=>{
  const f=await reproductionFixture();f.input.expectedSha256=h('0');
  await assert.rejects(reproduceRuntimeHandoff(f.input),apiError('invalid_runtime_handoff'));
  assert.equal(f.verifications(),1);assert.equal(existsSync(f.input.output),false);
  assert.deepEqual(await readFile(f.input.archivePath),f.f.archive);f.assertNoNative();
});

test('reproduction refuses existing output without changing retained evidence',async()=>{
  const f=await reproductionFixture();await mkdir(f.input.output);await writeFile(path.join(f.input.output,'keep.txt'),'retained evidence');
  await assert.rejects(reproduceRuntimeHandoff(f.input),{code:'EEXIST'});
  assert.deepEqual(await readdir(f.input.output),['keep.txt']);assert.equal(await readFile(path.join(f.input.output,'keep.txt'),'utf8'),'retained evidence');f.assertNoNative();
});

test('reproduction refuses an output symlink without changing its target',async()=>{
  const f=await reproductionFixture(),target=path.join(f.base,'target');await mkdir(target);await writeFile(path.join(target,'keep.txt'),'untouched');
  await symlink(target,f.input.output);await assert.rejects(reproduceRuntimeHandoff(f.input),{code:'EEXIST'});
  assert.deepEqual(await readdir(target),['keep.txt']);assert.equal(await readFile(path.join(target,'keep.txt'),'utf8'),'untouched');f.assertNoNative();
});

test('reproduction rejects symlink archive and parent directories before native execution',async()=>{
  const f=await reproductionFixture(),alias=path.join(f.base,'alias.zip');await symlink(f.input.archivePath,alias);f.input.archivePath=alias;
  await assert.rejects(reproduceRuntimeHandoff(f.input),apiError('unsafe_path'));
  assert.equal(existsSync(f.input.output),false);f.assertNoNative();
  const g=await reproductionFixture(),parent=path.join(g.base,'parent'),link=path.join(g.base,'link');
  await mkdir(parent);await symlink(parent,link);g.input.output=path.join(link,'output');
  await assert.rejects(reproduceRuntimeHandoff(g.input),apiError('unsafe_path'));
  assert.equal(g.verifications(),0);assert.deepEqual(await readdir(parent),[]);g.assertNoNative();
});

test('reproduction requires disjoint kit, archive and output paths before any verification',async()=>{
  for(const choose of [f=>f.input.kitRoot,f=>path.join(f.input.kitRoot,'output'),f=>f.base,f=>f.input.archivePath,f=>path.join(f.input.archivePath,'output')]){
    const f=await reproductionFixture();f.input.output=choose(f);
    await assert.rejects(reproduceRuntimeHandoff(f.input),apiError('invalid_runtime_handoff'));
    assert.equal(f.verifications(),0);assert.deepEqual(await readdir(f.input.kitRoot),[]);
    assert.deepEqual(await readFile(f.input.archivePath),f.f.archive);f.assertNoNative();
  }
});

async function publicationFixture(){
  const output=await fixtureDirectory('runtime-handoff-publication');
  const receipt={schema:'bugu.sme.runtime-handoff-reproduction/v1',result:'passed',archiveSha256:h('a'),
    scope:'synthetic_publication_guard_not_native_evidence'};
  return {output,receipt,bytes:Buffer.from(JSON.stringify(receipt,null,2)+'\n'),
    candidate:path.join(output,'result.pending.json'),success:path.join(output,'success.json')};
}

test('receipt cancellation before candidate creation leaves no publication files',async()=>{
  const f=await publicationFixture(),cancelled=Object.assign(new Error('cancelled before candidate'),{code:'cancelled'});
  let checks=0;
  await assert.rejects(publishHandoffReceipt(f.output,f.receipt,()=>{checks++;throw cancelled;}),error=>error===cancelled);
  assert.equal(checks,1);assert.deepEqual(await readdir(f.output),[]);
  assert.equal(existsSync(f.candidate),false);assert.equal(existsSync(f.success),false);
});

test('receipt cancellation after candidate fsync retains candidate bytes without final publication',async()=>{
  const f=await publicationFixture(),cancelled=Object.assign(new Error('cancelled after candidate'),{code:'cancelled'});
  let checks=0;
  await assert.rejects(publishHandoffReceipt(f.output,f.receipt,()=>{
    if(++checks===2){assert.equal(existsSync(f.candidate),true);assert.equal(existsSync(f.success),false);throw cancelled;}
  }),error=>error===cancelled);
  assert.equal(checks,2);assert.deepEqual(await readdir(f.output),['result.pending.json']);
  assert.deepEqual(await readFile(f.candidate),f.bytes);assert.equal((await stat(f.candidate)).nlink,1);
  assert.equal(existsSync(f.success),false);
});

test('receipt publication never overwrites or adopts an existing candidate',async()=>{
  const f=await publicationFixture(),retained=Buffer.from('original interrupted candidate\n');
  await writeFile(f.candidate,retained);const before=await fileIdentity(f.candidate);let checks=0;
  await assert.rejects(publishHandoffReceipt(f.output,f.receipt,()=>{checks++;}),{code:'EEXIST'});
  assert.equal(checks,1);assert.deepEqual(await readFile(f.candidate),retained);
  assert.deepEqual(await fileIdentity(f.candidate),before);assert.equal(existsSync(f.success),false);
  assert.deepEqual(await readdir(f.output),['result.pending.json']);
});

test('receipt publication retains fresh candidate and never replaces an existing success',async()=>{
  const f=await publicationFixture(),retained=Buffer.from('original committed receipt\n');
  await writeFile(f.success,retained);const before=await fileIdentity(f.success);let checks=0;
  await assert.rejects(publishHandoffReceipt(f.output,f.receipt,()=>{checks++;}),{code:'EEXIST'});
  assert.equal(checks,2);assert.deepEqual(await readFile(f.success),retained);
  assert.deepEqual(await fileIdentity(f.success),before);assert.deepEqual(await readFile(f.candidate),f.bytes);
  assert.notEqual((await stat(f.candidate)).ino,(await stat(f.success)).ino);
  assert.deepEqual((await readdir(f.output)).sort(),['result.pending.json','success.json']);
});

test('receipt publication links verified candidate bytes exclusively to a distinct final path',async()=>{
  const f=await publicationFixture();let checks=0;
  await publishHandoffReceipt(f.output,f.receipt,()=>{
    checks++;assert.equal(existsSync(f.success),false);assert.equal(existsSync(f.candidate),checks===2);
  });
  assert.equal(checks,2);assert.notEqual(f.candidate,f.success);
  assert.deepEqual(await readFile(f.candidate),f.bytes);assert.deepEqual(await readFile(f.success),f.bytes);
  const candidate=await stat(f.candidate),success=await stat(f.success);
  assert.equal(candidate.dev,success.dev);assert.equal(candidate.ino,success.ino);
  assert.equal(candidate.nlink,2);assert.equal(success.nlink,2);
  assert.deepEqual((await readdir(f.output)).sort(),['result.pending.json','success.json']);
});
