// Production app, route selector, timeline renderer and strict contract in a DOM/VM.
// These assertions are not real-browser layout, audibility or sample-accurate seek qualification.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, webcrypto } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { harness, ok, rejected, deferred, settle, drain, texts, custom, append, isRuntimeTimelineReview, runtimeTimelineMatchesSession, runtimeTimelineStableId } from './runtime-timeline-ui-harness.mjs';

const hash = n => String(n).repeat(64), sourceHash=hash('b'), policyHash=hash('c');
export function fixture({route=['start','middle','end'],cue=false,mode='default',latency=384}={}) {
 const states=['start','middle','end'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,path:`media/${id}.wav`,gain_db:-10}]}));
 const edgeIds=route.slice(1).map((id,i)=>`${route[i]}-${id}`);
 const edges=[...new Set(edgeIds)].map(id=>{const [from,to]=id.split('-');return {id,from,to};});
 const step=cue?72000:96000;
 const entry=route.map((_,i)=>latency+i*step);
 const requests=Array.from({length:route.length+1},(_,i)=>{
  const stop=i===route.length,at=i===0?0:Math.floor((entry[stop?i-1:i-1]-entry[0])/256)*256+(stop?51200:49152),submitted=i===0?0:at+512;
  const effective=i===0?latency:stop?submitted+512:entry[i],terminal=Math.ceil(effective/256)*256;
  return {actionId:i+1,requestId:(i+1).toString(16).padStart(16,'0'),operation:i===0?'start':stop?'stop':'state',occurrence:stop?null:i,scriptAtFrame:at,deadlineFrame:at+(i===0?16384:stop?50944:120064),submittedFrame:submitted,acceptedRenderFrame:i===0?256:submitted+256,acceptedControlTick:i*16+1,effectiveFrame:effective,terminalObservedFrame:terminal,settledFrame:i===0?terminal:stop?terminal+256:Math.ceil((effective+6000)/256)*256,terminal:'executed'};
 });
 const occurrences=route.map((id,i)=>({occurrence:i,stateId:id,nativeStateId:runtimeTimelineStableId(id),segmentId:`segment-${id}`,nativeSegmentId:runtimeTimelineStableId(`segment-${id}`),trackCount:1,requestId:requests[i].requestId,entryFrame:entry[i],compareStartFrame:entry[i]+(i===0?1024:6000),compareEndFrame:i+1<route.length?entry[i+1]:requests.at(-1).submittedFrame}));
 const transitions=edgeIds.map((id,i)=>({occurrence:i,edgeId:id,nativeEdgeId:runtimeTimelineStableId(id),fromOccurrence:i,toOccurrence:i+1,requestId:requests[i+1].requestId,onsetFrame:entry[i+1],overlapFrames:6000,settledFrame:requests[i+1].settledFrame,retiredGroupsAtOnset:i+1,settledWindowCount:1}));
 const renderedFrames=requests.at(-1).settledFrame+512,bytes=new Uint8Array(44+4*renderedFrames);bytes.set(Buffer.from('RIFF'));bytes.set(Buffer.from('WAVE'),8);
 const wavHash=createHash('sha256').update(bytes).digest('hex');
 const artifact={id:'artifact',url:'/api/artifacts/artifact',revision:2,bytes:bytes.length,sha256:wavHash,mediaType:'audio/wav',routeAudition:{schema:'bugu.sme.route-audition/v1',mode,stateIds:route,edgeIds,sourceSha256:sourceHash,policySha256:policyHash,scriptSha256:hash('d'),provenanceSha256:hash('e'),routeBindingSha256:hash('f'),planSha256:hash('a'),stopAtFrame:requests.at(-1).scriptAtFrame}};
 const s={id:'session',projectId:'project',projectName:'Graph',revision:2,actionCount:0,generation:1,locked:false,saved:true,artifact,validation:{status:'not_run'},draft:{schema:'bugu.sme.web-draft/v3',dirty:false,source_dirty:false,history_dirty:false,saved_revision:1,document_revision:1,generation:1,draft_sha256:sourceHash,base_project_sha256:hash('a'),policy_sha256:policyHash,authority_sha256:hash('a'),plan_sha256:hash('a'),script_sha256:hash('d'),provenance_sha256:hash('e'),route_binding_sha256:hash('f'),can_undo:false,can_redo:false,states,edges,initial_state:route[0],route:{state_ids:route,edge_ids:edgeIds},...(cue?{cue_timing:{schema:'bugu.sme.exit-cue-timing/v1',states:states.map(state=>({state:state.id,frame:step}))}}:{})}};
 const r={schema:'bugu.sme.runtime-timeline/v1',scope:'saved_report_observations_not_live_or_pcm',sessionId:s.id,revision:s.revision,sourceSha256:sourceHash,policySha256:policyHash,authoritySha256:hash('a'),planSha256:hash('a'),scriptSha256:hash('d'),provenanceSha256:hash('e'),routeBindingSha256:hash('f'),artifactId:artifact.id,artifactSha256:wavHash,artifactBytes:bytes.length,bundleSha256:hash('a'),outputTreeSha256:hash('a'),bankSha256:hash('a'),manifestSha256:hash('a'),reportSha256:hash('a'),buildReceiptSha256:hash('a'),projectV3Sha256:hash('a'),runtimeV3Sha256:hash('a'),savedRevision:1,documentRevision:1,sourceGeneration:1,routeMode:mode,timing:cue?'exit-cue':'ordinary',sampleRate:48000,channels:2,renderedFrames,overlapFrames:6000,cleanup:{workerJoined:true,sessionClosed:true,providerDestroyed:true,shutdownResourcesObserved:true,shutdownSampleLeases:0,shutdownLiveInstances:0,providerOpened:16,providerClosed:16,hostCompletionObservationComplete:true,hostCompletionDropped:0,hostCompletionCount:route.length},requests,occurrences,transitions};
 assert.equal(isRuntimeTimelineReview(r),true,'valid fixture projection');assert.equal(runtimeTimelineMatchesSession(r,s),true,'valid fixture identity');return {s,r,bytes};
}
const terminal=(s,r,changes={})=>({id:'timeline-op',sessionId:s.id,kind:'inspect-runtime',status:'succeeded',phase:'complete',cancellable:false,cancelRequested:false,receiptStatus:'persisted',diagnostics:[],admission:{activeOperationId:null,poisoned:false},runtimeTimeline:r,...changes});
const wavResponse=bytes=>({ok:true,status:200,headers:{get:name=>name==='Content-Length'?String(bytes.length):null},body:{},arrayBuffer:async()=>bytes.buffer.slice(bytes.byteOffset,bytes.byteOffset+bytes.byteLength)});
async function ready(options={}) {const h=await harness({digest:options.digest??null}),f=fixture(options);h.app.setSession(f.s);if(options.mode==='custom'){custom(h);for(const id of f.s.artifact.routeAudition.stateIds.slice(1))append(h,id);}return {h,...f};}
function successful({h,s,r,bytes},result=terminal(s,r)){h.fetchWith(url=>url.endsWith('/inspect-runtime')?ok({operationId:'timeline-op'}):url==='/api/operations/timeline-op'?ok(result):url==='/api/sessions/session'?ok(s):url==='/api/artifacts/artifact'?wavResponse(bytes):rejected());}
async function inspect(f){successful(f);f.h.click('inspect-runtime');await drain();assert.equal(f.h.element('download-runtime-timeline').hidden,false,texts(f.h.element('notice-text')));}
async function loaded(f){
 const {h,r}=f,audio=h.element('audio-player');h.click('load-runtime-wav');
 // The browser cannot dispatch metadata for a new WAV until its verified
 // object URL has actually been attached. A fixed number of event-loop
 // turns is not a completion signal for WebCrypto.
 const deadline=Date.now()+5000;
 while(!audio.src&&Date.now()<deadline)await settle();
 assert.ok(audio.src,'verified WAV source was not attached: '+texts(h.element('notice-text')));
 assert.equal(audio.src,h.urls.at(-1));
 audio.duration=r.renderedFrames/48000;audio.emit('loadedmetadata');
}

test('admission refuses unsupported, dirty/history, absent and wrong saved Build without a POST',async()=>{
 for(const reason of ['capability','dirty','source-dirty','history-dirty','actions','unsaved','no-wav','old-wav','route','v1','v2','stinger','sidechain','draft']) {
  const {h,s}=await ready();if(reason==='capability')h.bootstrap.capabilities.runtimeTimelineV1=false;
  if(reason==='dirty')s.draft.dirty=true;if(reason==='source-dirty')s.draft.source_dirty=true;if(reason==='history-dirty')s.draft.history_dirty=true;if(reason==='actions')s.actionCount=1;if(reason==='unsaved')s.saved=false;if(reason==='no-wav')s.artifact=null;if(reason==='old-wav')s.artifact.revision--;
  if(reason==='route')s.artifact.routeAudition.stateIds=['end'];if(reason==='draft')s.artifact.draftAudition={schema:'bugu.sme.draft-audition/v1'};if(reason==='stinger')s.draft.stinger_overlay={};if(reason==='sidechain')s.draft.fixed_sidechain={};if(['v1','v2'].includes(reason))s.draft={...s.draft,schema:`bugu.sme.web-draft/${reason}`,scenes:[]};
  h.app.setSession(s);assert.equal(h.element('inspect-runtime').disabled,true,reason);h.click('inspect-runtime');await settle();assert.equal(h.posts().length,0,reason);
 }
});
test('ordinary/Cue, zero-hop, repeated occurrence and non-first initial state keep exact observations',async()=>{
 for(const options of [{},{cue:true},{route:['middle']},{route:['middle','end','middle','end']},{route:['start','middle','start','middle'],cue:true,mode:'custom'}]) {
  const f=await ready(options),{h,s,r}=f,before=JSON.stringify(s);successful(f);h.element('audio-player').paused=false;h.click('inspect-runtime');h.click('inspect-runtime');await drain();
  assert.equal(h.posts().length,1);assert.deepEqual(JSON.parse(h.posts()[0].options.body),{requestId:'request-1',expectedRevision:2,artifactId:'artifact',expectedSourceSha256:sourceHash,expectedPolicySha256:policyHash});
  assert.equal(JSON.stringify(s),before);assert.equal(h.element('audio-player').paused,false);assert.equal(h.requests.some(x=>x.url.startsWith('/api/artifacts/')),false);assert.equal(h.urls.length,0);assert.equal(h.anchors.length,0);
  const buttons=h.element('runtime-timeline-report').querySelectorAll('button').filter(x=>x.id?.startsWith('runtime-event-'));assert.equal(buttons.length,r.occurrences.length+r.transitions.length+1);
  h.click('runtime-event-0');assert.equal(h.element('seek-runtime-event').disabled,true);const text=texts(h.element('runtime-timeline-report'));for(const label of ['script at','deadline','submitted','accepted render','accepted control','effective','terminal observed','settled','不是可听生命周期'])assert.ok(text.includes(label),label);
  assert.ok(text.includes('384 frames'));assert.ok(text.includes('不是本次检查重新执行清理'));assert.equal(h.element('audio-player').playCount,0);
  if(r.transitions.length){h.click('runtime-event-1');assert.match(texts(h.element('runtime-timeline-report')),/6000 frames · 0.125000 s/);assert.match(texts(h.element('runtime-timeline-report')),/不证明该帧发生了新的 retirement/);}
  buttons[0].emit('keydown',{key:'End'});assert.equal(buttons.at(-1).getAttribute('aria-pressed'),'true');assert.match(texts(h.element('runtime-timeline-report')),/Stop 脚本请求/);buttons.at(-1).emit('keydown',{key:'Home'});assert.equal(buttons[0].getAttribute('aria-pressed'),'true');buttons[0].emit('keydown',{key:'ArrowDown'});assert.equal(buttons[1].getAttribute('aria-pressed'),'true');
  h.click('download-runtime-timeline');assert.equal(h.urls.length,1);assert.deepEqual(JSON.parse(await h.blobs[0].text()),r);assert.equal(h.anchors[0].download,'runtime-timeline-r2.json');
 }
});
test('explicit verified WAV load, paused/clamped approximate seek, graph selection and bound WAV download',async()=>{
 const f=await ready(),{h,r}=f;await inspect(f);h.click('runtime-event-1');h.click('seek-runtime-event');assert.equal(h.requests.some(x=>x.url.startsWith('/api/artifacts/')),false);
 await loaded(f);assert.equal(h.element('seek-runtime-event').disabled,false);assert.equal(h.anchors.length,0);const audio=h.element('audio-player');audio.paused=false;audio.duration=1;h.click('seek-runtime-event');assert.equal(audio.currentTime,1);assert.equal(audio.paused,true);assert.equal(audio.playCount,0);assert.match(texts(h.element('runtime-timeline-seek-status')),/不是采样级精准/);
 audio.duration=r.renderedFrames/48000;h.click('seek-runtime-event');assert.equal(audio.currentTime,r.transitions[0].onsetFrame/48000);
 h.click('focus-runtime-event');assert.equal(h.app.graphSelection().edge,r.transitions[0].edgeId);assert.equal(h.posts().length,1);h.click('runtime-event-2');h.click('focus-runtime-event');assert.equal(h.app.graphSelection().state,r.occurrences[1].stateId);
 h.click('download-runtime-wav');assert.equal(h.anchors.at(-1).download,'runtime-wav-r2.wav');assert.equal(h.anchors.at(-1).href,h.urls[0]);assert.equal(h.urls.length,1);assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,1);
 h.click('download-runtime-timeline');const staleSeek=h.element('seek-runtime-event'),staleDownload=h.element('download-runtime-wav');h.click('dismiss-runtime-timeline');const before=audio.currentTime;staleSeek.click();staleDownload.click();assert.equal(audio.currentTime,before);assert.equal(h.anchors.length,2);assert.ok(h.revoked.includes(h.urls[1]));
});
test('metadata follows verified source even when real digest completion is delayed',{timeout:10000},async()=>{
 const entered=deferred(),release=deferred();
 const f=await ready({digest:async(...args)=>{entered.resolve();await release.promise;return webcrypto.subtle.digest(...args);}}),{h}=f;
 await inspect(f);h.click('runtime-event-1');
 const loading=loaded(f);await entered.promise;await drain();
 assert.equal(h.element('audio-player').src??'', '');assert.equal(h.element('seek-runtime-event').disabled,true);
 release.resolve();await loading;
 assert.equal(h.element('seek-runtime-event').disabled,false);
 assert.equal(h.element('audio-player').playCount,0);
});
test('malformed, mismatched, pending/unpersisted, failed and wrong-operation receipts never expose downloads',async()=>{
 for(const failure of ['failed','cancelled','pending','receipt-failed','cancel','cancellable','phase','active','poisoned','kind','operation','session','report-session','revision','artifact','bytes','source','policy','authority','native','occurrence','compare','onset','overlap','nan','cleanup','extra','oversize','timing','route']) {
  const f=await ready(),{h,s,r}=f,result=terminal(s,r);
  if(['failed','cancelled'].includes(failure))result.status=failure;if(failure==='pending')result.receiptStatus='pending';if(failure==='receipt-failed')result.receiptStatus='failed';if(failure==='cancel')result.cancelRequested=true;if(failure==='cancellable')result.cancellable=true;if(failure==='phase')result.phase='finalizing';if(failure==='active')result.admission.activeOperationId='unknown';if(failure==='poisoned')result.admission.poisoned=true;if(failure==='kind')result.kind='build';if(failure==='operation')result.id='other';if(failure==='session')result.sessionId='other';
  const fields={'report-session':'sessionId',revision:'revision',artifact:'artifactId',bytes:'artifactBytes',source:'sourceSha256',policy:'policySha256',authority:'authoritySha256',timing:'timing',route:'routeMode'};if(fields[failure])r[fields[failure]]=failure==='revision'?3:failure==='bytes'?100:failure==='timing'?'exit-cue':failure==='route'?'custom':hash('0');
  if(failure==='native')r.occurrences[0].nativeStateId='f'.repeat(16);if(failure==='occurrence')r.occurrences[1].occurrence=0;if(failure==='compare')r.occurrences[0].compareEndFrame++;if(failure==='onset')r.transitions[0].onsetFrame++;if(failure==='overlap')r.transitions[0].overlapFrames=0;if(failure==='nan')r.requests[0].effectiveFrame=NaN;if(failure==='cleanup')r.cleanup.workerJoined=false;if(failure==='extra')r.activeState='invented';if(failure==='oversize')r.occurrences[0].stateId='x'.repeat(50000);
  successful(f,result);h.click('inspect-runtime');await drain();assert.equal(h.element('download-runtime-timeline').hidden,true,failure);assert.equal(h.element('download-runtime-wav').hidden,true,failure);assert.equal(h.urls.length,0,failure);
 }
});
test('ready report and old closures retire across source, revision, artifact, route-away-back and page navigation',async()=>{
 for(const change of ['source','policy','artifact','artifact-sha','revision','session','generation','saved','route-away-back','capability','pagehide','popstate','close','build']) {
  const f=await ready(),{h,s}=f;await inspect(f);await loaded(f);h.click('runtime-event-1');const seek=h.element('seek-runtime-event'),event=h.element('runtime-event-0');h.click('download-runtime-timeline');const anchors=h.anchors.length;
  if(change==='source')s.draft.draft_sha256=hash('0');if(change==='policy')s.draft.policy_sha256=hash('0');if(change==='artifact')s.artifact.id='other';if(change==='artifact-sha')s.artifact.sha256=hash('0');if(change==='revision')s.revision++;if(change==='session')s.id='other';if(change==='generation')s.draft.generation++;if(change==='saved')s.saved=false;if(change==='capability')h.bootstrap.capabilities.runtimeTimelineV1=false;
  if(change==='route-away-back'){custom(h);h.change('route-audition-mode','default');}else if(['pagehide','popstate'].includes(change))h.emitWindow(change);else if(change==='close')h.click('close-project');else if(change==='build')h.click('build');else h.app.setSession(s);
  await settle();h.app.render();seek.click();event.click();h.click('download-runtime-timeline');h.click('download-runtime-wav');assert.equal(h.element('download-runtime-timeline').hidden,true,change);assert.equal(h.anchors.length,anchors,change);assert.equal(h.element('audio-player').playCount,0,change);
 }
});
test('late poll/session refresh cannot resurrect dismissal, navigation, new authority or route',async()=>{
 for(const stage of ['poll','refresh'])for(const change of ['dismiss','pagehide','popstate','session','artifact','route']) {
  const f=await ready(),{h,s,r}=f,late=deferred();h.fetchWith(url=>url.endsWith('/inspect-runtime')?ok({operationId:'timeline-op'}):url==='/api/operations/timeline-op'?(stage==='poll'?late.promise:ok(terminal(s,r))):url==='/api/sessions/session'?(stage==='refresh'?late.promise:ok(s)):rejected());
  h.click('inspect-runtime');await settle();if(change==='dismiss')h.click('dismiss-runtime-timeline');if(['pagehide','popstate'].includes(change))h.emitWindow(change);if(change==='session')h.app.setSession({...s,id:'new'});if(change==='artifact')h.app.setSession({...s,artifact:{...s.artifact,id:'new'}});if(change==='route')h.app.setSession({...s,draft:{...s.draft,route:{state_ids:['start','middle'],edge_ids:['start-middle']}}});
  late.resolve(ok(stage==='poll'?terminal(s,r):s));await drain();assert.equal(h.element('download-runtime-timeline').hidden,true,`${stage}/${change}`);assert.equal(h.urls.length,0);
 }
});
test('dismiss/navigation during recovery admission suppresses POST, and return permits a fresh explicit inspect',async()=>{
 for(const change of ['dismiss','pagehide','popstate','session']) {
  const f=await ready(),{h,s}=f,late=deferred();h.app.forgetRecovery();h.recoveryWith(()=>late.promise);h.click('inspect-runtime');h.click('inspect-runtime');assert.equal(h.element('dismiss-runtime-timeline').disabled,false);
  if(change==='dismiss')h.click('dismiss-runtime-timeline');else if(change==='session')h.app.setSession({...s,id:'new'});else h.emitWindow(change);
  late.resolve(ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));await drain();assert.equal(h.posts().length,0,change);
  h.app.setSession(s);h.emitWindow('pageshow',{persisted:false});successful(f);h.click('inspect-runtime');await drain();assert.equal(h.element('download-runtime-timeline').hidden,false,change);
 }
});
test('cancel is idempotent, uncertain retry preserves identity but cannot restore old report',async()=>{
 const f=await ready(),{h,s,r}=f,poll=deferred(),cancel=deferred();h.fetchWith(url=>url.endsWith('/inspect-runtime')?ok({operationId:'timeline-op'}):url.endsWith('/cancel')?cancel.promise:url==='/api/operations/timeline-op'?poll.promise:ok(s));h.click('inspect-runtime');await settle();h.click('cancel-operation');h.click('cancel-operation');await settle();assert.equal(h.posts().length,2);cancel.resolve(ok({}));poll.resolve(ok(terminal(s,r)));await drain();assert.equal(h.element('download-runtime-timeline').hidden,true);
 const other=await ready();other.h.fetchWith(()=>rejected());other.h.click('inspect-runtime');await drain();assert.equal(other.h.app.getPending().uncertain,true);const body=other.h.posts()[0].options.body;successful(other);other.h.click('retry-operation');await drain();assert.equal(other.h.posts()[1].options.body,body);assert.equal(other.h.element('download-runtime-timeline').hidden,true);other.h.click('inspect-runtime');await drain();assert.equal(other.h.element('download-runtime-timeline').hidden,false);
});
test('explicit WAV load refuses hash/framing mismatch and dismiss aborts late verified bytes without enabling seek',async()=>{
 for(const change of ['hash','length','dismiss','pagehide','popstate']) {
  const f=await ready(),{h,bytes}=f;await inspect(f);h.click('runtime-event-1');const late=deferred();h.fetchWith(()=>late.promise);h.click('load-runtime-wav');h.click('load-runtime-wav');await settle();const old=h.element('seek-runtime-event');
  if(change==='dismiss')h.click('dismiss-runtime-timeline');if(['pagehide','popstate'].includes(change))h.emitWindow(change);
  const modified=bytes.slice();if(change==='hash')modified[20]=5;const response=wavResponse(modified);if(change==='length')response.headers.get=name=>name==='Content-Length'?'12':null;late.resolve(response);await drain();old.click();h.click('download-runtime-wav');assert.equal(h.urls.length,0,change);assert.equal(h.anchors.length,0,change);assert.equal(h.element('audio-player').playCount,0,change);assert.equal(h.element('audio-player').currentTime,0,change);
 }
});
test('page return and reinspection replace stale event closures; no nested interactive controls',async()=>{
 const f=await ready(),{h}=f;await inspect(f);const old=h.element('runtime-event-1');h.emitWindow('pagehide');h.emitWindow('pageshow',{persisted:false});await inspect(f);old.click();assert.match(texts(h.element('runtime-event-heading')),/选择一个事件/);h.click('runtime-event-1');assert.match(texts(h.element('runtime-event-heading')),/切换 #1/);
 const check=element=>{if(['button','a','select','input'].includes(element.tag))assert.equal(element.querySelectorAll('button,a,select,input').length,0);for(const child of element.children)check(child);};check(h.element('runtime-timeline-report'));
 const html=await readFile(new URL('../web/index.html',import.meta.url),'utf8');assert.match(html,/不是音源波形坐标/);assert.match(html,/runtime_timeline.css/);
});

test('cold reopen finishes saved and discovered inspection bookkeeping without restoring report or locking controls',async()=>{
 for(const savedPointer of [false,true]) {
  const {s,r,bytes}=fixture();const locked={...s,locked:true,operationId:'timeline-op'};let sessionReads=0;
  const stored=[['bugu.editor.session',s.id]];
  if(savedPointer)stored.push(['bugu.editor.pending',JSON.stringify({kind:'inspect-runtime',serverInstanceId:'launch',requestId:'retained-request',path:'/api/sessions/session/inspect-runtime',body:{requestId:'retained-request',expectedRevision:2,artifactId:'artifact',expectedSourceSha256:sourceHash,expectedPolicySha256:policyHash},operationId:'timeline-op',phase:'inspect',cancellable:true,cancelRequested:false,uncertain:false})]);
  const h=await harness({stored,network:async(url)=>url==='/api/bootstrap'?ok({projects:[],recipes:[],capabilities:{explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,runtimeTimelineV1:true},limits:{}}):url==='/api/recovery'?ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}):url==='/api/sessions/session'?ok(++sessionReads===1?locked:s):url==='/api/operations/timeline-op'?ok(terminal(s,r)):url.endsWith('/inspect-runtime')?ok({operationId:'timeline-op'}):url==='/api/artifacts/artifact'?wavResponse(bytes):rejected()});
  await drain();assert.equal(h.app.getPending(),null);assert.equal(h.app.getSession().locked,false);assert.equal(h.app.getTimeline(),null);assert.equal(h.element('inspect-runtime').disabled,false);assert.equal(h.urls.length,0);h.click('inspect-runtime');await drain();assert.equal(h.element('download-runtime-timeline').hidden,false);
 }
});

// Cold network bootstrap reproduces enabled capabilities from the ten-pin native launch.
// WAV preparation/media/graph controllers are out-of-scope non-native stubs in this harness.
test('cold network bootstrap with WAV preparation enabled still admits the timeline workflow',async()=>{
 const {s,r,bytes}=fixture();const capabilities={explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,runtimeTimelineV1:true,wavPreparationV1:true,sourceAuditionV1:true,mediaCatalogV3:true,mediaUpdateV3:true,graphCheckpointV3:true,draftAuditionV3:true,stemProjectPreflightV1:true,stemProjectCreateV3:true,initialLive:true};
 const h=await harness({network:async(url)=>url==='/api/bootstrap'?ok({projects:[],recipes:[],capabilities,limits:{wavBytes:8388608}}):url==='/api/recovery'?ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}):url==='/api/sessions/session'?ok(s):url==='/api/operations/timeline-op'?ok(terminal(s,r)):url.endsWith('/inspect-runtime')?ok({operationId:'timeline-op'}):url==='/api/artifacts/artifact'?wavResponse(bytes):rejected()});
 h.app.setSession(s);assert.equal(h.element('inspect-runtime').disabled,false,texts(h.element('notice-text')));h.click('inspect-runtime');await drain();assert.equal(h.element('download-runtime-timeline').hidden,false,texts(h.element('notice-text')));assert.equal(h.element('audio-player').playCount,0);assert.equal(h.anchors.length,0);
});
