/** Read-only inspection of a completed saved V3 runtime, never another execution. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {routeAuditionArtifact} from './route_audition.ts';
import {isDeepStrictEqual} from 'node:util';
import {ApiError,assert,fields,readBounded,scanTree,sha256,hashString} from './safety.ts';
import {parseQualityJson,nativeStableId} from './build_quality.ts';
import {validateV3Bundle,validateV3Runtime} from './graph_v3.ts';
import {readVerifiedRuntimeBundle,type RuntimeBundleEvidence} from './runtime_export.ts';
import {isRuntimeTimelineReview,RUNTIME_TIMELINE_LIMITS,type RuntimeTimelineReview} from './runtime_timeline_contract.ts';
import type {Artifact} from './contracts.ts';
export const RUNTIME_OUTPUT_FILES=['output.wav','report.json','artifacts.json','script.json','bundle-manifest.json','scene-policy.json','preview-provenance.json'] as const;
export type RuntimeOutputFiles=Record<typeof RUNTIME_OUTPUT_FILES[number],Buffer>;
function parseRuntimeJson(bytes:Buffer,max:number):any {assert(Buffer.isBuffer(bytes)&&bytes.length>0&&bytes.length<=max,'runtime_timeline_limit','Saved runtime JSON exceeds its bound.',422);try{return parseQualityJson(bytes);}catch{throw new ApiError(422,'invalid_runtime_timeline','Saved runtime JSON is malformed or ambiguous.');}}
export function validateRuntimeOutputInventory(files:RuntimeOutputFiles,bundle:Awaited<ReturnType<typeof readVerifiedRuntimeBundle>>):void {
 const valid=(v:unknown)=>assert(v,'invalid_runtime_output','Saved runtime output inventory or retained input copies changed.',422);
 valid(isDeepStrictEqual(Object.keys(files).sort(),[...RUNTIME_OUTPUT_FILES].sort()));
 for(const name of RUNTIME_OUTPUT_FILES)valid(Buffer.isBuffer(files[name])&&files[name].length<=(name==='output.wav'?8*1024*1024:name==='report.json'?RUNTIME_TIMELINE_LIMITS.reportBytes:64*1024));
 for(const [copy,source] of [['script.json','scene-script.json'],['scene-policy.json','scene-policy.json'],['preview-provenance.json','preview-provenance.json'],['bundle-manifest.json','manifest.json']] as const)valid(files[copy].equals(bundle[source]));
 const a=fields(parseRuntimeJson(files['artifacts.json'],64*1024),['schema','result','files','listed_bytes','output_budget_bytes','self_hash_excluded']);
 valid(a.schema==='bugu.sme.scene-project-artifacts/v3'&&a.result==='passed'&&a.output_budget_bytes===8*1024*1024&&a.self_hash_excluded===true&&Array.isArray(a.files)&&a.files.length===6);
 const seen=new Set<string>();let total=0;for(const value of a.files as unknown[]){const p=fields(value,['name','bytes','sha256']);valid(typeof p.name==='string'&&p.name!=='artifacts.json'&&Object.hasOwn(files,p.name as string)&&!seen.has(p.name as string));const name=p.name as keyof RuntimeOutputFiles,bytes=files[name];valid(Buffer.isBuffer(bytes)&&bytes.length===p.bytes&&hashString(p.sha256)===sha256(bytes));seen.add(name);total+=bytes.length;}
 valid(a.listed_bytes===total&&total+files['artifacts.json'].length<=8*1024*1024);
}
/** Every exposed native field has passed the existing runtime guard and strict projection guard. */
export function projectRuntimeTimeline(input:{evidence:RuntimeBundleEvidence;artifact:Artifact;sessionId:string;revision:number;bundleFiles:Awaited<ReturnType<typeof readVerifiedRuntimeBundle>>;outputFiles:RuntimeOutputFiles;producerReceipt:Buffer}):RuntimeTimelineReview {
 const {evidence:e,artifact:a,bundleFiles:f,outputFiles:out}=input,d=e.draft;
 const valid=(v:unknown)=>assert(v,'invalid_runtime_timeline','Saved runtime observations are not bound to this source, plan, route and Build.',422);
 valid(d.schema==='bugu.sme.web-draft/v3'&&d.fixed_meter===undefined&&d.fixed_meter_edit===undefined&&d.base_project_sha256===d.draft_sha256&&!d.dirty&&!d.source_dirty&&!d.history_dirty&&!d.stinger_overlay&&!d.fixed_sidechain&&!a.draftAudition&&!a.overlay&&!a.sidechain&&a.routeAudition&&a.revision===input.revision&&d.plan_sha256===e.planSha256&&e.outputSha256&&e.projectV3Sha256&&e.runtimeV3Sha256);
 valid(Buffer.isBuffer(input.producerReceipt)&&input.producerReceipt.length<=64*1024&&Buffer.isBuffer(out['report.json'])&&out['report.json'].length<=RUNTIME_TIMELINE_LIMITS.reportBytes);
 valid(sha256(input.producerReceipt)===e.receiptSha256&&sha256(out['report.json'])===e.reportSha256&&sha256(out['output.wav'])===a.sha256&&out['output.wav'].length===a.bytes);
 valid(isDeepStrictEqual(a.routeAudition,routeAuditionArtifact(d,a.routeAudition!.mode,e.planSha256)));
 const treeHash=(files:Record<string,Buffer>)=>{const digest=createHash('sha256');for(const name of Object.keys(files).sort()){digest.update(JSON.stringify([name,'file'])+'\n');digest.update(sha256(files[name]));}return digest.digest('hex');};
 valid(treeHash(f)===e.bundleSha256&&treeHash(out)===e.outputSha256);validateRuntimeOutputInventory(out,f);
 const report=parseRuntimeJson(out['report.json'],RUNTIME_TIMELINE_LIMITS.reportBytes),facts=validateV3Bundle(parseRuntimeJson(input.producerReceipt,64*1024),d,f);validateV3Runtime(report,d,facts,out['output.wav']);
 // Do not infer the author's identity from table position. Check both directions,
 // including states/edges not visited in the selected finite route.
 const nativeStates=d.states.map(s=>nativeStableId(s.id)),nativeSegments=d.states.map(s=>nativeStableId(s.segment_id)),nativeEdges=d.edges.map(x=>nativeStableId(x.id));
 valid(new Set(nativeStates).size===d.states.length&&new Set(nativeSegments).size===d.states.length&&new Set(nativeEdges).size===d.edges.length&&isDeepStrictEqual([...nativeStates].sort(),[...facts.states].sort())&&isDeepStrictEqual([...nativeSegments].sort(),[...facts.segments].sort())&&isDeepStrictEqual([...nativeEdges].sort(),[...facts.edges].sort()));
 const manifest=parseRuntimeJson(f['manifest.json'],64*1024);
 for(const s of d.states){const n=nativeStableId(s.id),i=facts.states.indexOf(n);valid(i>=0&&facts.segments[i]===nativeStableId(s.segment_id)&&facts.tracks[i]===s.layers.length);}
 for(const edge of d.edges){const found=manifest.edges.find((x:any)=>x.id===nativeStableId(edge.id));valid(found&&found.from===nativeStableId(edge.from)&&found.to===nativeStableId(edge.to));}
 valid(isDeepStrictEqual(d.route.state_ids.map(nativeStableId),facts.routeStates)&&isDeepStrictEqual(d.route.edge_ids.map(nativeStableId),facts.routeEdges));
 const requests=report.requests.map((r:any,i:number)=>{fields(r,['request_id','action_id','operation','submitted_frame','bank_context','asset_generation','accepted_count','accepted_control_tick','accepted_render_frame','terminal','terminal_observed_frame','effective_frame','input_order','phase_context','phase_transport_epoch','phase_plan_id','phase_plan_epoch','phase_id','phase_asset_generation','settled_frame']);const script=facts.actions[i];return {actionId:r.action_id,requestId:r.request_id,operation:r.operation,occurrence:r.operation==='stop'?null:i,scriptAtFrame:script.at_frame,deadlineFrame:script.deadline_frame,submittedFrame:r.submitted_frame,acceptedRenderFrame:r.accepted_render_frame,acceptedControlTick:r.accepted_control_tick,effectiveFrame:r.effective_frame,terminalObservedFrame:r.terminal_observed_frame,settledFrame:r.settled_frame,terminal:r.terminal};});
 const occurrences=report.stages.map((s:any,i:number)=>{fields(s,['state_id','track_count','entry_frame','compare_start_frame','compare_end_frame','segment_id','asset_generation','transport_epoch']);const state=d.states.find(x=>nativeStableId(x.id)===s.state_id)!;valid(state&&state.id===d.route.state_ids[i]);return {occurrence:i,stateId:state.id,nativeStateId:s.state_id,segmentId:state.segment_id,nativeSegmentId:s.segment_id,trackCount:s.track_count,requestId:requests[i].requestId,entryFrame:s.entry_frame,compareStartFrame:s.compare_start_frame,compareEndFrame:s.compare_end_frame};});
 const transitions=report.transitions.map((t:any,i:number)=>{fields(t,['edge_id','request_id','from_state','to_state','source_segment','target_segment','onset_frame','overlap_frames','retired_groups_at_onset','settled_frame','settled_window_count']);const edge=d.edges.find(x=>nativeStableId(x.id)===t.edge_id)!;valid(edge&&edge.id===d.route.edge_ids[i]);return {occurrence:i,edgeId:edge.id,nativeEdgeId:t.edge_id,fromOccurrence:i,toOccurrence:i+1,requestId:t.request_id,onsetFrame:t.onset_frame,overlapFrames:t.overlap_frames,settledFrame:t.settled_frame,retiredGroupsAtOnset:t.retired_groups_at_onset,settledWindowCount:t.settled_window_count};});
 const review:RuntimeTimelineReview={schema:'bugu.sme.runtime-timeline/v1',scope:'saved_report_observations_not_live_or_pcm',sessionId:input.sessionId,revision:input.revision,sourceSha256:d.draft_sha256,policySha256:d.policy_sha256,authoritySha256:d.authority_sha256,planSha256:e.planSha256,scriptSha256:d.script_sha256,provenanceSha256:d.provenance_sha256,routeBindingSha256:d.route_binding_sha256,artifactId:a.id,artifactSha256:a.sha256,artifactBytes:a.bytes,bundleSha256:e.bundleSha256,outputTreeSha256:e.outputSha256!,bankSha256:facts.bankHash,manifestSha256:facts.manifestHash,reportSha256:e.reportSha256,buildReceiptSha256:e.receiptSha256,projectV3Sha256:e.projectV3Sha256!,runtimeV3Sha256:e.runtimeV3Sha256!,savedRevision:d.saved_revision,documentRevision:d.document_revision,sourceGeneration:d.generation,routeMode:a.routeAudition!.mode,timing:d.constant_tempo?'constant-tempo':d.cue_timing?'exit-cue':'ordinary',...(d.constant_tempo?{constantTempo:d.constant_tempo}:{}),sampleRate:report.sample_rate,channels:report.channels,renderedFrames:report.rendered_frames,overlapFrames:report.overlap_frames,cleanup:{workerJoined:report.worker_joined,sessionClosed:report.session_closed,providerDestroyed:report.provider_destroyed,shutdownResourcesObserved:report.shutdown_resources_observed,shutdownSampleLeases:report.shutdown_sample_leases,shutdownLiveInstances:report.shutdown_live_instances,providerOpened:report.provider_opened,providerClosed:report.provider_closed,hostCompletionObservationComplete:report.host_completion_observation_complete,hostCompletionDropped:report.host_completion_dropped,hostCompletionCount:report.host_completion_count},requests,occurrences,transitions};
 valid(isRuntimeTimelineReview(review));return review;
}
export async function readRuntimeTimeline(input:{evidence:RuntimeBundleEvidence;artifact:Artifact;sessionId:string;revision:number;check?:()=>void}):Promise<RuntimeTimelineReview>{
 const {evidence:e,artifact:a}=input,check=input.check||(()=>{});check();
 assert(e.outputPath&&e.outputSha256&&e.projectV3Sha256&&e.runtimeV3Sha256&&path.dirname(e.reportPath)===e.outputPath&&path.dirname(e.wavPath)===e.outputPath&&path.basename(e.reportPath)==='report.json'&&path.basename(e.wavPath)==='output.wav','runtime_timeline_unavailable','Build has no complete saved runtime output custody.',409);
 const custody=async()=>{check();assert((await scanTree(e.outputPath!,8*1024*1024)).hash===e.outputSha256,'runtime_output_changed','Saved runtime output changed.',409);check();};
 await custody();const bundleFiles=await readVerifiedRuntimeBundle(e,a,check);
 assert(isDeepStrictEqual((await fs.readdir(e.outputPath)).sort(),[...RUNTIME_OUTPUT_FILES].sort()),'invalid_runtime_output','Saved V3 output must contain exactly seven native files.',422);
 const outputFiles={} as RuntimeOutputFiles;for(const name of RUNTIME_OUTPUT_FILES){check();outputFiles[name]=await readBounded(path.join(e.outputPath,name),name==='output.wav'?8*1024*1024:name==='report.json'?RUNTIME_TIMELINE_LIMITS.reportBytes:64*1024);}
 const producerReceipt=await readBounded(e.receiptPath,64*1024);check();const review=projectRuntimeTimeline({...input,bundleFiles,outputFiles,producerReceipt});
 await readVerifiedRuntimeBundle(e,a,check);await custody();return review;
}
