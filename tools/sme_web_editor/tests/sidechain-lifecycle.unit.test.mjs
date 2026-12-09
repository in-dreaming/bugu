/** Synthetic wire checks only; actual DSP/PCM qualification runs separately. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile,readdir,realpath} from 'node:fs/promises';
import path from 'node:path';
import {startServer} from '../server.ts';
import {sha256} from '../safety.ts';
import {fixtureDirectory} from './test-helpers.mjs';
import {DSP_HASH,SIDECHAIN_OUTER_FILES,SIDECHAIN_RENDER_FILES,validateSidechainLifecycle,validateSidechainArtifacts} from '../sidechain_bundle.ts';

const hex = n => n.toString(16).padStart(16,'0');
function fixture(kind='render_shutdown') {
  const phase={effective_frame:128,outcome:'executed',phase_context:hex(1),phase_transport_epoch:hex(2),phase_asset_generation:hex(3),phase_plan_id:hex(4),phase_plan_epoch:hex(1),phase_id:hex(1)};
  const installed={installed:true,install_phase:phase,retire_phase:null,retirement_frame:null,retirement_kind:null,failure:null,reserved_bytes:90000,graphs:1,routes:1,batches:0,graph_dsp_charged_bytes:1024,graph_allocation_bytes:8192,bus_metadata_bytes:4096};
  const retired={...installed,install_phase:{...phase},installed:false,retire_phase:kind==='scheduled'?{...phase,effective_frame:1536,phase_plan_id:hex(9)}:null,retirement_frame:1536,retirement_kind:kind,reserved_bytes:0,graphs:0,routes:0,batches:0,graph_dsp_charged_bytes:0,graph_allocation_bytes:0,bus_metadata_bytes:0};
  const config={schema:'bugu.sme.fixed-sidechain-author/v1',profile:'v3_stinger_fixed_bus_sidechain_v1',music_gain_db:-12,sidechain_enabled:true};
  const facts={sidechainHash:'a'.repeat(64),config};
  const value={definition_sha256:facts.sidechainHash,dsp_contract_version:1,dsp_contract_sha256:DSP_HASH,music_gain_db:-12,sidechain_enabled:true,installed,retired,pending_plans_at_close:0,overlay_slot_at_close:false,pcm_qualified:false};
  const scene={requests:[{bank_context:hex(1),phase_transport_epoch:hex(2),phase_asset_generation:hex(3)},{submitted_frame:1024}],stages:[{entry_frame:256}],rendered_frames:2048};
  return structuredClone({facts,value,scene});
}
test('fixed sidechain accepts separately observed scheduled and Render shutdown retirements without claiming PCM proof',()=>{
  for(const kind of ['scheduled','render_shutdown']) {
    const {facts,value,scene}=fixture(kind),result=validateSidechainLifecycle(value,scene,facts);
    assert.equal(result.retirementKind,kind);assert.equal(result.resourcesReleased,true);assert.equal(result.musicGainDb,-12);assert.equal(result.retiredFrame,1536);
    assert.equal(value.pcm_qualified,false);
  }
});
test('fixed sidechain rejects stale identity, wrong DSP controls and retained resources',()=>{
  const mutations=[v=>v.definition_sha256='b'.repeat(64),v=>v.dsp_contract_version=2,v=>v.dsp_contract_sha256='b'.repeat(64),v=>v.music_gain_db=-6,v=>v.sidechain_enabled=false,v=>v.pcm_qualified=true,v=>v.pending_plans_at_close=1,v=>v.overlay_slot_at_close=true,v=>v.installed.installed=false,v=>v.installed.graphs=0,v=>v.installed.routes=0,v=>v.installed.batches=1,v=>v.installed.failure='OutOfMemory',v=>v.installed.reserved_bytes=1,v=>v.installed.graph_allocation_bytes=0,v=>v.installed.graph_dsp_charged_bytes=0,v=>v.retired.installed=true,v=>v.retired.graphs=1,v=>v.retired.routes=1,v=>v.retired.reserved_bytes=1,v=>v.retired.graph_dsp_charged_bytes=1,v=>v.retired.graph_allocation_bytes=1,v=>v.retired.bus_metadata_bytes=1,v=>v.extra=true];
  for(const mutate of mutations) {const {facts,value,scene}=fixture();mutate(value);assert.throws(()=>validateSidechainLifecycle(value,scene,facts),String(mutate));}
});
test('fixed sidechain requires real phase identities, ordering and honest retirement kinds',()=>{
  const mutations=[v=>v.installed.install_phase.outcome='cancelled',v=>v.installed.install_phase.effective_frame=256,v=>v.installed.install_phase.phase_context=9,v=>v.installed.install_phase.phase_transport_epoch=9,v=>v.installed.install_phase.phase_asset_generation=9,v=>v.installed.install_phase.phase_id=0,v=>v.installed.install_phase.effective_frame=0.5,v=>v.retired.retirement_frame=1000,v=>v.retired.retirement_frame=4096,v=>v.retired.retire_phase=v.installed.install_phase,v=>v.retired.retirement_kind='invented',v=>v.retired.install_phase.phase_plan_id=hex(8)];
  for(const mutate of mutations) {const {facts,value,scene}=fixture();mutate(value);assert.throws(()=>validateSidechainLifecycle(value,scene,facts),String(mutate));}
  for(const mutate of [v=>v.retired.retire_phase=null,v=>v.retired.retire_phase.effective_frame=1500,v=>v.retired.retire_phase.outcome='cancelled']) {const {facts,value,scene}=fixture('scheduled');mutate(value);assert.throws(()=>validateSidechainLifecycle(value,scene,facts));}
});
function artifacts() {
  const files=Object.fromEntries(SIDECHAIN_RENDER_FILES.filter(n=>n!=='artifacts.json').map(n=>[n,Buffer.from(n)]));
  const outer=Object.fromEntries(SIDECHAIN_OUTER_FILES.map(n=>[n,Buffer.from(files[n])]));
  const scene=Object.fromEntries([['scene-script.json','script.json'],['scene-policy.json','scene-policy.json'],['preview-provenance.json','preview-provenance.json'],['manifest.json','bundle-manifest.json']].map(([n,copy])=>[n,Buffer.from(files[copy])]));
  const entries=Object.entries(files).map(([name,b])=>({name,bytes:b.length,sha256:sha256(b)}));
  const receipt={schema:'bugu.sme.scene-sidechain-artifacts/v1',result:'passed',files:entries,listed_bytes:entries.reduce((sum,e)=>sum+e.bytes,0),output_budget_bytes:8*1024*1024,self_hash_excluded:true};
  files['artifacts.json']=Buffer.from(JSON.stringify(receipt));return {files,outer,scene,receipt};
}
test('sidechain artifacts bind all eleven actual payloads, including the fixed sidechain definition',()=>{
  const {files,outer,scene}=artifacts();assert.doesNotThrow(()=>validateSidechainArtifacts(files,outer,scene));
  for(const name of SIDECHAIN_RENDER_FILES.filter(n=>n!=='artifacts.json')) {const f=artifacts();f.files[name]=Buffer.from('changed');assert.throws(()=>validateSidechainArtifacts(f.files,f.outer,f.scene),name);}
  for(const mutate of [f=>delete f.files['sidechain.json'],f=>f.files['extra.bin']=Buffer.from('x'),f=>f.receipt.schema='bugu.sme.scene-stinger-artifacts/v1',f=>f.receipt.files.push(f.receipt.files[0]),f=>f.receipt.listed_bytes++,f=>f.receipt.self_hash_excluded=false,f=>f.receipt.output_budget_bytes=1]) {const f=artifacts();mutate(f);f.files['artifacts.json']=Buffer.from(JSON.stringify(f.receipt));assert.throws(()=>validateSidechainArtifacts(f.files,f.outer,f.scene));}
});
test('sidechain bootstrap capability requires its own verified publisher/runtime pair plus project owner',async()=>{
  const executable=await realpath(process.execPath),pin={path:executable,sha256:sha256(await readFile(executable))};
  for(const [extra,expected] of [[{projectV3:pin,sidechainPublisherV1:pin,sidechainRuntimeV1:pin},true],[{projectV3:pin,stingerPublisherV1:pin,stingerRuntimeV1:pin},false],[{projectV3:pin,sidechainPublisherV1:pin},false],[{sidechainPublisherV1:pin,sidechainRuntimeV1:pin},false]]) {
    const root=await fixtureDirectory('sidechain-bootstrap'),server=await startServer({workRoot:path.join(root,'work'),executables:{author:pin,preview:pin,runtime:pin,...extra},projects:[]});
    try {const response=await fetch(server.origin+'/api/bootstrap',{headers:{'X-Bugu-Token':server.token}});assert.equal(response.status,200);assert.equal((await response.json()).capabilities.fixedSidechainBuildV1,expected);assert.deepEqual(await readdir(path.join(root,'work','operations')),[]);}finally{await server.close();}
  }
});

test('captured real native lifecycle uses exact hexadecimal identities and scheduled retirement',async()=>{
  const data=JSON.parse(await readFile(new URL('./fixtures/sidechain-lifecycle-native-v1.json',import.meta.url),'utf8'));
  const result=validateSidechainLifecycle(data.value,data.scene,data.facts);
  assert.equal(result.resourcesReleased,true);assert.equal(result.retirementKind,'scheduled');
  assert.equal(result.installedFrame,128);assert.equal(result.retiredFrame,819840);
  const changed=structuredClone(data);changed.value.installed.install_phase.phase_context=1;
  assert.throws(()=>validateSidechainLifecycle(changed.value,changed.scene,changed.facts));
});
test('phase ownership retains all 64 identity bits without JavaScript number coercion',()=>{
  const data=fixture('scheduled'),owner='fffffffffffffffe';
  for(const phase of [data.value.installed.install_phase,data.value.retired.install_phase,data.value.retired.retire_phase])phase.phase_context=owner;
  data.scene.requests[0].bank_context=owner;
  assert.doesNotThrow(()=>validateSidechainLifecycle(data.value,data.scene,data.facts));
  data.value.retired.install_phase.phase_context='ffffffffffffffff';
  assert.throws(()=>validateSidechainLifecycle(data.value,data.scene,data.facts));
});
