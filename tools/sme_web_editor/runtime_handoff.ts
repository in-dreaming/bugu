/** Explicit offline recipient workflow. Archive metadata never selects an executable.
 * Inspection binds bytes and declared metadata, not opaque native bank semantics.
 * Filesystem checks assume trusted cooperating local writers, not hostile-writer CAS.
 */
import * as fs from 'node:fs/promises';
import {linkSync} from 'node:fs';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {isDeepStrictEqual} from 'node:util';
import {absolute,assert,fields,hashString,readBounded,safeExisting,scanTree,sha256,writeFresh,within} from './safety.ts';
import {storedZip,type ZipEntry} from './portable_export.ts';
import {RUNTIME_BUNDLE_FILES,RUNTIME_EXPORT_LIMITS} from './runtime_export.ts';
import {RUNTIME_OUTPUT_FILES,validateRuntimeOutputInventory,type RuntimeOutputFiles} from './runtime_timeline.ts';
import {parseQualityJson,nativeStableId} from './build_quality.ts';
import {parseV3PolicyFacts,initialV3Plan} from './graph_v3.ts';
import {isConstantTempo,sameConstantTempo,type ConstantTempo} from './constant_tempo.ts';
import {runChild,type RunControl} from './runner.ts';
import {LIMITS,type ExecutablePin} from './contracts.ts';

function valid(ok:unknown):asserts ok {assert(ok,'invalid_runtime_handoff','Runtime handoff integrity, profile or execution evidence is invalid.');}
const integer=(v:unknown,min=0,max=Number.MAX_SAFE_INTEGER):number=>{valid(Number.isSafeInteger(v)&&Number(v)>=min&&Number(v)<=max);return Number(v);};
const stable=(v:unknown):string=>{valid(typeof v==='string'&&/^[a-f0-9]{16}$/.test(v)&&v!=='0000000000000000');return v;};
const equal=(a:unknown,b:unknown)=>isDeepStrictEqual(a,b);
// Strict JSON parser uses null-prototype objects. Normalize only after it rejects
// duplicate keys, unsafe integers, invalid UTF-8 and oversized/deep JSON.
const json=(b:Buffer):any=>JSON.parse(JSON.stringify(parseQualityJson(b)));
const treeHash=(files:Record<string,Buffer>):string=>{const d=createHash('sha256');for(const n of Object.keys(files).sort()){d.update(JSON.stringify([n,'file'])+'\n');d.update(sha256(files[n]));}return d.digest('hex');};
type BundleFiles=Record<typeof RUNTIME_BUNDLE_FILES[number],Buffer>;
const MAX_ENTRY:Readonly<Record<string,number>>=Object.freeze({'bundle/':0,'bundle/bank.smebank':16*1024*1024,'bundle/scene-policy.json':16*1024,'bundle/scene-script.json':64*1024,'bundle/preview-provenance.json':64*1024,'bundle/manifest.json':64*1024,'README.txt':64*1024,'handoff.json':64*1024});
interface State {id:string;segment_id:string;track_count:number}
interface Edge {id:string;from:string;to:string}
interface Action {action_id:number;action:string;state_id:string|null;at_frame:number;deadline_frame:number}
interface HandoffSnapshot {archive:Buffer;files:BundleFiles;manifest:any;native:any;states:State[];edges:Edge[];actions:Action[];routeStates:string[];routeEdges:string[];tempo?:ConstantTempo}
export interface HandoffInspection {schema:'bugu.sme.runtime-handoff-inspection/v1';scope:'archive_integrity_not_native_admission';archiveSha256:string;archiveBytes:number;profile:string;routeMode:string;stateIds:string[];edgeIds:string[];previewSha256:string;previewBytes:number;runtimeSha256:string;producerSha256:string}
const snapshots=new WeakMap<HandoffInspection,HandoffSnapshot>();
/** Exactly the eight canonical stored members produced by packageRuntimeBundle.
 * Reconstruction checks CRC, flags, method, versions, attributes, local/central
 * agreement, duplicate names, offsets, gaps and extras. No decompress/extract code.
 */
export function inspectRuntimeHandoff(bytes:Buffer,expectedSha256:string,runtimePin:Pick<ExecutablePin,'sha256'>):HandoffInspection {
  valid(Buffer.isBuffer(bytes)&&bytes.length>=22&&bytes.length<=RUNTIME_EXPORT_LIMITS.zipBytes);
  valid(sha256(bytes)===hashString(expectedSha256));
  const end=bytes.length-22;valid(bytes.readUInt32LE(end)===0x06054b50);
  const count=bytes.readUInt16LE(end+10),start=bytes.readUInt32LE(end+16),size=bytes.readUInt32LE(end+12);
  valid(count===8&&start+size===end);let cursor=start,total=0;const entries:ZipEntry[]=[];
  for(let i=0;i<count;i++){
    valid(cursor+46<=end&&bytes.readUInt32LE(cursor)===0x02014b50);
    const length=bytes.readUInt16LE(cursor+28),offset=bytes.readUInt32LE(cursor+42),size=bytes.readUInt32LE(cursor+24);
    valid(length>0&&length<=64&&cursor+46+length<=end&&offset+30<=start);
    const raw=bytes.subarray(cursor+46,cursor+46+length);valid(raw.every(b=>b>=32&&b<=126));const name=raw.toString('ascii');
    valid(Object.hasOwn(MAX_ENTRY,name)&&size<=MAX_ENTRY[name]);
    const dataStart=offset+30+bytes.readUInt16LE(offset+26);total+=size;valid(dataStart+size<=start&&total<=RUNTIME_EXPORT_LIMITS.zipBytes);
    entries.push({path:name.endsWith('/')?name.slice(0,-1):name,directory:name.endsWith('/'),data:Buffer.from(bytes.subarray(dataStart,dataStart+size))});cursor+=46+length;
  }
  valid(cursor===end&&storedZip(entries).equals(bytes));
  const map=new Map(entries.map(e=>[e.path,e.data]));valid(map.size===8);
  const get=(n:string)=>{const b=map.get(n);valid(b);return b;};
  const m=fields(json(get('handoff.json')),['schema','scope','project','sessionRevision','bundle','route','preview','tools','inventoryScope','inventory']) as any;
  valid(m.schema==='bugu.sme.runtime-handoff/v1'&&m.scope==='saved_v3_offline_runtime_bundle_not_sdk_or_live'&&m.inventoryScope==='all entries except handoff.json');
  valid(equal(m.inventory,entries.filter(e=>e.path!=='handoff.json').map(e=>({path:e.path,kind:e.directory?'directory':'file',bytes:e.data.length,sha256:sha256(e.data)}))));
  const p=fields(m.project,['sourceSha256','policySha256','authoritySha256','savedRevision','documentRevision','generation']);
  for(const k of ['sourceSha256','policySha256','authoritySha256'])hashString(p[k]);integer(p.savedRevision,1);valid(p.savedRevision===p.documentRevision);integer(p.generation,0,8);integer(m.sessionRevision,1);
  const pins=fields(m.tools,['projectV3','runtimeV3']);for(const name of ['projectV3','runtimeV3'])hashString(fields(pins[name],['sha256']).sha256);
  valid(m.tools.runtimeV3.sha256===hashString(runtimePin.sha256));
  const files=Object.fromEntries(RUNTIME_BUNDLE_FILES.map(n=>[n,get('bundle/'+n)])) as BundleFiles;
  const bundle=fields(m.bundle,['root','treeSha256','bankSha256','manifestSha256']);
  valid(bundle.root==='bundle/'&&bundle.treeSha256===treeHash(files)&&bundle.bankSha256===sha256(files['bank.smebank'])&&bundle.manifestSha256===sha256(files['manifest.json']));
  const preview=fields(m.preview,['sha256','bytes','renderReportSha256','buildReceiptSha256','scope']);
  valid(preview.scope==='completed_offline_render_not_physical_audio');for(const k of ['sha256','renderReportSha256','buildReceiptSha256'])hashString(preview[k]);integer(preview.bytes,44,8*1024*1024);
  const route=fields(m.route,['schema','mode','stateIds','edgeIds','sourceSha256','policySha256','scriptSha256','provenanceSha256','routeBindingSha256','planSha256','stopAtFrame']) as any;
  valid(route.schema==='bugu.sme.route-audition/v1'&&['default','custom'].includes(route.mode));
  for(const k of ['stateIds','edgeIds'])valid(Array.isArray(route[k])&&route[k].length<=9&&route[k].every((id:unknown)=>typeof id==='string'&&Buffer.byteLength(id)>0&&Buffer.byteLength(id)<=255&&!/[\x00-\x1f\x7f]/.test(id)&&Buffer.from(id).toString('utf8')===id));
  valid(route.stateIds.length>=1&&route.edgeIds.length===route.stateIds.length-1);for(const k of ['sourceSha256','policySha256','scriptSha256','provenanceSha256','routeBindingSha256','planSha256'])hashString(route[k]);
  valid(route.sourceSha256===p.sourceSha256&&route.policySha256===p.policySha256&&route.scriptSha256===sha256(files['scene-script.json'])&&route.provenanceSha256===sha256(files['preview-provenance.json'])&&p.policySha256===sha256(files['scene-policy.json']));integer(route.stopAtFrame,51200,1048575);
  const policy=parseV3PolicyFacts(files['scene-policy.json'].toString('utf8'));valid(policy.mode!=='meter');
  const n=fields(json(files['manifest.json']),['schema','profile','quantum_frames','fade_frames','bank','policy','script','preview_provenance','project_sha256','content_sha256','platform_profile_sha256','initial_state_id','states','edges','sources'],['constant_tempo']) as any;
  const tempo=n.constant_tempo as ConstantTempo|undefined;
  valid(n.schema==='bugu.sme.scene-bundle/v3'&&n.profile===(policy.mode==='constant'?'bounded_directed_constant_tempo_v1':policy.mode==='cue'?'bounded_directed_cue_exit_v1':'bounded_directed_scene_v3')&&n.quantum_frames===256&&n.fade_frames===6000&&n.project_sha256===p.sourceSha256);
  valid(policy.mode==='constant'?isConstantTempo(tempo)&&tempo.bpm===policy.bpm:tempo===undefined);hashString(n.content_sha256);hashString(n.platform_profile_sha256);
  for(const [key,file] of [['bank','bank.smebank'],['policy','scene-policy.json'],['script','scene-script.json'],['preview_provenance','preview-provenance.json']] as const){const v=fields(n[key],['file','bytes','sha256']);valid(v.file===file&&v.bytes===files[file].length&&v.sha256===sha256(files[file]));}
  valid(Array.isArray(n.states)&&n.states.length>=2&&n.states.length<=8&&Array.isArray(n.edges)&&n.edges.length>=1&&n.edges.length<=8);
  const states:State[]=n.states.map((v:unknown)=>{const s=fields(v,['id','segment_id','track_count']);return {id:stable(s.id),segment_id:stable(s.segment_id),track_count:integer(s.track_count,1,4)};});
  const stateIds=states.map(s=>s.id);valid(new Set(stateIds).size===states.length&&new Set(states.map(s=>s.segment_id)).size===states.length&&states.reduce((sum,s)=>sum+s.track_count,0)<=16&&stateIds.includes(stable(n.initial_state_id)));
  const edges:Edge[]=n.edges.map((v:unknown)=>{const e=fields(v,['id','from','to']);return {id:stable(e.id),from:stable(e.from),to:stable(e.to)};});
  valid(new Set(edges.map(e=>e.id)).size===edges.length&&new Set(edges.map(e=>e.from+e.to)).size===edges.length&&edges.every(e=>e.from!==e.to&&stateIds.includes(e.from)&&stateIds.includes(e.to)));
  const routeStates:string[]=route.stateIds.map(nativeStableId),routeEdges:string[]=route.edgeIds.map(nativeStableId);
  const binding=createHash('sha256').update('BUGU-SME-GRAPH-PREVIEW-V1').update(Buffer.from(p.sourceSha256 as string,'hex')).update(Buffer.from(p.policySha256 as string,'hex'));
  for(const ids of [routeStates,routeEdges]){const count=Buffer.alloc(4);count.writeUInt32LE(ids.length);binding.update(count);for(const id of ids){const b=Buffer.alloc(8);b.writeBigUInt64LE(BigInt('0x'+id));binding.update(b);}}
  valid(binding.digest('hex')===route.routeBindingSha256);
  const plan=initialV3Plan(p.sourceSha256 as string,p.policySha256 as string,p.authoritySha256 as string,p.savedRevision as number);valid(route.planSha256===sha256(JSON.stringify(route.mode==='custom'?{...plan,route:route.stateIds}:plan)+'\n'));
  if(route.mode==='default'){const expectedStates=[n.initial_state_id],expectedEdges:string[]=[];while(expectedEdges.length<8){const next=edges.filter(e=>e.from===expectedStates.at(-1)).sort((a,b)=>a.id<b.id?-1:1)[0];if(!next)break;expectedEdges.push(next.id);expectedStates.push(next.to);}valid(equal(routeStates,expectedStates)&&equal(routeEdges,expectedEdges));}
  valid(routeStates[0]===n.initial_state_id&&routeStates.every(s=>stateIds.includes(s))&&routeEdges.every((id,i)=>edges.some(e=>e.id===id&&e.from===routeStates[i]&&e.to===routeStates[i+1])));
  const provenance=fields(json(files['preview-provenance.json']),['schema','source_sha256','policy_sha256','generator','route_binding_sha256','script_sha256','route_state_ids','route_edge_ids','covered_edge_ids','graph_edge_count','covers_all_graph_edges']);
  const covered=[...new Set(routeEdges)].sort();valid(provenance.schema==='bugu.sme.graph-preview-provenance/v1'&&provenance.generator===(policy.mode==='constant'?'bugu.sme.graph-constant-tempo-preview/v1':policy.mode==='cue'?'bugu.sme.graph-cue-preview/v1':'bugu.sme.graph-preview/v1')&&provenance.source_sha256===p.sourceSha256&&provenance.policy_sha256===p.policySha256&&provenance.script_sha256===route.scriptSha256&&provenance.route_binding_sha256===route.routeBindingSha256&&equal(provenance.route_state_ids,routeStates)&&equal(provenance.route_edge_ids,routeEdges)&&equal(provenance.covered_edge_ids,covered)&&provenance.graph_edge_count===edges.length&&provenance.covers_all_graph_edges===(covered.length===edges.length));
  valid(Array.isArray(n.sources)&&n.sources.length===16);const sourceIds=new Set(),sourcePaths=new Set();for(const v of n.sources){const s=fields(v,['sound_id','path','bytes','sha256']);valid(!sourceIds.has(stable(s.sound_id)));sourceIds.add(s.sound_id);valid(typeof s.path==='string'&&s.path.length<=240&&!s.path.startsWith('/')&&!/[\\\x00-\x1f\x7f]/.test(s.path)&&s.path.split('/').every(x=>x&&x!=='.'&&x!=='..')&&!sourcePaths.has(s.path));sourcePaths.add(s.path);integer(s.bytes,1,16*1024*1024);hashString(s.sha256);}
  const script=fields(json(files['scene-script.json']),['schema','actions']) as any;valid(script.schema==='bugu.sme.scene-graph-script/v1'&&Array.isArray(script.actions)&&script.actions.length===routeStates.length+1);
  const actions:Action[]=script.actions.map((v:unknown,i:number)=>{const a=fields(v,['action_id','action','state_id','at_frame','deadline_frame']) as unknown as Action;const last=i===routeStates.length;valid(a.action_id===i+1&&a.action===(i===0?'start':last?'stop':'state')&&a.state_id===(last?null:routeStates[i]));integer(a.at_frame,0,1048575);integer(a.deadline_frame,a.at_frame,1048575);valid(a.at_frame%256===0&&a.deadline_frame===a.at_frame+(i===0?16384:last?50944:120064));if(i===0)valid(a.at_frame===0);return a;});
  if(policy.mode!=='cue'){const exit=tempo?.bar_frames??96000;for(const [i,a] of actions.entries()){const expected=i===0?0:i===routeStates.length?Math.floor((routeStates.length-1)*exit/256)*256+51200:49152+Math.floor((i-1)*exit/256)*256;valid(a.at_frame===expected);}}
  valid(actions.at(-1)!.at_frame===route.stopAtFrame&&actions.every((a,i)=>!i||a.at_frame>actions[i-1].at_frame));
  // Read-only metadata admission deliberately does not claim to decode bank or
  // independently derive Cue exit times. The pinned native consumer does that.
  const result:HandoffInspection={schema:'bugu.sme.runtime-handoff-inspection/v1',scope:'archive_integrity_not_native_admission',archiveSha256:expectedSha256,archiveBytes:bytes.length,profile:n.profile,routeMode:route.mode,stateIds:[...route.stateIds],edgeIds:[...route.edgeIds],previewSha256:preview.sha256 as string,previewBytes:Number(preview.bytes),runtimeSha256:runtimePin.sha256,producerSha256:m.tools.projectV3.sha256};
  snapshots.set(result,{archive:Buffer.from(bytes),files,manifest:m,native:n,states,edges,actions,routeStates,routeEdges,tempo});return result;
}

/** No editable source exists at this boundary: validate actual native ownership,
 * graph/route/actions and exact preview output, not a fabricated source DraftV3.
 */
export function validateHandoffRender(inspection:HandoffInspection,out:RuntimeOutputFiles):void {
  const s=snapshots.get(inspection);valid(s);validateRuntimeOutputInventory(out,s.files);
  const r=json(out['report.json']),wav=out['output.wav'],n=s.native;
  valid(r.schema==='bugu.sme.scene-project-report/v3'&&r.result==='passed'&&r.error_name===null&&r.cleanup_error===null&&r.cleanup_stage==='closed');
  for(const k of ['worker_started','worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','same_bank','same_session','content_metadata_observed','sfx_absence_observed','host_completion_observation_complete'])valid(r[k]===true);
  for(const k of ['shutdown_sample_leases','shutdown_live_instances','host_completion_dropped','provider_live'])valid(r[k]===0);
  valid(r.host_completion_capacity_reached===false&&r.host_completion_loss_exhausted===false&&r.provider_opened===16&&r.provider_closed===16&&r.provider_binds===1&&r.provider_unbound===1);integer(r.provider_read_attempts,1);
  valid((r.held_loop_boundary===undefined||r.held_loop_boundary===false)&&(r.loop_boundary_frame===undefined||r.loop_boundary_frame===null)&&(r.loop_post_boundary_frames===undefined||r.loop_post_boundary_frames===0));
  valid(s.tempo?sameConstantTempo(r.constant_tempo,s.tempo):r.constant_tempo===undefined||r.constant_tempo===null);
  const receiptHash=(v:unknown)=>hashString(Array.isArray(v)&&v.length===64&&v.every(x=>Number.isInteger(x)&&x>=0&&x<128)?String.fromCharCode(...v):v);
  for(const [key,expected] of [['bank_sha256',sha256(s.files['bank.smebank'])],['bundle_manifest_sha256',sha256(s.files['manifest.json'])],['content_sha256',n.content_sha256],['platform_profile_sha256',n.platform_profile_sha256],['script_sha256',sha256(s.files['scene-script.json'])],['output_sha256',sha256(wav)]])valid(receiptHash(r[key])===expected);
  valid(wav.length===s.manifest.preview.bytes&&sha256(wav)===s.manifest.preview.sha256);
  valid(wav.length>=44&&wav.subarray(0,4).toString()==='RIFF'&&wav.readUInt32LE(4)===wav.length-8&&wav.subarray(8,16).toString()==='WAVEfmt '&&wav.readUInt32LE(16)===16&&wav.readUInt16LE(20)===1&&wav.readUInt16LE(22)===2&&wav.readUInt32LE(24)===48000&&wav.readUInt32LE(28)===192000&&wav.readUInt16LE(32)===4&&wav.readUInt16LE(34)===16&&wav.subarray(36,40).toString()==='data'&&wav.readUInt32LE(40)===wav.length-44);
  const frames=(wav.length-44)/4;integer(frames,51200,1048576);valid(frames%256===0&&r.rendered_frames===frames&&r.sample_rate===48000&&r.channels===2&&r.overlap_frames===6000);
  for(const [key,ids] of [['resolved_state_ids',s.states.map(x=>x.id)],['resolved_segment_ids',s.states.map(x=>x.segment_id)],['resolved_transition_ids',s.edges.map(x=>x.id)],['route_state_ids',s.routeStates],['route_edge_ids',s.routeEdges]])valid(equal(r[key as string],ids));
  valid(r.state_count===s.states.length&&r.edge_count===s.edges.length&&r.route_state_count===s.routeStates.length&&r.route_edge_count===s.routeEdges.length&&r.initial_state_id===n.initial_state_id);
  for(const k of ['expected_action_count','script_actions_completed','request_accepted','request_terminal'])valid(r[k]===s.actions.length);
  valid(Array.isArray(r.requests)&&r.requests.length===s.actions.length&&Array.isArray(r.stages)&&r.stages.length===s.routeStates.length&&Array.isArray(r.transitions)&&r.transitions.length===s.routeEdges.length);
  const ids=new Set(),phases=new Set();let previous=0n,settledBefore=0;const context=stable(r.requests[0].bank_context),generation=stable(r.requests[0].asset_generation);
  for(const [i,q] of r.requests.entries()){
    const a=s.actions[i],id=stable(q.request_id);valid(!ids.has(id)&&BigInt('0x'+id)>previous);ids.add(id);previous=BigInt('0x'+id);
    valid(q.action_id===a.action_id&&q.operation===a.action&&q.accepted_count===1&&q.terminal==='executed'&&q.input_order===null);integer(q.accepted_control_tick);
    let prior=Math.max(a.at_frame,settledBefore);for(const key of ['submitted_frame','accepted_render_frame','effective_frame','terminal_observed_frame','settled_frame'])prior=integer(q[key],prior,Math.min(a.deadline_frame,frames));settledBefore=prior;
    const phase=['phase_context','phase_transport_epoch','phase_plan_id','phase_plan_epoch','phase_id','phase_asset_generation'].map(k=>stable(q[k]));valid(!phases.has(JSON.stringify(phase))&&phase[0]===context&&phase[5]===generation&&q.bank_context===context&&q.asset_generation===generation);phases.add(JSON.stringify(phase));
  }
  const stateAt=(id:string)=>s.states.find(x=>x.id===id)!;
  for(const [i,stage] of r.stages.entries()){
    const state=stateAt(s.routeStates[i]),end=i+1<r.stages.length?r.stages[i+1].entry_frame:r.requests.at(-1).submitted_frame;
    valid(stage.state_id===state.id&&stage.segment_id===state.segment_id&&stage.track_count===state.track_count&&stage.entry_frame===r.requests[i].effective_frame&&stage.compare_start_frame===stage.entry_frame+(i===0?1024:6000)&&stage.compare_end_frame===end&&stage.asset_generation===generation&&stage.transport_epoch===r.requests[i].phase_transport_epoch&&stage.transport_epoch===r.stages[0].transport_epoch);integer(stage.compare_start_frame,0,frames);integer(end,stage.compare_start_frame,frames);
  }
  for(const [i,t] of r.transitions.entries()){
    const from=stateAt(s.routeStates[i]),to=stateAt(s.routeStates[i+1]);valid(t.edge_id===s.routeEdges[i]&&t.request_id===r.requests[i+1].request_id&&t.from_state===from.id&&t.to_state===to.id&&t.source_segment===from.segment_id&&t.target_segment===to.segment_id&&t.onset_frame===r.stages[i+1].entry_frame&&t.overlap_frames===6000&&t.settled_window_count===to.track_count&&t.settled_frame===r.requests[i+1].settled_frame);if(n.profile!=='bounded_directed_cue_exit_v1')valid((t.onset_frame-r.stages[i].entry_frame)%(s.tempo?.loop_frames??384000)===(s.tempo?.bar_frames??96000));integer(t.retired_groups_at_onset,1);integer(t.settled_frame,t.onset_frame+6000,Math.min(t.onset_frame+6000+8192+255,frames));
  }
  const count=s.routeStates.reduce((sum,id)=>sum+stateAt(id).track_count,0),minimum=Math.max(...s.routeStates.map(id=>stateAt(id).track_count));
  valid(Array.isArray(r.host_completions)&&r.host_completions.length===count&&r.host_completion_count===count);integer(r.peak_music_instances,minimum,8);integer(r.peak_stream_windows,minimum,8);
  const completions=new Set();for(const c of r.host_completions){integer(c.instance?.index);integer(c.instance?.generation,1);const id=c.instance.index+':'+c.instance.generation;valid(!completions.has(id)&&['finished','stopped'].includes(c.reason));completions.add(id);}
  valid(Array.isArray(r.resolved_sources)&&r.resolved_sources.length===16);const sources=new Set();for(const src of r.resolved_sources){const expected=n.sources.find((v:any)=>v.sound_id===src.sound_id);valid(expected&&!sources.has(src.sound_id)&&src.frames===(s.tempo?.loop_frames??384000)&&src.channels===1&&receiptHash(src.source_sha256)===expected.sha256);sources.add(src.sound_id);}
}

/** Receipt publication only; callers must finish validation before invoking it.
 * Candidate creation/fsync may be interrupted; final-name publication is exclusive.
 */
export async function publishHandoffReceipt(output:string,receipt:Record<string,unknown>,check:()=>void):Promise<void> {
  check();await writeFresh(path.join(output,'result.pending.json'),JSON.stringify(receipt,null,2)+'\n');
  // No await between cancellation check and atomic no-replace commit. Retain the
  // candidate as evidence; existing final output is never overwritten.
  check();linkSync(path.join(output,'result.pending.json'),path.join(output,'success.json'));
}

/** Invoked only with a locally verified kit-owned pin and immutable kit identity.
 * A render request never retries, adopts output, or deletes partial evidence.
 */
export async function reproduceRuntimeHandoff(input:{archivePath:string;expectedSha256:string;output:string;kitRoot:string;kitManifestSha256:string;runtimePin:ExecutablePin;verifyKit:()=>Promise<void>;control:RunControl}):Promise<Record<string,unknown>> {
  const {control}=input,check=()=>assert(!control.cancelRequested,'cancelled','Handoff reproduction cancelled; preserve partial output.');
  const archive=absolute(input.archivePath),output=absolute(input.output),kit=absolute(input.kitRoot);
  valid(!within(kit,output)&&!within(output,kit)&&!within(output,archive)&&!within(archive,output));
  await safeExisting(path.dirname(output),'directory');check();await input.verifyKit();check();
  const inspection=inspectRuntimeHandoff(await readBounded(archive,RUNTIME_EXPORT_LIMITS.zipBytes),input.expectedSha256,input.runtimePin),s=snapshots.get(inspection)!;
  check();await fs.mkdir(output,{mode:0o700});
  const request={schema:'bugu.sme.runtime-handoff-request/v1',archiveSha256:inspection.archiveSha256,archiveBytes:inspection.archiveBytes,kitManifestSha256:hashString(input.kitManifestSha256),runtimeSha256:input.runtimePin.sha256,scope:'explicit_offline_reproduction_not_device_or_sdk'};
  await writeFresh(path.join(output,'request.json'),JSON.stringify(request,null,2)+'\n');
  try {
    check();await writeFresh(path.join(output,'input.zip'),s.archive);const bundle=path.join(output,'bundle');await fs.mkdir(bundle,{mode:0o700});
    for(const name of RUNTIME_BUNDLE_FILES){check();await writeFresh(path.join(bundle,name),s.files[name]);}
    const verifyInputs=async()=>{check();valid(sha256(await readBounded(archive,RUNTIME_EXPORT_LIMITS.zipBytes))===inspection.archiveSha256&&sha256(await readBounded(path.join(output,'input.zip'),RUNTIME_EXPORT_LIMITS.zipBytes))===inspection.archiveSha256&&(await scanTree(bundle,RUNTIME_EXPORT_LIMITS.bundleBytes)).hash===s.manifest.bundle.treeSha256);check();};
    await verifyInputs();await input.verifyKit();check();
    await runChild(input.runtimePin,['--bundle',bundle,'--output-dir',path.join(output,'render')],output,'runtime',LIMITS.runtimeTimeoutMs,control,output);check();
    const render=path.join(output,'render');valid(equal((await fs.readdir(render)).sort(),[...RUNTIME_OUTPUT_FILES].sort()));
    const seal=await scanTree(render,8*1024*1024),files={} as RuntimeOutputFiles;
    for(const name of RUNTIME_OUTPUT_FILES){check();files[name]=await readBounded(path.join(render,name),name==='output.wav'?8*1024*1024:name==='report.json'?1024*1024:64*1024);}
    validateHandoffRender(inspection,files);await verifyInputs();await input.verifyKit();check();valid((await scanTree(render,8*1024*1024)).hash===seal.hash);
    const receipt={...request,schema:'bugu.sme.runtime-handoff-reproduction/v1',result:'passed',scope:'exact_offline_wav_and_native_cleanup_not_independent_pcm_or_device',outputTreeSha256:seal.hash,wav:{path:'render/output.wav',sha256:sha256(files['output.wav']),bytes:files['output.wav'].length},reportSha256:sha256(files['report.json']),routeMode:s.manifest.route.mode,stateIds:s.manifest.route.stateIds,edgeIds:s.manifest.route.edgeIds,processGroupClosed:true,nativeCleanupObserved:true};
    // Separate final receipt: an interrupted/failed request has no passed status.
    await publishHandoffReceipt(output,receipt,check);return receipt;
  } catch(error) {
    const code=(error as {code?:unknown}).code;
    await writeFresh(path.join(output,'failure.json'),JSON.stringify({schema:'bugu.sme.runtime-handoff-failure/v1',archiveSha256:inspection.archiveSha256,result:control.custodyUnknown?'custody_unknown':control.cancelRequested?'cancelled':'failed',code:typeof code==='string'&&/^[a-z0-9_]{1,64}$/.test(code)?code:'handoff_failed',partialOutputRetained:true},null,2)+'\n');throw error;
  }
}
