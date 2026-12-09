import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
// Production app plus production route component DOM/network intent; not layout or native audio evidence.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { webcrypto } from 'node:crypto';
import { isBuildQualityReview } from '../quality_contract.ts';
import { LivePlayer } from '../web/live.ts';
import { canResubmitPending } from '../web/recovery.ts';

const html = await readFile(new URL('../web/index.html', import.meta.url), 'utf8');
class Element {
  constructor(tag='div') { this.tag=tag; this.children=[]; this.hidden=false; this.disabled=false; this._value=null; this.dataset={}; this.attributes=new Map(); this.events=new Map(); this.classList={add(){},remove(){},toggle(){}}; this.style={setProperty(){}}; this.paused=true; this.currentTime=0; }
  get value() { return this._value ?? (this.tag==='select' ? this.children[0]?.value ?? '' : ''); }
  set value(value) { this._value=this.tag==='select' && !this.children.some(x=>x.value===value) ? '' : value; }
  get options() { return this.children; }
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children=children; this._value=null; }
  addEventListener(type,handler,options={}) { const list=this.events.get(type)??[]; list.push({handler,once:options.once}); this.events.set(type,list); }
  emit(type,extra={}) { for(const listener of [...this.events.get(type)??[]]) { if(listener.once)this.events.set(type,this.events.get(type).filter(x=>x!==listener)); listener.handler({type,target:this,preventDefault(){},...extra}); } }
  dispatchEvent(event) { this.emit(event.type,event); return true; }
  querySelectorAll(selector) { return this.children.flatMap(child=>[...(selector.split(',').includes(child.tag)?[child]:[]),...child.querySelectorAll(selector)]); }
  setAttribute(name,value) { this.attributes.set(name,value); }
  removeAttribute(name) { this.attributes.delete(name); if(name==='src')this.src=''; }
  getAttribute(name) { return name==='src'?this.src||null:this.attributes.get(name)??null; }
  setCustomValidity(message) { this.validationMessage=message; }
  click() { this.clicked=true; this.emit('click'); } reportValidity() {} pause() { this.paused=true; } load() {} focus() {} select() {}
  showModal() { this.open=true; } close() { this.open=false; this.emit('close'); }
}
class Option extends Element { constructor(text,value) { super('option'); this.textContent=text; this.value=value; } }
const strip = text => stripTypeScriptTypes(text,{mode:'strip'}).replace(/^import .*;\s*$/gm,'').replace(/^export /gm,'');
const appSource=strip(await readFile(new URL('../web/app.ts',import.meta.url),'utf8')).replace('void initialize();',`globalThis.app={initialize,setSession,render,loadRuntimeExport,runtimeBinding,destroyRoute:()=>routeAudition.destroy(),routeSelection:()=>routeAudition.selection(),loadAudio,isAudioCurrent,submitPending,cancelOperation,getPending:()=>pending,getSession:()=>session,busy:value=>{loading=value;render();},forgetRecovery:()=>{recovery=null;recoveryUnavailable=true;}};`);
const ok=value=>({ok:true,json:async()=>value});
const rejected=(status=503)=>({ok:false,status,json:async()=>({error:{code:'unavailable',message:'Unavailable.'}})});
const settle=()=>new Promise(resolve=>setTimeout(resolve,0));
function deferred() { let resolve; const promise=new Promise(done=>{resolve=done;}); return {promise,resolve}; }
const sourceHash='b'.repeat(64), policyHash='c'.repeat(64);
function graphSession(overrides={}) {
 return {id:'session',projectName:'Graph',revision:2,actionCount:1,generation:0,locked:false,saved:true,artifact:null,validation:{status:'not_run'},
 draft:{schema:'bugu.sme.web-draft/v3',dirty:false,document_revision:2,draft_sha256:sourceHash,base_project_sha256:'a'.repeat(64),policy_sha256:policyHash,authority_sha256:'a'.repeat(64),script_sha256:'d'.repeat(64),provenance_sha256:'e'.repeat(64),route_binding_sha256:'f'.repeat(64),can_undo:true,can_redo:true,
 states:['start','middle','end'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,gain_db:-10}]})),
 edges:[{id:'first',from:'start',to:'middle'},{id:'last',from:'middle',to:'end'},{id:'shortcut',from:'start',to:'end'}],initial_state:'start',route:{state_ids:['start','middle','end'],edge_ids:['first','last']}},...overrides};
}
async function harness({capabilities={},stored=[],restoreSession=null}={}) {
 const elements=new Map();
 for(const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g))elements.set(match[2],new Element(match[1]));
 const find=id=>{ for(const root of elements.values()){if(root.id===id)return root; const found=root.querySelectorAll('button,select,option,input,p,div,ol,li,label,span,section,h2,h3,strong,form').find(x=>x.id===id);if(found)return found;} return elements.get(id); };
 const requests=[],values=new Map(stored),windowEvents=new Element(),urls=[],revoked=[],blobs=[]; let id=0;
 let recoveryRead=async()=>ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}),fetchOther=async()=>rejected();
 const bootstrap={projects:[],recipes:[],capabilities:{explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,buildQualityV1:true,runtimeBundleExportV3:true,maxActions:15,maxGenerations:8,...capabilities},limits:{}};
 class LocalURL extends URL { static createObjectURL(blob){blobs.push(blob);const url=`blob:verified-${urls.length}`;urls.push(url);return url;} static revokeObjectURL(url){revoked.push(url);} }
 const context=vm.createContext({isAuthoredTiming,isBuildQualityReview,mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:webcrypto.subtle},setTimeout,
 document:{getElementById:find,createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener:(...args)=>windowEvents.addEventListener(...args),setTimeout},history:{state:null,replaceState(){}},sessionStorage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value),removeItem:key=>values.delete(key)},
 fetch:async(url,options)=>{requests.push({url,options});if(url==='/api/bootstrap')return ok(bootstrap);if(url==='/api/recovery')return recoveryRead();if(restoreSession&&url===`/api/sessions/${restoreSession.id}`)return ok(restoreSession);return fetchOther(url,options);}});
 const routeSource=strip(await readFile(new URL('../web/route_audition.ts',import.meta.url),'utf8'));
 vm.runInContext(routeSource,context); vm.runInContext(appSource,context); await context.app.initialize();
 return {app:context.app,element:find,requests,values,bootstrap,urls,revoked,blobs,emitWindow:(...args)=>windowEvents.emit(...args),fetchWith:value=>{fetchOther=value;},recoveryWith:value=>{recoveryRead=value;},posts:()=>requests.filter(x=>x.options?.method==='POST'),click:id=>find(id).emit('click'),change(id,value){find(id).value=value;find(id).emit('change');}};
}
function custom(h) { h.change('route-audition-mode','custom'); }
function append(h,id) { const edge=h.element('route-audition-next').options.find(x=>x.textContent?.endsWith(` · ${id}`));assert.ok(edge,`No outgoing edge to ${id}`);h.change('route-audition-next',edge.value);h.element('route-audition-form').emit('submit'); }
const texts=e=>[e.textContent??'',...e.children.map(texts)].join(' ');


const zip=Uint8Array.from([80,75,3,4,0,0,0,0]);
const zipHash=Buffer.from(await webcrypto.subtle.digest('SHA-256',zip)).toString('hex');
function artifact(mode='default') {
 const custom=mode==='custom';
 return {id:`artifact-${mode}`,revision:2,bytes:12,sha256:'a'.repeat(64),mediaType:'audio/wav',
 routeAudition:{schema:'bugu.sme.route-audition/v1',mode,stateIds:custom?['start','end']:['start','middle','end'],edgeIds:custom?['shortcut']:['first','last'],sourceSha256:sourceHash,policySha256:policyHash,scriptSha256:'d'.repeat(64),provenanceSha256:'e'.repeat(64),routeBindingSha256:'f'.repeat(64),planSha256:'a'.repeat(64),stopAtFrame:96000}};
}
async function ready(mode='default') { const h=await harness(),s=graphSession({artifact:artifact(mode)});h.app.setSession(s);if(mode==='custom'){custom(h);append(h,'end');}return {h,s}; }

const metric=(state='measured',value=-12)=>({state,value:state==='measured'?value:null});
const stage=stage=>({available:true,stage,verdict:'pass',samplePeakDbfs:metric(),truePeakDbtp:metric(),rms:metric('measured',0.2),dc:metric('measured',0),lufs:metric('insufficient_duration'),loop:{state:'not_requested',start:null,end:null,seamExcess:null,slopeExcess:null,dcDifference:null},completedMeasurements:4,warnings:0,failures:0});
function review(s=graphSession({artifact:artifact()})) {
 const hash='a'.repeat(64);
 return {schema:'bugu.sme.build-quality/v1',sessionId:s.id,revision:s.revision,sourceSha256:sourceHash,policySha256:policyHash,authoritySha256:hash,artifactId:s.artifact.id,artifactSha256:hash,bundleSha256:hash,bankSha256:hash,bankContentHash:hash,bankBytes:1000,routeBindingSha256:'f'.repeat(64),rawReportSha256:hash,inspectorSha256:hash,ledgerSha256:null,profileId:'a'.repeat(16),bankGeneration:81,sourceGeneration:s.generation,scope:'stored_provenance_checked',mediaValidated:false,runtimePreviewed:false,storedMediaProvenanceChecked:true,profileBudget:{resident_limit_bytes:10000,max_bank_bytes:16000000,max_blob_bytes:1000000,max_chunk_bytes:1000000,max_table_records:1000,max_grid_entries:1000},summary:{sources:16,assignedSources:3,unassignedSources:13,warningStages:0,failureStages:0,unavailableStages:0},sounds:Array.from({length:16},(_,i)=>{
 const state=s.draft.states[i];return {soundId:state?`sound-${state.id}`:`sound-${i}`,nativeSoundId:i.toString(16).padStart(16,'0'),relativePath:`media/source-${i}.wav`,sourceSha256:hash,sourceBytes:1024,sourceQuality:'not_reported',assignments:state?[{stateId:state.id,stateName:state.name,segmentId:state.segment_id,layerId:state.layers[0].id,layerName:state.layers[0].name,gainDb:-10}]:[],storage:i%2?'streaming':'resident',authoredStorageDecision:null,frames:384000,channels:1,normalizedSha256:hash,mediaSha256:hash,blobBytes:512,chunkCount:1,seekEntryCount:1,codec:{kind:'pcm_f32le',version:1,preSkip:0,endTrim:0},import:{available:true,sourceSampleRate:44100,targetSampleRate:48000,srcAlgorithm:1,srcVersion:1,bypass:false,verdict:'pass'},normalized:stage('normalized'),encoded:stage('decoded_encoded')};})};
}
const terminal=(s,changes={})=>({id:'quality-op',sessionId:s.id,kind:'inspect-build',status:'succeeded',phase:'complete',cancellable:false,cancelRequested:false,receiptStatus:'persisted',diagnostics:[],buildQuality:review(s),...changes});
const drain=async()=>{for(let i=0;i<6;i++)await settle();};
function successful(h,s,result=terminal(s)) {h.fetchWith(url=>url.endsWith('/inspect-build')?ok({operationId:'quality-op'}):url==='/api/operations/quality-op'?ok(result):url==='/api/sessions/session'?ok(s):rejected());}

test('quality admission requires capability and clean saved matching ordinary/Cue Build',async()=>{
 for(const reason of ['capability','dirty','unsaved','no-wav','old-wav','wrong-route','v1','v2','stinger','sidechain','draft-audition']) {
  const {h,s}=await ready();
  if(reason==='capability')h.bootstrap.capabilities.buildQualityV1=false;
  if(reason==='dirty')s.draft.dirty=true;if(reason==='unsaved')s.saved=false;if(reason==='no-wav')s.artifact=null;
  if(reason==='old-wav')s.artifact.revision--;if(reason==='wrong-route')s.artifact=artifact('custom');
  if(reason==='v1'||reason==='v2')s.draft={...s.draft,schema:`bugu.sme.web-draft/${reason}`,scenes:[]};
  if(reason==='draft-audition')s.artifact.draftAudition={schema:'bugu.sme.draft-audition/v1'};
  if(reason==='stinger')s.draft.stinger_overlay={definition:'{}'};if(reason==='sidechain')s.draft.fixed_sidechain={definition:'{}'};
  h.app.setSession(s);assert.equal(h.element('inspect-build').disabled,true,reason);h.click('inspect-build');await settle();assert.equal(h.posts().length,0,reason);
 }
 for(const cue of [false,true]) {const {h,s}=await ready();if(cue)s.draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',states:[]};h.app.setSession(s);assert.equal(h.element('inspect-build').disabled,false);}
});
test('repeated inspection submits exact request once; verified result lists all16 including unused, no auto download',async()=>{
 for(const mode of ['default','custom']) {
  const {h,s}=await ready(mode),before=JSON.stringify(s);successful(h,s);h.element('audio-player').paused=false;
  h.click('inspect-build');h.click('inspect-build');await drain();
  assert.equal(h.posts().length,1);assert.deepEqual(JSON.parse(h.posts()[0].options.body),{requestId:'request-1',expectedRevision:2,artifactId:`artifact-${mode}`,expectedSourceSha256:sourceHash,expectedPolicySha256:policyHash});
  assert.equal(JSON.stringify(s),before);assert.equal(h.element('audio-player').paused,false);assert.equal(h.urls.length,0);
  assert.equal(h.element('download-build-quality').hidden,false,texts(h.element('notice-text')));
  assert.equal(h.element('build-quality-report').children.filter(x=>x.tag==='details').length,16);
  const text=texts(h.element('build-quality-report'));assert.match(text,/未分配音源/);assert.match(text,/时长不足/);assert.doesNotMatch(text,/0 LUFS/);assert.match(text,/Normalized/);assert.match(text,/Encoded/);assert.match(text,/44100 → 48000/);assert.match(text,/状态 start.*轨道 start/);assert.match(text,/storage_decisions：不可用/);
  h.click('download-build-quality');assert.equal(h.urls.length,1);assert.deepEqual(JSON.parse(await h.blobs[0].text()),review(s));assert.equal(h.requests.some(x=>x.url.includes('/runtime-exports/')),false);
  assert.equal(h.element('download-runtime').hidden,true);h.click('dismiss-build-quality');assert.equal(h.revoked.length,1);assert.equal(h.element('build-quality-report').hidden,true);
 }
});
test('cancelled failed unpersisted and malformed result never shows JSON',async()=>{
 for(const failure of ['failed','cancelled','receipt','cancelRequested','session','revision','artifact','route','source','policy','authority','metrics','assignments','missing','duplicate','oversized']) {
  const {h,s}=await ready(),result=terminal(s);
  if(failure==='failed'||failure==='cancelled')result.status=failure;
  if(failure==='receipt')result.receiptStatus='failed';if(failure==='cancelRequested')result.cancelRequested=true;
  const field={session:'sessionId',revision:'revision',artifact:'artifactId',route:'routeBindingSha256',source:'sourceSha256',policy:'policySha256',authority:'authoritySha256'}[failure];if(field)result.buildQuality[field]=field==='revision'?3:'0'.repeat(64);
  if(failure==='metrics')result.buildQuality.sounds[0].normalized.lufs={state:'unavailable',value:0};
  if(failure==='assignments')result.buildQuality.sounds[0].assignments[0].gainDb=-99;
  if(failure==='missing')result.buildQuality.sounds.pop();if(failure==='duplicate')result.buildQuality.sounds[1]=result.buildQuality.sounds[0];
  if(failure==='oversized')result.buildQuality.sounds[0].relativePath='x'.repeat(90000);
  successful(h,s,result);h.click('inspect-build');await drain();assert.equal(h.element('download-build-quality').hidden,true,failure);assert.equal(h.urls.length,0,failure);
 }
});
test('ready reviews retire on complete document artifact route capability and page lifetime changes',async()=>{
 for(const change of ['source','policy','proof','artifact','revision','session','route','capability','close','pagehide','new-build','edit']) {
  const {h,s}=await ready();successful(h,s);h.click('inspect-build');await drain();h.click('download-build-quality');assert.equal(h.urls.length,1);
  if(change==='source')s.draft.draft_sha256='0'.repeat(64);if(change==='policy')s.draft.policy_sha256='0'.repeat(64);
  if(change==='proof')s.artifact.routeAudition.routeBindingSha256='0'.repeat(64);if(change==='artifact')s.artifact.id='new';if(change==='revision')s.revision++;if(change==='session')s.id='new';
  if(change==='capability')h.bootstrap.capabilities.buildQualityV1=false;if(change==='edit')s.draft.dirty=true;
  if(change==='route')custom(h);else if(change==='close')h.click('close-project');else if(change==='pagehide')h.emitWindow('pagehide');else if(change==='new-build')h.click('build');else h.app.setSession(s);
  await settle();h.app.render();assert.equal(h.element('download-build-quality').hidden,true,change);assert.equal(h.revoked.length,1,change);
 }
});
test('late poll and late session refresh cannot resurrect dismissed or replaced reviews',async()=>{
 for(const stage of ['poll','refresh']) for(const change of ['dismiss','pagehide','session','revision','artifact','route','close']) {
  const {h,s}=await ready(),late=deferred();
  h.fetchWith(url=>url.endsWith('/inspect-build')?ok({operationId:'quality-op'}):url==='/api/operations/quality-op'?(stage==='poll'?late.promise:ok(terminal(s))):url==='/api/sessions/session'?(stage==='refresh'?late.promise:ok(s)):rejected());
  h.click('inspect-build');await settle();
  if(change==='dismiss')h.click('dismiss-build-quality');if(change==='pagehide')h.emitWindow('pagehide');if(change==='route'){s.draft.route={state_ids:['start','end'],edge_ids:['shortcut']};h.app.setSession(s);}if(change==='close'){assert.equal(h.element('close-project').disabled,true);h.click('dismiss-build-quality');h.click('close-project');}
  if(['session','revision','artifact'].includes(change))h.app.setSession({...s,...(change==='session'?{id:'new'}:change==='revision'?{revision:3}:{artifact:{...s.artifact,id:'new'}})});
  late.resolve(ok(stage==='poll'?terminal(s):s));await drain();assert.equal(h.element('download-build-quality').hidden,true,`${stage}/${change}`);assert.equal(h.urls.length,0);
 }
});
test('uncertain retry retains request identity, cancellation is idempotent and suppresses success',async()=>{
 const {h,s}=await ready();h.fetchWith(()=>rejected());h.click('inspect-build');await settle();const first=JSON.parse(h.posts()[0].options.body);assert.equal(h.app.getPending().uncertain,true);h.click('retry-operation');await settle();assert.deepEqual(JSON.parse(h.posts()[1].options.body),first);
 const next=await ready(),poll=deferred(),cancel=deferred();next.h.fetchWith(url=>url.endsWith('/inspect-build')?ok({operationId:'quality-op'}):url.endsWith('/cancel')?cancel.promise:url==='/api/operations/quality-op'?poll.promise:ok(next.s));
 next.h.click('inspect-build');await settle();next.h.click('cancel-operation');next.h.click('cancel-operation');await settle();assert.equal(next.h.posts().length,2);cancel.resolve(ok({}));poll.resolve(ok(terminal(next.s)));await drain();assert.equal(next.h.element('download-build-quality').hidden,true);
});
test('recovery refresh ownership prevents old request submission; support boundary text remains explicit',async()=>{
 const {h,s}=await ready(),recovery=deferred();h.app.forgetRecovery();h.recoveryWith(()=>recovery.promise);h.click('inspect-build');h.app.setSession({...s,id:'new'});recovery.resolve(ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));await drain();assert.equal(h.posts().length,0);
 assert.match(html,/media_validated: false/);assert.match(html,/runtime_previewed: false/);assert.match(html,/最终混音 WAV/);assert.match(html,/实际听感/);
});
test('warning issue names and unavailable source metrics remain explicit without auto changes',async()=>{
 const {h,s}=await ready(),result=terminal(s),report=result.buildQuality;
 report.sounds[0].normalized.warnings=128;report.sounds[0].normalized.verdict='warn';report.summary.warningStages=1;
 report.sounds[1].encoded={available:false,stage:'decoded_encoded',verdict:null,samplePeakDbfs:metric('unavailable'),truePeakDbtp:metric('unavailable'),rms:metric('unavailable'),dc:metric('unavailable'),lufs:metric('unavailable'),loop:{state:'unavailable',start:null,end:null,seamExcess:null,slopeExcess:null,dcDifference:null},completedMeasurements:0,warnings:0,failures:0};report.summary.unavailableStages=1;
 successful(h,s,result);h.click('inspect-build');await drain();const text=texts(h.element('build-quality-report'));
 assert.match(text,/128 \(响度不可用\)/);assert.match(text,/原始 source quality：未报告/);assert.match(text,/Bank generation 81 · 保存源 generation 0/);assert.match(text,/该阶段不可用/);assert.doesNotMatch(text,/0 LUFS/);assert.equal(h.posts().length,1);
});
test('disconnect retires an in-flight review; retry can finish bookkeeping but never resurrect report',async()=>{
 const {h,s}=await ready();h.fetchWith(url=>url.endsWith('/inspect-build')?ok({operationId:'quality-op'}):rejected());h.click('inspect-build');await drain();assert.equal(h.app.getPending().uncertain,true);assert.equal(h.element('download-build-quality').hidden,true);
 successful(h,s);h.click('retry-operation');await drain();assert.equal(h.element('download-build-quality').hidden,true);assert.equal(h.urls.length,0);
});
