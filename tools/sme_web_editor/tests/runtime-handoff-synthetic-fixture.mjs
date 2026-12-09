/** Fabricated silent bytes for recipient guard tests, never native/PCM evidence.
 * Authored identifiers use the real name-to-native mapping. No tool is executed.
 */
import {createHash} from 'node:crypto';
import {nativeStableId} from '../build_quality.ts';
import {constantTempoFacts} from '../constant_tempo.ts';
import {initialV3Plan} from '../graph_v3.ts';
import {storedZip} from '../portable_export.ts';
import {RUNTIME_BUNDLE_FILES} from '../runtime_export.ts';
import {sha256} from '../safety.ts';

export const h=c=>c.repeat(64);
export const jsonBytes=value=>Buffer.from(JSON.stringify(value)+'\n');
const id=n=>n.toString(16).padStart(16,'0');
const payload=(files,file)=>({file,bytes:files[file].length,sha256:sha256(files[file])});
const treeHash=files=>{
  const digest=createHash('sha256');
  for(const name of Object.keys(files).sort()){
    digest.update(JSON.stringify([name,'file'])+'\n');digest.update(sha256(files[name]));
  }
  return digest.digest('hex');
};

export function routeBinding(source,policy,states,edges){
  const counts=ids=>{const b=Buffer.alloc(4+ids.length*8);b.writeUInt32LE(ids.length);
    ids.forEach((value,i)=>b.writeBigUInt64LE(BigInt('0x'+value),4+i*8));return b;};
  return sha256(Buffer.concat([Buffer.from('BUGU-SME-GRAPH-PREVIEW-V1'),Buffer.from(source,'hex'),Buffer.from(policy,'hex'),counts(states),counts(edges)]));
}

export function sealOutput(out){
  const files=Object.entries(out).filter(([name])=>name!=='artifacts.json')
    .map(([name,bytes])=>({name,bytes:bytes.length,sha256:sha256(bytes)}));
  out['artifacts.json']=jsonBytes({schema:'bugu.sme.scene-project-artifacts/v3',result:'passed',
    files,listed_bytes:files.reduce((sum,f)=>sum+f.bytes,0),output_budget_bytes:8*1024*1024,self_hash_excluded:true});
  return out;
}

/** Rebuild outer custody only. Deliberate inner semantic/hash defects stay defects. */
export function sealArchive(f,changeHandoff=()=>{}){
  f.handoff.bundle={root:'bundle/',treeSha256:treeHash(f.files),
    bankSha256:sha256(f.files['bank.smebank']),manifestSha256:sha256(f.files['manifest.json'])};
  f.entries=[{path:'bundle',directory:true,data:Buffer.alloc(0)},
    ...RUNTIME_BUNDLE_FILES.map(name=>({path:'bundle/'+name,directory:false,data:f.files[name]})),
    {path:'README.txt',directory:false,data:Buffer.from('SYNTHETIC guard fixture. Not a native bank or audio proof.\n')}];
  f.handoff.inventory=f.entries.map(e=>({path:e.path,kind:e.directory?'directory':'file',bytes:e.data.length,sha256:sha256(e.data)}));
  changeHandoff(f.handoff);
  f.entries.push({path:'handoff.json',directory:false,data:jsonBytes(f.handoff)});
  f.archive=storedZip(f.entries);f.expectedSha256=sha256(f.archive);return f;
}

export function fixture({mode='ordinary',hop=false,routeMode='default'}={}){
  const tempo=mode==='constant'?constantTempoFacts(125):undefined;
  const profiles={ordinary:'bounded-directed-scene/v1',cue:'bounded-directed-cue-exit/v1',constant:'bounded-directed-constant-tempo/v1'};
  const generators={ordinary:'bugu.sme.graph-preview/v1',cue:'bugu.sme.graph-cue-preview/v1',constant:'bugu.sme.graph-constant-tempo-preview/v1'};
  const nativeProfiles={ordinary:'bounded_directed_scene_v3',cue:'bounded_directed_cue_exit_v1',constant:'bounded_directed_constant_tempo_v1'};
  const names=['one','two'],edgeName=hop?'one-to-two':'two-to-one';
  const states=names.map((name,i)=>({id:nativeStableId(name),segment_id:nativeStableId('segment-'+name),track_count:i+1}));
  const edges=[{id:nativeStableId(edgeName),from:states[hop?0:1].id,to:states[hop?1:0].id}];
  const routeNames=hop?names:[names[0]],routeStates=routeNames.map(nativeStableId),routeEdges=hop?[edges[0].id]:[];
  const onset=mode==='cue'?108000:tempo?.bar_frames??96000;
  const stop=hop?Math.floor(onset/256)*256+51200:51200;
  const actions=routeStates.map((state_id,i)=>({action_id:i+1,action:i?'state':'start',state_id,
    at_frame:i?49152:0,deadline_frame:i?49152+120064:16384}));
  actions.push({action_id:actions.length+1,action:'stop',state_id:null,at_frame:stop,deadline_frame:stop+50944});
  const files={
    'bank.smebank':Buffer.from('SYNTHETIC opaque bank; this is deliberately not native-admissible.'),
    'scene-policy.json':jsonBytes({schema:'bugu.sme.scene-author/v3',profile:profiles[mode],generator:generators[mode],default_route:'lowest-edge-id/v1',...(tempo?{bpm:tempo.bpm}:{})}),
    'scene-script.json':jsonBytes({schema:'bugu.sme.scene-graph-script/v1',actions}),
  };
  const policyHash=sha256(files['scene-policy.json']);
  const binding=routeBinding(h('a'),policyHash,routeStates,routeEdges);
  const basePlan=initialV3Plan(h('a'),policyHash,h('c'),7);
  const planHash=sha256(jsonBytes(routeMode==='custom'?{...basePlan,route:routeNames}:basePlan));
  const provenance={schema:'bugu.sme.graph-preview-provenance/v1',source_sha256:h('a'),policy_sha256:policyHash,
    generator:generators[mode],route_binding_sha256:binding,script_sha256:sha256(files['scene-script.json']),
    route_state_ids:routeStates,route_edge_ids:routeEdges,covered_edge_ids:routeEdges,graph_edge_count:edges.length,covers_all_graph_edges:hop};
  files['preview-provenance.json']=jsonBytes(provenance);
  const native={schema:'bugu.sme.scene-bundle/v3',profile:nativeProfiles[mode],quantum_frames:256,fade_frames:6000,
    ...(tempo?{constant_tempo:tempo}:{}),bank:payload(files,'bank.smebank'),policy:payload(files,'scene-policy.json'),
    script:payload(files,'scene-script.json'),preview_provenance:payload(files,'preview-provenance.json'),
    project_sha256:h('a'),content_sha256:h('8'),platform_profile_sha256:h('7'),initial_state_id:states[0].id,
    states,edges,sources:Array.from({length:16},(_,i)=>({sound_id:nativeStableId('sound-'+i),path:`media/${i}.wav`,bytes:12,sha256:sha256('source-'+i)}))};
  files['manifest.json']=jsonBytes(native);
  const wav=Buffer.alloc(44+stop*4);wav.write('RIFF');wav.writeUInt32LE(wav.length-8,4);wav.write('WAVEfmt ',8);
  wav.writeUInt32LE(16,16);wav.writeUInt16LE(1,20);wav.writeUInt16LE(2,22);wav.writeUInt32LE(48000,24);
  wav.writeUInt32LE(192000,28);wav.writeUInt16LE(4,32);wav.writeUInt16LE(16,34);wav.write('data',36);wav.writeUInt32LE(wav.length-44,40);
  const requests=actions.map((a,i)=>{
    const effective=i===1&&hop?onset:a.at_frame,settled=i===1&&hop?onset+6144:effective;
    return {request_id:id(i+1),action_id:i+1,operation:a.action,accepted_count:1,terminal:'executed',input_order:null,
      accepted_control_tick:i,submitted_frame:a.at_frame,accepted_render_frame:a.at_frame,effective_frame:effective,
      terminal_observed_frame:settled,settled_frame:settled,bank_context:id(100),asset_generation:id(101),
      phase_context:id(100),phase_transport_epoch:id(102),phase_plan_id:id(103),phase_plan_epoch:id(104),phase_id:id(i+1),phase_asset_generation:id(101)};
  });
  const stages=routeStates.map((stateId,i)=>{
    const state=states.find(s=>s.id===stateId),entry=requests[i].effective_frame;
    return {state_id:stateId,segment_id:state.segment_id,track_count:state.track_count,entry_frame:entry,
      compare_start_frame:entry+(i?6000:1024),compare_end_frame:i+1<routeStates.length?onset:stop,
      asset_generation:id(101),transport_epoch:id(102)};
  });
  const count=stages.reduce((n,s)=>n+s.track_count,0),peak=Math.max(...stages.map(s=>s.track_count));
  const report={schema:'bugu.sme.scene-project-report/v3',result:'passed',error_name:null,cleanup_error:null,
    worker_started:true,worker_joined:true,session_closed:true,provider_destroyed:true,shutdown_resources_observed:true,
    same_bank:true,same_session:true,content_metadata_observed:true,sfx_absence_observed:true,host_completion_observation_complete:true,
    shutdown_sample_leases:0,shutdown_live_instances:0,host_completion_dropped:0,provider_live:0,
    host_completion_capacity_reached:false,host_completion_loss_exhausted:false,provider_opened:16,provider_closed:16,
    provider_binds:1,provider_unbound:1,provider_read_attempts:1,cleanup_stage:'closed',...(tempo?{constant_tempo:tempo}:{}),
    bank_sha256:sha256(files['bank.smebank']),bundle_manifest_sha256:sha256(files['manifest.json']),
    content_sha256:native.content_sha256,platform_profile_sha256:native.platform_profile_sha256,
    script_sha256:sha256(files['scene-script.json']),output_sha256:sha256(wav),
    resolved_state_ids:states.map(s=>s.id),resolved_segment_ids:states.map(s=>s.segment_id),resolved_transition_ids:edges.map(e=>e.id),
    route_state_ids:routeStates,route_edge_ids:routeEdges,state_count:states.length,edge_count:edges.length,
    route_state_count:routeStates.length,route_edge_count:routeEdges.length,initial_state_id:native.initial_state_id,
    expected_action_count:actions.length,script_actions_completed:actions.length,request_accepted:actions.length,request_terminal:actions.length,
    requests,stages,transitions:hop?[{edge_id:edges[0].id,request_id:requests[1].request_id,from_state:states[0].id,to_state:states[1].id,
      source_segment:states[0].segment_id,target_segment:states[1].segment_id,onset_frame:onset,overlap_frames:6000,
      retired_groups_at_onset:1,settled_frame:requests[1].settled_frame,settled_window_count:states[1].track_count}]:[],
    rendered_frames:stop,sample_rate:48000,channels:2,overlap_frames:6000,
    host_completions:Array.from({length:count},(_,i)=>({instance:{index:i,generation:1},reason:'stopped'})),
    host_completion_count:count,peak_music_instances:peak,peak_stream_windows:peak,
    resolved_sources:native.sources.map(s=>({sound_id:s.sound_id,frames:tempo?.loop_frames??384000,channels:1,source_sha256:s.sha256}))};
  const output=sealOutput({'output.wav':wav,'report.json':jsonBytes(report),
    'script.json':Buffer.from(files['scene-script.json']),'bundle-manifest.json':Buffer.from(files['manifest.json']),
    'scene-policy.json':Buffer.from(files['scene-policy.json']),'preview-provenance.json':Buffer.from(files['preview-provenance.json'])});
  const handoff={schema:'bugu.sme.runtime-handoff/v1',scope:'saved_v3_offline_runtime_bundle_not_sdk_or_live',
    project:{sourceSha256:h('a'),policySha256:policyHash,authoritySha256:h('c'),savedRevision:7,documentRevision:7,generation:2},sessionRevision:3,
    bundle:{},route:{schema:'bugu.sme.route-audition/v1',mode:routeMode,stateIds:routeNames,edgeIds:hop?[edgeName]:[],
      sourceSha256:h('a'),policySha256:policyHash,scriptSha256:sha256(files['scene-script.json']),provenanceSha256:sha256(files['preview-provenance.json']),
      routeBindingSha256:binding,planSha256:planHash,stopAtFrame:stop},
    preview:{sha256:sha256(wav),bytes:wav.length,renderReportSha256:sha256(output['report.json']),buildReceiptSha256:h('6'),scope:'completed_offline_render_not_physical_audio'},
    tools:{projectV3:{sha256:h('d')},runtimeV3:{sha256:h('e')}},inventoryScope:'all entries except handoff.json',inventory:[]};
  return sealArchive({files,native,provenance,actions,report,output,handoff,runtimePin:{sha256:h('e')}});
}
