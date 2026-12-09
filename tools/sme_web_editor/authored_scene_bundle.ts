/** Saved authored-scene receipts and byte custody. This is NOT a PCM oracle. */
import type {Artifact,DraftV3} from './contracts.ts';
import {assert,fields,record,sha256} from './safety.ts';
import {manifestJson} from './stem_upload.ts';
import {authoredWitnessJson} from './authored_witness.ts';
import {graphMusicId} from './graph_edge_live.ts';
import {receiptHash,exactInventory} from './stinger_bundle.ts';
import {supportsAuthoredTimingEdit} from './graph_v3.ts';
export const AUTHORED_FILES=['manifest.json','project.toml','authored-policy.json','bank.smebank','timing.json','scene-script.json','source-provenance.json'];
const json=(b:Buffer)=>record(manifestJson(b));
const requireFact=(v:unknown)=>assert(v,'authored_artifact_mismatch','Authored scene evidence differs from the saved project or actual execution.',422);
export function authoredBundleFiles(d:DraftV3):string[]{return [...AUTHORED_FILES,...(d.stinger_overlay?['overlay.json','overlay.wav']:[]),...(d.fixed_sidechain?['sidechain.json']:[])];}
export function authoredRenderFiles(d:DraftV3):string[]{return ['output.wav','report.json','artifacts.json','timing-witness.json',...authoredBundleFiles(d).filter(n=>n!=='bank.smebank').map(n=>n==='manifest.json'?'bundle-manifest.json':n)];}
export function validateAuthoredBundle(summary:Record<string,unknown>,d:DraftV3,f:Record<string,Buffer>,project:Buffer,policy:Buffer,audio?:Buffer):NonNullable<Artifact['authoredTiming']>{
 requireFact(supportsAuthoredTimingEdit(d)&&!d.dirty&&d.authored_timing);
 exactInventory(Object.keys(f),authoredBundleFiles(d));
 requireFact(f['project.toml'].equals(project)&&sha256(project)===d.draft_sha256&&f['authored-policy.json'].equals(policy)&&sha256(policy)===d.policy_sha256);
 const m=fields(json(f['manifest.json']),['schema','profile','project','policy','bank','timing','script','provenance','overlay','audio','sidechain','runtime_qualified']);
 requireFact(m.schema==='bugu.sme.authored-scene-bundle/v1'&&m.profile==='bounded_authored_scene_v1'&&m.runtime_qualified===false);
 for(const [k,n] of [['project','project.toml'],['policy','authored-policy.json'],['bank','bank.smebank'],['timing','timing.json'],['script','scene-script.json'],['provenance','source-provenance.json'],['overlay','overlay.json'],['audio','overlay.wav'],['sidechain','sidechain.json']]){
  if(!f[n]){requireFact(m[k]===null);continue;}const p=fields(m[k],['file','bytes','sha256']);requireFact(p.file===n&&p.bytes===f[n].length&&receiptHash(p.sha256)===sha256(f[n]));
 }
 if(d.stinger_overlay)requireFact(f['overlay.json'].equals(Buffer.from(d.stinger_overlay.definition))&&audio&&f['overlay.wav'].equals(audio));
 if(d.fixed_sidechain)requireFact(f['sidechain.json'].equals(Buffer.from(d.fixed_sidechain.definition)));
 const t=json(f['timing.json']),p=json(f['source-provenance.json']),dt=d.authored_timing!;
 requireFact(t.schema==='bugu.sme.authored-timing-projection/v1'&&receiptHash(t.source_sha256)===d.draft_sha256&&receiptHash(t.bank_sha256)===sha256(f['bank.smebank'])&&t.sample_rate_hz===48000&&t.ppq===960&&t.meter_numerator===4&&t.meter_denominator===4&&t.loop_ticks===dt.loop_end_tick&&t.loop_frames===dt.loop_frames);
 requireFact(t.tempo_id===graphMusicId(dt.tempo_id)&&Array.isArray(t.cues));
 const exits=(t.cues as unknown[]).map(record).filter(c=>c.kind==='exit');requireFact(exits.length===dt.exit_cues.length&&new Set(exits.map(c=>c.id)).size===exits.length);
 for(const e of dt.exit_cues){const c=exits.find(c=>c.id===graphMusicId(e.id));requireFact(c&&c.segment_id===graphMusicId(e.segment)&&c.tick===e.tick&&c.frame===e.frame&&Number(c.tail_frames)>=6000);}
 requireFact(Array.isArray(t.regions)&&t.regions.length===dt.regions.length);
 for(let i=0;i<dt.regions.length;i++){const a=record((t.regions as unknown[])[i]),b=dt.regions[i];for(const k of ['start_tick','end_tick','milli_bpm','start_frame','end_frame'] as const)requireFact(a[k]===b[k]);}
 requireFact(p.schema==='bugu.sme.authored-source-provenance/v1'&&receiptHash(p.project_sha256)===d.draft_sha256&&receiptHash(p.policy_sha256)===d.policy_sha256&&Array.isArray(p.sources)&&p.sources.length===16&&sha256(f['source-provenance.json'])===d.provenance_sha256&&sha256(f['scene-script.json'])===d.script_sha256);
 fields(summary,['schema','manifest_sha256','bank_sha256','timing_sha256','runtime_qualified','scope']);
 requireFact(summary.schema==='bugu.sme.authored-scene-author-result/v1'&&summary.scope==='compiled_bundle_integrity_not_runtime_admission'&&summary.runtime_qualified===false&&receiptHash(summary.manifest_sha256)===sha256(f['manifest.json'])&&receiptHash(summary.bank_sha256)===sha256(f['bank.smebank'])&&receiptHash(summary.timing_sha256)===sha256(f['timing.json']));
 return {schema:'bugu.sme.authored-scene-artifact/v1',projectSha256:d.draft_sha256,policySha256:d.policy_sha256,bankSha256:sha256(f['bank.smebank']),timingSha256:sha256(f['timing.json']),sourceProvenanceSha256:sha256(f['source-provenance.json']),loopFrames:dt.loop_frames,regionCount:dt.regions.length,overlaySha256:d.stinger_overlay?sha256(f['overlay.json']):null,audioSha256:d.stinger_overlay?sha256(f['overlay.wav']):null,sidechainSha256:d.fixed_sidechain?sha256(f['sidechain.json']):null};
}
export function validateAuthoredRender(d:DraftV3,b:Record<string,Buffer>,f:Record<string,Buffer>):void{
 exactInventory(Object.keys(f),authoredRenderFiles(d));
 for(const n of authoredBundleFiles(d).filter(n=>n!=='bank.smebank'))requireFact(f[n==='manifest.json'?'bundle-manifest.json':n].equals(b[n]));
 const a=fields(json(f['artifacts.json']),['schema','result','files','listed_bytes','output_budget_bytes','self_hash_excluded']);
 requireFact(a.schema==='bugu.sme.authored-scene-artifacts/v1'&&a.result==='passed'&&a.self_hash_excluded===true&&a.output_budget_bytes===8*1024*1024&&Array.isArray(a.files)&&a.files.length===Object.keys(f).length-1);
 let total=0;const seen=new Set<string>();for(const v of a.files as unknown[]){const p=fields(v,['name','bytes','sha256']);requireFact(typeof p.name==='string'&&p.name!=='artifacts.json'&&Object.hasOwn(f,p.name)&&!seen.has(p.name));const n=p.name as string;requireFact(p.bytes===f[n].length&&receiptHash(p.sha256)===sha256(f[n]));seen.add(n);total+=f[n].length;}
 requireFact(total===a.listed_bytes&&total+f['artifacts.json'].length<=8*1024*1024);
 const witness=authoredWitnessJson(f['timing-witness.json']),timing=json(b['timing.json']);requireFact(witness.schema==='bugu.sme.authored-timing-witness/v1'&&receiptHash(witness.source_sha256)===d.draft_sha256&&receiptHash(witness.bank_sha256)===sha256(b['bank.smebank'])&&receiptHash(witness.timing_sha256)===sha256(b['timing.json'])&&witness.tempo_id===timing.tempo_id&&witness.loop_ticks===timing.loop_ticks&&witness.loop_frames===timing.loop_frames&&Array.isArray(witness.tick_frames)&&witness.tick_frames.length===Number(timing.loop_ticks)+1);
 const frames=witness.tick_frames as unknown[];for(let i=0;i<frames.length;i++)requireFact(Number.isSafeInteger(frames[i])&&Number(frames[i])>=0&&(i===0?frames[i]===0:Number(frames[i])>=Number(frames[i-1])));requireFact(frames.at(-1)===timing.loop_frames);
 const r=json(f['report.json']),s=record(r.scene),l=record(r.authored_lifecycle),w=f['output.wav'];
 requireFact(r.schema==='bugu.sme.authored-scene-report/v1'&&r.profile==='bounded_authored_scene_v1'&&r.qualification==='runtime_execution_only'&&r.pcm_qualified===false&&receiptHash(r.source_sha256)===d.draft_sha256&&receiptHash(r.timing_sha256)===sha256(b['timing.json']));
 requireFact(s.schema==='bugu.sme.authored-scene-execution/v1'&&s.result==='passed'&&s.error_name===null&&s.cleanup_error===null&&receiptHash(s.bank_sha256)===sha256(b['bank.smebank'])&&receiptHash(s.bundle_manifest_sha256)===sha256(b['manifest.json'])&&receiptHash(s.script_sha256)===sha256(b['scene-script.json'])&&receiptHash(s.output_sha256)===sha256(w));
 for(const k of ['same_bank','same_session','worker_started','worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','host_completion_observation_complete'])requireFact(s[k]===true);
 for(const k of ['shutdown_sample_leases','shutdown_live_instances','host_completion_dropped'])requireFact(s[k]===0);
 for(const k of ['expected_action_count','request_accepted','request_terminal','script_actions_completed'])requireFact(s[k]===4);
 requireFact(Array.isArray(s.stages)&&s.stages.length===3&&Array.isArray(s.transitions)&&s.transitions.length===2&&l.no_first_loop_seam===true&&record(s.metrics).finite===true&&Number.isSafeInteger(s.peak_music_instances)&&Number(s.peak_music_instances)<=(d.stinger_overlay?9:8)&&Number.isSafeInteger(s.peak_stream_windows)&&Number(s.peak_stream_windows)<=8);
 for(const value of s.transitions as unknown[]){const t=record(value),edge=d.authored_timing!.transitions.find(e=>graphMusicId(e.id)===t.edge_id);requireFact(edge&&t.overlap_frames===edge.fade_frames&&t.from_state===graphMusicId(edge.from)&&t.to_state===graphMusicId(edge.to));const cue=d.authored_timing!.exit_cues.find(c=>c.state===edge!.from);const stage=(s.stages as unknown[]).map(record).find(x=>x.state_id===graphMusicId(edge!.from)&&Number(x.entry_frame)<Number(t.onset_frame));requireFact(cue&&stage&&Number(t.onset_frame)-Number(stage.entry_frame)===cue.frame);}
 requireFact(w.length>=44&&w.toString('ascii',0,4)==='RIFF'&&w.readUInt32LE(4)===w.length-8&&w.toString('ascii',8,12)==='WAVE'&&w.toString('ascii',12,16)==='fmt '&&w.readUInt32LE(16)===16&&w.readUInt16LE(20)===1&&w.readUInt16LE(22)===2&&w.readUInt32LE(24)===48000&&w.readUInt32LE(28)===192000&&w.readUInt16LE(32)===4&&w.readUInt16LE(34)===16&&w.toString('ascii',36,40)==='data'&&w.readUInt32LE(40)===w.length-44&&(w.length-44)%4===0&&(w.length-44)/4===s.rendered_frames);
 if(d.stinger_overlay){const o=record(r.overlay);requireFact(receiptHash(o.definition_sha256)===sha256(b['overlay.json'])&&receiptHash(o.audio_sha256)===sha256(b['overlay.wav'])&&o.acknowledged===true&&o.terminal_reason==='natural'&&o.preparation_failure===null&&o.effective_frame!==null&&o.boundary_frame!==null&&l.overlay_first_prepare!==null&&typeof l.overlay_first_prepare==='object');}else requireFact(r.overlay===null);
 if(d.fixed_sidechain){const c=record(r.sidechain);requireFact(receiptHash(c.definition_sha256)===sha256(b['sidechain.json'])&&c.installed!==null&&c.retired!==null&&record(c.retired).retirement_frame!==null&&record(c.retired).reserved_bytes===0);}else requireFact(r.sidechain===null);
}
