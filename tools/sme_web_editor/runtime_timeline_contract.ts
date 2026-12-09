import {sameConstantTempo,isConstantTempo,type ConstantTempo} from './constant_tempo.ts';
/** Browser-safe saved-report projection. Frame observations are not audible lifetimes. */
import type {Artifact,SessionSnapshot} from './contracts.ts';
export const RUNTIME_TIMELINE_LIMITS=Object.freeze({reviewBytes:48*1024,reportBytes:1024*1024,operationBytes:120*1024});
export interface RuntimeTimelineRequest {
 actionId:number;requestId:string;operation:'start'|'state'|'stop';occurrence:number|null;
 scriptAtFrame:number;deadlineFrame:number;submittedFrame:number;acceptedRenderFrame:number;acceptedControlTick:number;
 effectiveFrame:number;terminalObservedFrame:number;settledFrame:number;terminal:'executed';
}
export interface RuntimeTimelineOccurrence {
 occurrence:number;stateId:string;nativeStateId:string;segmentId:string;nativeSegmentId:string;trackCount:number;requestId:string;
 entryFrame:number;compareStartFrame:number;compareEndFrame:number;
}
export interface RuntimeTimelineTransition {
 occurrence:number;edgeId:string;nativeEdgeId:string;fromOccurrence:number;toOccurrence:number;requestId:string;
 onsetFrame:number;overlapFrames:6000;settledFrame:number;retiredGroupsAtOnset:number;settledWindowCount:number;
}
export interface RuntimeTimelineCleanup {
 workerJoined:true;sessionClosed:true;providerDestroyed:true;shutdownResourcesObserved:true;shutdownSampleLeases:0;shutdownLiveInstances:0;providerOpened:16;providerClosed:16;hostCompletionObservationComplete:true;hostCompletionDropped:0;hostCompletionCount:number;
}
/** Native FNV-1a identity, never a numeric coercion of the native uint64. */
export function runtimeTimelineStableId(name:string):string {let n=14695981039346656037n;for(const b of new TextEncoder().encode(name))n=BigInt.asUintN(64,(n^BigInt(b))*1099511628211n);return n.toString(16).padStart(16,'0');}
export interface RuntimeTimelineReview {
 schema:'bugu.sme.runtime-timeline/v1';scope:'saved_report_observations_not_live_or_pcm';sessionId:string;revision:number;
 sourceSha256:string;policySha256:string;authoritySha256:string;planSha256:string;scriptSha256:string;provenanceSha256:string;routeBindingSha256:string;
 artifactId:string;artifactSha256:string;artifactBytes:number;bundleSha256:string;outputTreeSha256:string;bankSha256:string;manifestSha256:string;reportSha256:string;buildReceiptSha256:string;
 projectV3Sha256:string;runtimeV3Sha256:string;savedRevision:number;documentRevision:number;sourceGeneration:number;
 routeMode:'default'|'custom';timing:'ordinary'|'exit-cue'|'constant-tempo';constantTempo?:ConstantTempo;sampleRate:48000;channels:2;renderedFrames:number;overlapFrames:6000;
 cleanup:RuntimeTimelineCleanup;requests:RuntimeTimelineRequest[];occurrences:RuntimeTimelineOccurrence[];transitions:RuntimeTimelineTransition[];
}
/** Strict wire boundary: exact fields, bounded UTF-8, occurrence identity and timing relationships. */
export function isRuntimeTimelineReview(value:unknown):value is RuntimeTimelineReview {
 try {
 const v=value as RuntimeTimelineReview,ok=(x:unknown)=>{if(!x)throw Error('Invalid runtime timeline');};
 const keys=(x:unknown,k:string)=>ok(x&&typeof x==='object'&&!Array.isArray(x)&&Object.keys(x).sort().join()===k.split(' ').sort().join());
 const int=(x:unknown,max=Number.MAX_SAFE_INTEGER)=>typeof x==='number'&&Number.isSafeInteger(x)&&x>=0&&x<=max;
 const text=(x:unknown)=>typeof x==='string'&&x.length>0&&new TextEncoder().encode(x).length<=255&&new TextDecoder('utf-8',{fatal:true}).decode(new TextEncoder().encode(x))===x&&!/[\x00-\x1f\x7f]/.test(x);
 const hex=(x:unknown)=>typeof x==='string'&&/^[0-9a-f]{16}$/.test(x)&&x!=='0000000000000000';
 const hash=(x:unknown)=>typeof x==='string'&&/^[0-9a-f]{64}$/.test(x);
 keys(v,'schema scope sessionId revision sourceSha256 policySha256 authoritySha256 planSha256 scriptSha256 provenanceSha256 routeBindingSha256 artifactId artifactSha256 artifactBytes bundleSha256 outputTreeSha256 bankSha256 manifestSha256 reportSha256 buildReceiptSha256 projectV3Sha256 runtimeV3Sha256 savedRevision documentRevision sourceGeneration routeMode timing sampleRate channels renderedFrames overlapFrames cleanup requests occurrences transitions'+(v.constantTempo===undefined?'':' constantTempo'));
 ok(v.timing==='constant-tempo'?isConstantTempo(v.constantTempo):v.constantTempo===undefined);
 ok(new TextEncoder().encode(JSON.stringify(v,null,2)+'\n').length<=RUNTIME_TIMELINE_LIMITS.reviewBytes&&v.schema==='bugu.sme.runtime-timeline/v1'&&v.scope==='saved_report_observations_not_live_or_pcm'&&text(v.sessionId)&&text(v.artifactId));
 for(const k of ['sourceSha256','policySha256','authoritySha256','planSha256','scriptSha256','provenanceSha256','routeBindingSha256','artifactSha256','bundleSha256','outputTreeSha256','bankSha256','manifestSha256','reportSha256','buildReceiptSha256','projectV3Sha256','runtimeV3Sha256'] as const)ok(hash(v[k]));
 for(const k of ['revision','savedRevision','documentRevision'] as const)ok(int(v[k])&&v[k]>0);ok(v.savedRevision===v.documentRevision&&int(v.sourceGeneration,8));
 ok(['default','custom'].includes(v.routeMode)&&['ordinary','exit-cue','constant-tempo'].includes(v.timing)&&v.sampleRate===48000&&v.channels===2&&v.overlapFrames===6000&&int(v.renderedFrames,1048576)&&v.renderedFrames>0&&v.renderedFrames%256===0&&v.artifactBytes===44+4*v.renderedFrames);
 ok(Array.isArray(v.occurrences)&&v.occurrences.length>=1&&v.occurrences.length<=9&&Array.isArray(v.requests)&&v.requests.length===v.occurrences.length+1&&Array.isArray(v.transitions)&&v.transitions.length===v.occurrences.length-1);
 const frame=(x:unknown)=>int(x,v.renderedFrames),requestIds=new Set<string>(),states=new Map<string,string>(),nativeStates=new Map<string,string>(),segments=new Map<string,string>(),nativeSegments=new Map<string,string>(),edges=new Map<string,string>(),nativeEdges=new Map<string,string>();
 const bind=(a:string,b:string,left:Map<string,string>,right:Map<string,string>)=>{ok(text(a)&&hex(b)&&runtimeTimelineStableId(a)===b&&(!left.has(a)||left.get(a)===b)&&(!right.has(b)||right.get(b)===a));left.set(a,b);right.set(b,a);};
 for(const [i,r] of v.requests.entries()){
 keys(r,'actionId requestId operation occurrence scriptAtFrame deadlineFrame submittedFrame acceptedRenderFrame acceptedControlTick effectiveFrame terminalObservedFrame settledFrame terminal');const last=i===v.occurrences.length;
 ok(r.actionId===i+1&&hex(r.requestId)&&!requestIds.has(r.requestId)&&r.operation===(i===0?'start':last?'stop':'state')&&r.occurrence===(last?null:i)&&r.terminal==='executed');requestIds.add(r.requestId);
 for(const k of ['scriptAtFrame','submittedFrame','acceptedRenderFrame','effectiveFrame','terminalObservedFrame','settledFrame'] as const)ok(frame(r[k]));ok(int(r.deadlineFrame,1048576+120064)&&int(r.acceptedControlTick));
 ok(r.scriptAtFrame<=r.submittedFrame&&r.submittedFrame<=r.acceptedRenderFrame&&r.acceptedRenderFrame<=r.effectiveFrame&&r.effectiveFrame<=r.terminalObservedFrame&&r.terminalObservedFrame<=r.settledFrame&&r.settledFrame<=r.deadlineFrame);
 ok(r.scriptAtFrame%256===0&&r.deadlineFrame===r.scriptAtFrame+(i===0?16384:last?50944:120064));if(i===0)ok(r.scriptAtFrame===0);if(i)ok(r.requestId>v.requests[i-1].requestId&&r.submittedFrame>=v.requests[i-1].settledFrame);
 }
 for(const [i,o] of v.occurrences.entries()){
 keys(o,'occurrence stateId nativeStateId segmentId nativeSegmentId trackCount requestId entryFrame compareStartFrame compareEndFrame');bind(o.stateId,o.nativeStateId,states,nativeStates);bind(o.segmentId,o.nativeSegmentId,segments,nativeSegments);
 ok(o.occurrence===i&&o.requestId===v.requests[i].requestId&&int(o.trackCount,4)&&o.trackCount>=1&&frame(o.entryFrame)&&o.entryFrame===v.requests[i].effectiveFrame&&frame(o.compareStartFrame)&&frame(o.compareEndFrame)&&o.compareStartFrame===o.entryFrame+(i===0?1024:6000)&&o.compareStartFrame<=o.compareEndFrame&&o.compareEndFrame===(i+1<v.occurrences.length?v.occurrences[i+1].entryFrame:v.requests.at(-1)!.submittedFrame));
 const prior=v.occurrences.slice(0,i).find(p=>p.stateId===o.stateId);if(prior)ok(prior.segmentId===o.segmentId&&prior.nativeSegmentId===o.nativeSegmentId&&prior.trackCount===o.trackCount);
 if(i)ok(v.requests[i].scriptAtFrame===49152+Math.floor((v.occurrences[i-1].entryFrame-v.occurrences[0].entryFrame)/256)*256);
 }
 ok(v.requests.at(-1)!.scriptAtFrame===Math.floor((v.occurrences.at(-1)!.entryFrame-v.occurrences[0].entryFrame)/256)*256+51200);
 for(const [i,t] of v.transitions.entries()){
 keys(t,'occurrence edgeId nativeEdgeId fromOccurrence toOccurrence requestId onsetFrame overlapFrames settledFrame retiredGroupsAtOnset settledWindowCount');bind(t.edgeId,t.nativeEdgeId,edges,nativeEdges);const from=v.occurrences[i],to=v.occurrences[i+1];
 ok(t.occurrence===i&&t.fromOccurrence===i&&t.toOccurrence===i+1&&from.stateId!==to.stateId&&t.requestId===v.requests[i+1].requestId&&frame(t.onsetFrame)&&t.onsetFrame===to.entryFrame&&t.overlapFrames===6000&&frame(t.settledFrame)&&t.settledFrame===v.requests[i+1].settledFrame&&t.settledFrame>=t.onsetFrame+6000&&t.settledFrame<=t.onsetFrame+6000+8192+255&&int(t.retiredGroupsAtOnset,0xffffffff)&&t.retiredGroupsAtOnset>0&&t.settledWindowCount===to.trackCount);
 const delta=(to.entryFrame-from.entryFrame)%(v.constantTempo?.loop_frames??384000);ok(v.timing==='constant-tempo'?delta===v.constantTempo!.bar_frames:v.timing==='ordinary'?delta===96000:delta>=72000&&delta<=115200&&delta%25===0);
 const prior=v.transitions.slice(0,i).find(p=>p.edgeId===t.edgeId);if(prior)ok(v.occurrences[prior.fromOccurrence].stateId===from.stateId&&v.occurrences[prior.toOccurrence].stateId===to.stateId);
 }
 keys(v.cleanup,'workerJoined sessionClosed providerDestroyed shutdownResourcesObserved shutdownSampleLeases shutdownLiveInstances providerOpened providerClosed hostCompletionObservationComplete hostCompletionDropped hostCompletionCount');
 for(const key of ['workerJoined','sessionClosed','providerDestroyed','shutdownResourcesObserved','hostCompletionObservationComplete'] as const)ok(v.cleanup[key]===true);for(const key of ['shutdownSampleLeases','shutdownLiveInstances','hostCompletionDropped'] as const)ok(v.cleanup[key]===0);ok(v.cleanup.providerOpened===16&&v.cleanup.providerClosed===16&&v.cleanup.hostCompletionCount===v.occurrences.reduce((n,o)=>n+o.trackCount,0));
 return true;
 }catch{return false;}
}
/** Check the review against the current saved session and exact served WAV descriptor. */
export function runtimeTimelineMatchesSession(v:RuntimeTimelineReview,s:SessionSnapshot,a:Artifact=s.artifact!):boolean {
 if(!isRuntimeTimelineReview(v)||!a||s.draft.schema!=='bugu.sme.web-draft/v3')return false;const d=s.draft,r=a.routeAudition;
 return Boolean(s.saved&&s.actionCount===0&&!d.dirty&&!d.source_dirty&&!d.history_dirty&&!d.stinger_overlay&&!d.fixed_sidechain&&!a.draftAudition&&!a.overlay&&!a.sidechain&&r&&r.schema==='bugu.sme.route-audition/v1'&&s.artifact?.id===a.id&&s.artifact.sha256===a.sha256&&s.artifact.bytes===a.bytes&&s.artifact.revision===a.revision&&s.artifact.url===a.url&&JSON.stringify(s.artifact.routeAudition)===JSON.stringify(r)&&d.initial_state===v.occurrences[0].stateId&&s.id===v.sessionId&&s.revision===v.revision&&a.revision===v.revision&&a.id===v.artifactId&&a.sha256===v.artifactSha256&&a.bytes===v.artifactBytes&&a.mediaType==='audio/wav'&&a.url===`/api/artifacts/${a.id}`&&d.draft_sha256===v.sourceSha256&&d.policy_sha256===v.policySha256&&d.authority_sha256===v.authoritySha256&&d.saved_revision===v.savedRevision&&d.document_revision===v.documentRevision&&d.generation===v.sourceGeneration&&(d.constant_tempo?'constant-tempo':d.cue_timing?'exit-cue':'ordinary')===v.timing&&(d.constant_tempo===undefined?v.constantTempo===undefined:sameConstantTempo(d.constant_tempo,v.constantTempo))&&r.mode===v.routeMode&&r.sourceSha256===v.sourceSha256&&r.policySha256===v.policySha256&&r.planSha256===v.planSha256&&r.scriptSha256===v.scriptSha256&&r.provenanceSha256===v.provenanceSha256&&r.routeBindingSha256===v.routeBindingSha256&&r.stopAtFrame===v.requests.at(-1)!.scriptAtFrame&&JSON.stringify(r.stateIds)===JSON.stringify(v.occurrences.map(o=>o.stateId))&&JSON.stringify(r.edgeIds)===JSON.stringify(v.transitions.map(t=>t.edgeId))&&v.occurrences.every(o=>{const state=d.states.find(x=>x.id===o.stateId);return state&&state.segment_id===o.segmentId&&state.layers.length===o.trackCount;})&&v.transitions.every(t=>{const from=v.occurrences[t.fromOccurrence],to=v.occurrences[t.toOccurrence],edge=d.edges.find(x=>x.id===t.edgeId),exit=d.cue_timing?d.cue_timing.states.find(c=>c.state===from.stateId)?.frame:(d.constant_tempo?.bar_frames??96000);return edge&&edge.from===from.stateId&&edge.to===to.stateId&&(to.entryFrame-from.entryFrame)%(d.constant_tempo?.loop_frames??384000)===exit;}));
}
