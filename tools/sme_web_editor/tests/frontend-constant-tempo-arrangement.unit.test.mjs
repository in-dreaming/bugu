import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
// Synthetic production app/component DOM and network ownership tests. Not browser, native PCM or layout qualification.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { webcrypto } from 'node:crypto';
import { constantTempoFacts, sameConstantTempo } from '../constant_tempo.ts';
import { LivePlayer } from '../web/live.ts';
import { canResubmitPending } from '../web/recovery.ts';

const html = await readFile(new URL('../web/index.html', import.meta.url), 'utf8');
class Element {
  constructor(tag='div') { this.tag=tag; this.children=[]; this.hidden=false; this.disabled=false; this._value=null; this.dataset={}; this.attributes=new Map(); this.events=new Map(); this.classList={add(){},remove(){},toggle(){}}; this.style={setProperty(){}}; this.paused=true; this.playCount=0; this.currentTime=0; }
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
  reportValidity() {} pause() { this.paused=true; } play() { this.playCount++; this.paused=false; return Promise.resolve(); } load() {} focus() {} select() {}
  showModal() { this.open=true; } close() { this.open=false; this.emit('close'); }
}
class Option extends Element { constructor(text,value) { super('option'); this.textContent=text; this.value=value; } }
const strip = text => stripTypeScriptTypes(text,{mode:'strip'}).replace(/^import .*;\s*$/gm,'').replace(/^export /gm,'');
const appSource=strip(await readFile(new URL('../web/app.ts',import.meta.url),'utf8')).replace('void initialize();',`globalThis.app={initialize,setSession,render,destroyRoute:()=>routeAudition.destroy(),routeSelection:()=>routeAudition.selection(),loadAudio,isAudioCurrent,isBusy,submitPending,cancelOperation,getPending:()=>pending,getSession:()=>session,finishOperation,refreshRecovery,startOperation,sendCommand,prepBusy:value=>{setPreparationBusy(value);render();},busy:value=>{loading=value;render();},forgetRecovery:()=>{recovery=null;recoveryUnavailable=true;}};`);
const ok=value=>({ok:true,json:async()=>value});
const rejected=(status=503)=>({ok:false,status,json:async()=>({error:{code:'unavailable',message:'Unavailable.'}})});
const settle=()=>new Promise(resolve=>setTimeout(resolve,0));
// A bounded guard, not a presumed count of event-loop turns. The production
// operation stays busy through the independently asynchronous WebCrypto load.
async function waitFor(predicate,label) {
 const deadline=performance.now()+15000;
 while(!predicate()) { assert.ok(performance.now()<deadline, label); await settle(); }
}
function deferred() { let resolve; const promise=new Promise(done=>{resolve=done;}); return {promise,resolve}; }
const sourceHash='b'.repeat(64), policyHash='c'.repeat(64);
let preparationBusy=false;
function graphSession(overrides={}) {
 return {id:'session',projectName:'Graph',projectId:'project',revision:2,actionCount:1,generation:0,locked:false,saved:true,artifact:null,validation:{status:'not_run'},
 draft:{schema:'bugu.sme.web-draft/v3',dirty:false,source_dirty:false,history_dirty:false,saved_revision:2,generation:0,authority_sha256:'9'.repeat(64),plan_sha256:'8'.repeat(64),document_revision:2,draft_sha256:sourceHash,base_project_sha256:'a'.repeat(64),policy_sha256:policyHash,script_sha256:'d'.repeat(64),provenance_sha256:'e'.repeat(64),route_binding_sha256:'f'.repeat(64),can_undo:true,can_redo:true,
 states:['start','middle','end'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,gain_db:-10}]})),
 edges:[{id:'first',from:'start',to:'middle'},{id:'last',from:'middle',to:'end'},{id:'shortcut',from:'start',to:'end'}],initial_state:'start',route:{state_ids:['start','middle','end'],edge_ids:['first','last']}},...overrides};
}
async function harness({capabilities={},stored=[],restoreSession=null,digest=null}={}) {
 preparationBusy=false;
 const elements=new Map();
 for(const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g))elements.set(match[2],new Element(match[1]));
 const find=id=>{ for(const root of elements.values()){if(root.id===id)return root; const found=root.querySelectorAll('button,select,option,input,p,div,ol,li,label,span,section,h2,h3,strong,form').find(x=>x.id===id);if(found)return found;} return elements.get(id); };
 const requests=[],values=new Map(stored),windowEvents=new Element(),urls=[],revoked=[]; let id=0,preparationContext,canvas;
 let recoveryRead=async()=>ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}),fetchOther=async()=>rejected();
 const bootstrap={projects:[],recipes:[],capabilities:{wavPreparationV1:true,draftAuditionV3:true,portableProjectExportV3:true,explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,maxActions:15,maxGenerations:8,...capabilities},limits:{}};
 class LocalURL extends URL { static createObjectURL(){const url=`blob:verified-${urls.length}`;urls.push(url);return url;} static revokeObjectURL(url){revoked.push(url);} }
 const context=vm.createContext({isAuthoredTiming,setPreparationBusy:value=>{preparationBusy=value;},mountWavPreparation:options=>{preparationContext=options.context;return {update(){},busy:()=>preparationBusy,isOpen:()=>false};},mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:(root,model,callbacks)=>{canvas={model,callbacks};return {update(model){canvas.model=model;},destroy(){}};},sameConstantTempo,LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:digest?{digest}:webcrypto.subtle},setTimeout,
 document:{getElementById:find,createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener:(...args)=>windowEvents.addEventListener(...args),setTimeout},history:{state:null,replaceState(){}},sessionStorage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value),removeItem:key=>values.delete(key)},
 fetch:async(url,options)=>{requests.push({url,options});if(url==='/api/bootstrap')return ok(bootstrap);if(url==='/api/recovery')return recoveryRead();if(restoreSession&&url===`/api/sessions/${restoreSession.id}`)return ok(restoreSession);return fetchOther(url,options);}});
 const routeSource=strip(await readFile(new URL('../web/route_audition.ts',import.meta.url),'utf8'));
 vm.runInContext(routeSource,context); vm.runInContext(appSource,context); await context.app.initialize();
 return {canvas:()=>canvas,preparationContext:()=>preparationContext(),app:context.app,element:find,requests,values,bootstrap,urls,revoked,emitWindow:(...args)=>windowEvents.emit(...args),fetchWith:value=>{fetchOther=value;},recoveryWith:value=>{recoveryRead=value;},posts:()=>requests.filter(x=>x.options?.method==='POST'),click:id=>find(id).emit('click'),change(id,value){find(id).value=value;find(id).emit('change');}};
}
function custom(h) { h.change('route-audition-mode','custom'); }
function append(h,id) { const edge=h.element('route-audition-next').options.find(x=>x.textContent?.endsWith(` · ${id}`));assert.ok(edge,`No outgoing edge to ${id}`);h.change('route-audition-next',edge.value);h.element('route-audition-form').emit('submit'); }
const texts=e=>[e.textContent??'',...e.children.map(texts)].join(' ');

const wav=Uint8Array.from([82,73,70,70,4,0,0,0,87,65,86,69]);
const wavHash=Buffer.from(await webcrypto.subtle.digest('SHA-256',wav)).toString('hex');
const wavResponse=()=>({ok:true,status:200,headers:{get:name=>name==='Content-Length'?String(wav.length):null},body:{},arrayBuffer:async()=>wav.buffer.slice(0)});
const flush=async()=>{for(let i=0;i<6;i++)await settle();};
function draftArtifact(s,mode='default',ids=mode==='custom'?['start','end']:s.draft.route.state_ids) {
 const d=s.draft;
 return {id:'draft-wav',revision:s.revision,bytes:wav.length,sha256:wavHash,mediaType:'audio/wav',url:'/api/artifacts/draft-wav',
 routeAudition:{schema:'bugu.sme.route-audition/v1',mode,stateIds:[...ids],edgeIds:ids.slice(1).map((id,i)=>d.edges.find(e=>e.from===ids[i]&&e.to===id).id),sourceSha256:d.draft_sha256,policySha256:d.policy_sha256,scriptSha256:d.script_sha256,provenanceSha256:d.provenance_sha256,routeBindingSha256:d.route_binding_sha256,planSha256:d.plan_sha256,stopAtFrame:96000},
 draftAudition:{schema:'bugu.sme.draft-audition/v1',baseProjectSha256:d.base_project_sha256,authoritySha256:d.authority_sha256,savedRevision:d.saved_revision,documentRevision:d.document_revision,generation:d.generation,draftPlanSha256:d.plan_sha256,actionCount:s.actionCount,dirty:d.dirty,sourceDirty:d.source_dirty,historyDirty:d.history_dirty}};
}
function dirtySession(kind='source') {
 const s=graphSession({saved:false});s.draft.dirty=true;s.draft.history_dirty=true;s.draft.source_dirty=kind==='source';return s;
}
function receipt(a,extra={}) {return {id:'draft-operation',kind:'draft-audition',status:'succeeded',phase:'complete',cancellable:false,cancelRequested:false,sessionId:'session',session:graphSession({artifact:a}),artifact:a,finishedAt:'2026-11-06T01:00:00Z',receiptStatus:'persisted',diagnostics:[],...extra};}
async function audition({s=graphSession(),mode='default',outcome={},authority=null,a=draftArtifact(s,mode),audio=null,digest=null}={}) {
 const h=await harness({digest}),poll=deferred();h.app.setSession(s);if(mode==='custom'){custom(h);append(h,'end');}
 const current=authority||{...s,artifact:a};
 h.fetchWith(async url=>url==='/api/sessions/session/draft-audition'?ok({operationId:'draft-operation'}):url==='/api/operations/draft-operation'?poll.promise:url==='/api/sessions/session'?ok(current):url.startsWith('/api/artifacts/')?audio?audio.promise:wavResponse():rejected());
 h.click('draft-audition');await waitFor(()=>h.requests.some(x=>x.url==='/api/operations/draft-operation'),'draft audition did not begin polling');
 return {h,poll,a,current,complete:async()=>{
  poll.resolve(ok(receipt(a,{session:{...s,artifact:a},...outcome})));
  await waitFor(()=>!h.app.isBusy(),'draft audition did not finish verification or retirement');
 }};
}


function tempoSession(bpm=125) {
 const s=dirtySession(),d=s.draft;
 d.constant_tempo=constantTempoFacts(bpm);d.constant_tempo_edit={schema:'bugu.sme.constant-tempo-edit/v1'};
 d.author_layout={schema:'bugu.sme.canvas-layout/v1',positions:[]};d.initial_state_edit={schema:'bugu.sme.initial-state-edit/v1'};
 d.layer_sound_swap={schema:'bugu.sme.layer-sound-swap/v1',different_states:true};
 d.layer_gain_edit={schema:'bugu.sme.layer-gain-edit/v1',min_db:-60,max_db:0,step_db:1};
 d.layer_membership_edit={schema:'bugu.sme.layer-membership-edit/v1',min_tracks:1,max_tracks:4,max_total_tracks:16,available_sound_ids:Array.from({length:13},(_,i)=>`available-${i}`)};
 return s;
}
const forms=(h,id)=>h.element(id).querySelectorAll('form');
const form=(h,id,kind)=>forms(h,id).find(f=>f.dataset.command===kind);
const postAction=h=>JSON.parse(h.posts()[0].options.body).action;

test('each frozen BPM advertises real arrangement and audition controls only with the exact native marker',async()=>{
 for(const bpm of [120,125,128,144,150]){
  const h=await harness(),s=tempoSession(bpm);h.app.setSession(s);
  assert.equal(h.canvas().model.disabled,false);assert.equal(h.canvas().model.layoutEditable,true);
  assert.ok(form(h,'graph-structure','split-state'));assert.ok(form(h,'graph-structure','merge-state'));
  assert.ok(form(h,'graph-structure','add-edge'));assert.ok(form(h,'graph-structure','remove-edge'));
  assert.ok(form(h,'graph-structure','set-initial-state'));assert.ok(form(h,'graph-structure','swap-layer-sounds'));
  assert.ok(form(h,'graph-states','add-layer'));assert.equal(h.element('draft-audition').disabled,false);
  assert.equal(h.element('media-update-project').hidden,true);assert.equal(h.element('checkpoint-project').hidden,false);assert.equal(h.element('checkpoint-project').disabled,true);assert.equal(h.element('live-controls').hidden,true);
  assert.equal(h.posts().length,0);
 }
});
test('legacy drafts and malformed/wrong-profile markers fail closed while retaining gain/history',async()=>{
 for(const change of [d=>delete d.constant_tempo_edit,d=>d.constant_tempo_edit=null,d=>d.constant_tempo_edit={},d=>d.constant_tempo_edit={schema:'wrong'},d=>d.constant_tempo_edit.extra=true,d=>delete d.constant_tempo,d=>d.constant_tempo.bpm=121,d=>d.constant_tempo.loop_frames++,d=>d.cue_timing={states:[]}]){
  const h=await harness(),s=tempoSession();change(s.draft);h.app.setSession(s);
  assert.equal(h.canvas().model.disabled,true);assert.equal(h.canvas().model.layoutEditable,false);
  assert.equal(forms(h,'graph-structure').length,0);assert.equal(h.element('draft-audition').disabled,true);
  h.click('draft-audition');await h.app.sendCommand({type:'add-edge'});await settle();assert.equal(h.posts().length,0);
  assert.ok(form(h,'graph-states','set-layer-gain'));h.click('undo');await settle();assert.equal(postAction(h).type,'undo');
 }
});
test('actual optional capabilities govern membership, initial state and layout independently',async()=>{
 for(const field of ['author_layout','initial_state_edit','layer_membership_edit','layer_sound_swap']){
  const h=await harness(),s=tempoSession();delete s.draft[field];h.app.setSession(s);
  assert.equal(h.canvas().model.disabled,false);assert.equal(h.canvas().model.layoutEditable,field!=='author_layout');
  assert.equal(Boolean(form(h,'graph-states','add-layer')),field!=='layer_membership_edit');
  assert.equal(Boolean(form(h,'graph-structure','set-initial-state')),field!=='initial_state_edit');
  assert.equal(h.element('graph-sound-swap-a').dataset.structuralBlocked,String(field==='layer_sound_swap'));
 }
});
test('real canvas callbacks and edge/membership forms submit source-bound commands without optimistic mutation',async()=>{
 for(const kind of ['position','retarget','add-edge','add-layer','swap']){
  const h=await harness(),s=tempoSession();h.app.setSession(s);const before=JSON.stringify(s);
  if(kind==='position')await h.canvas().callbacks.moveNode('start',120,200);
  if(kind==='retarget')await h.canvas().callbacks.retarget('shortcut','middle','start');
  if(kind==='add-edge'){h.element('add-edge-id').value='back';h.change('add-edge-from','end');h.change('add-edge-to','start');form(h,'graph-structure','add-edge').emit('submit');}
  if(kind==='add-layer'){h.element('graph-add-layer-id-0').value='new-layer';h.element('graph-add-layer-id-0').emit('input');h.change('graph-add-layer-sound-0','available-0');form(h,'graph-states','add-layer').emit('submit');}
  if(kind==='swap'){h.change('graph-sound-swap-a','layer-start');h.change('graph-sound-swap-b','layer-middle');form(h,'graph-structure','swap-layer-sounds').emit('submit');}
  await settle();assert.equal(h.posts().length,1,kind);assert.equal(postAction(h).expectedSourceSha256,sourceHash);assert.equal(postAction(h).expectedPolicySha256,policyHash);assert.equal(JSON.stringify(s),before);
 }
});
test('initial-state cancel/repeat and stale forms or queued commands never escape ownership',async()=>{
 for(const change of ['cancel','navigation','revision','marker','repeat']){
  const h=await harness(),s=tempoSession();s.draft.edges.push({id:'back',from:'end',to:'start'});h.app.setSession(s);
  const f=form(h,'graph-structure','set-initial-state');h.change('initial-state-target','end');
  if(change==='cancel')f.querySelectorAll('button').find(b=>b.type==='button').emit('click');
  if(change==='navigation')h.app.setSession({...structuredClone(s),id:'other'});
  if(change==='revision')h.app.setSession({...structuredClone(s),revision:3});
  if(change==='marker')delete s.draft.constant_tempo_edit;
  f.emit('submit');f.emit('submit');await settle();assert.equal(h.posts().length,change==='repeat'?1:0,change);
 }
 for(const change of ['navigation','revision']){
  const h=await harness(),s=tempoSession();h.app.setSession(s);const recovery=deferred();h.recoveryWith(()=>recovery.promise);h.app.forgetRecovery();
  void h.canvas().callbacks.moveNode('start',120,200);h.app.setSession({...structuredClone(s),...(change==='navigation'?{id:'other'}:{revision:3})});
  recovery.resolve(ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));await flush();assert.equal(h.posts().length,0);
 }
});
test('bootstrap, busy and action/generation limits still block real arrangement callbacks',async()=>{
 for(const reason of ['capability','busy','actions','generations']){
  const h=await harness({capabilities:{explicitGraphV3:reason!=='capability'}}),s=tempoSession();
  if(reason==='actions')s.actionCount=15;if(reason==='generations')s.generation=8;h.app.setSession(s);if(reason==='busy')h.app.busy(true);
  assert.equal(h.canvas().model.disabled,true);await h.canvas().callbacks.moveNode('start',1,2);await settle();assert.equal(h.posts().length,0);
 }
});
test('constant current-draft audition binds exact plan and route, clears stale audio, and never auto-plays',async()=>{
 for(const mode of ['default','custom']){
  const s=tempoSession(),a=draftArtifact(s,mode);a.constantTempo=s.draft.constant_tempo;
  const run=await audition({s,mode,a});const {h}=run;h.click('draft-audition');await settle();assert.equal(h.posts().length,1);
  const request=JSON.parse(h.posts()[0].options.body);assert.equal(request.expectedPlanSha256,s.draft.plan_sha256);assert.equal(request.expectedDraftSha256,s.draft.draft_sha256);
  if(mode==='custom')assert.deepEqual(request.route.stateIds,['start','end']);
  await run.complete();assert.equal(h.app.isAudioCurrent(),true);assert.equal(h.element('audio-player').paused,true);assert.equal(h.element('audio-player').playCount,0);assert.equal(h.element('audio-player').src,h.urls[0]);assert.equal(h.urls.length,1);
  h.change('route-audition-mode',mode==='custom'?'default':'custom');assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.element('audio-player').getAttribute('src'),null);
 }
});
test('constant draft audition stays unavailable until delayed real WAV digest completes',{timeout:45000},async()=>{
 for(const mode of ['default','custom']) {
  const s=tempoSession(),a=draftArtifact(s,mode);a.constantTempo=s.draft.constant_tempo;
  const release=deferred();let digestCalls=0,verified=false;
  const run=await audition({s,a,mode,digest:async(...args)=>{
   digestCalls++;await release.promise;
   const hash=await webcrypto.subtle.digest(...args);verified=true;return hash;
  }}),{h}=run;
  const completion=run.complete();
  try {
   await waitFor(()=>digestCalls===1,'WAV digest not entered');
   // The old six-timer barrier can elapse while verification is still pending.
   await flush();
   assert.equal(verified,false,mode);assert.equal(h.app.isBusy(),true,mode);
   assert.equal(h.app.isAudioCurrent(),false,mode);assert.equal(h.element('audio-player').getAttribute('src'),null,mode);
   assert.equal(h.urls.length,0,mode);assert.equal(h.element('audio-player').playCount,0,mode);
  } finally { release.resolve();await completion; }
  assert.equal(verified,true,mode);assert.equal(digestCalls,1,mode);
  assert.equal(h.app.isAudioCurrent(),true,mode);assert.equal(h.urls.length,1,mode);
  assert.equal(h.element('audio-player').src,h.urls[0],mode);
  assert.equal(h.element('audio-player').paused,true,mode);assert.equal(h.element('audio-player').playCount,0,mode);
  h.change('route-audition-mode',mode==='custom'?'default':'custom');
  assert.equal(h.app.isAudioCurrent(),false,mode);assert.equal(h.element('audio-player').getAttribute('src'),null,mode);
  assert.deepEqual(h.revoked,h.urls,mode);
 }
});
test('constant draft audition cancellation, navigation and changed plan reject late results',async()=>{
 for(const change of ['cancel','navigation','plan']){
  const s=tempoSession(),a=draftArtifact(s);a.constantTempo=s.draft.constant_tempo;const run=await audition({s,a});
  if(change==='cancel')await run.h.app.cancelOperation();
  else {const next=structuredClone(s);if(change==='navigation')next.id='other';else next.draft.plan_sha256='7'.repeat(64);run.h.app.setSession(next);}
  await run.complete();assert.equal(run.h.app.isAudioCurrent(),false,change);assert.equal(run.h.element('audio-player').getAttribute('src'),null,change);assert.equal(run.h.urls.length,0,change);
 }
});

test('constant split, merge, remove-edge and remove-layer forms keep existing bounded semantics',async()=>{
 for(const kind of ['split-state','merge-state','remove-edge','remove-layer']){
  const h=await harness(),s=tempoSession();
  if(kind==='split-state'||kind==='remove-layer'){s.draft.states[0].layers.push({id:'extra',name:'Extra',sound_id:'available-0',sound_name:'Extra',gain_db:0});s.draft.layer_membership_edit.available_sound_ids.shift();}
  if(kind==='merge-state')s.draft.edges=s.draft.edges.filter(e=>e.id!=='shortcut');
  h.app.setSession(s);
  if(kind==='split-state'){h.element('split-new-state-id').value='branch';h.element('split-new-edge-id').value='branch-edge';h.change('split-layer-id','extra');}
  if(kind==='merge-state')h.change('merge-state-id','end');
  if(kind==='remove-edge')h.change('remove-edge-id','shortcut');
  if(kind==='remove-layer')h.element('graph-states').querySelectorAll('button').find(b=>b.dataset.command===kind&&b.dataset.layerId==='extra').emit('click');
  else form(h,'graph-structure',kind).emit('submit');
  await settle();assert.equal(h.posts().length,1,kind);assert.equal(postAction(h).type,kind);
 }
});
