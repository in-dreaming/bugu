import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
import {waitForUi,digestForUiTest,controlledDigestGate} from './ui-async-test-support.mjs';
import {sameConstantTempo,constantTempoFacts} from '../constant_tempo.ts';
// Synthetic production app/component DOM and network ownership tests. Not browser, native PCM or layout qualification.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { webcrypto } from 'node:crypto';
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
  reportValidity() {} pause() { this.paused=true; } load() {} focus() {} select() {}
  showModal() { this.open=true; } close() { this.open=false; this.emit('close'); }
}
class Option extends Element { constructor(text,value) { super('option'); this.textContent=text; this.value=value; } }
const strip = text => stripTypeScriptTypes(text,{mode:'strip'}).replace(/^import .*;\s*$/gm,'').replace(/^export /gm,'');
const appSource=strip(await readFile(new URL('../web/app.ts',import.meta.url),'utf8')).replace('void initialize();',`globalThis.app={initialize,setSession,render,destroyRoute:()=>routeAudition.destroy(),routeSelection:()=>routeAudition.selection(),loadAudio,isAudioCurrent,submitPending,cancelOperation,getPending:()=>pending,getSession:()=>session,finishOperation,refreshRecovery,startOperation,sendCommand,prepBusy:value=>{setPreparationBusy(value);render();},busy:value=>{loading=value;render();},forgetRecovery:()=>{recovery=null;recoveryUnavailable=true;}};`);
const ok=value=>({ok:true,json:async()=>value});
const rejected=(status=503)=>({ok:false,status,json:async()=>({error:{code:'unavailable',message:'Unavailable.'}})});
const settle=()=>new Promise(resolve=>setTimeout(resolve,0));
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
 const requests=[],values=new Map(stored),windowEvents=new Element(),urls=[],revoked=[]; let id=0,preparationContext;
 let recoveryRead=async()=>ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}),fetchOther=async()=>rejected();
 const bootstrap={projects:[],recipes:[],capabilities:{wavPreparationV1:true,draftAuditionV3:true,portableProjectExportV3:true,explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,maxActions:15,maxGenerations:8,...capabilities},limits:{}};
 class LocalURL extends URL { static createObjectURL(){const url=`blob:verified-${urls.length}`;urls.push(url);return url;} static revokeObjectURL(url){revoked.push(url);} }
 const context=vm.createContext({isAuthoredTiming,sameConstantTempo,setPreparationBusy:value=>{preparationBusy=value;},mountWavPreparation:options=>{preparationContext=options.context;return {update(){},busy:()=>preparationBusy,isOpen:()=>false};},mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:{digest:digest||digestForUiTest}},setTimeout,
 document:{getElementById:find,createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener:(...args)=>windowEvents.addEventListener(...args),setTimeout},history:{state:null,replaceState(){}},sessionStorage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value),removeItem:key=>values.delete(key)},
 fetch:async(url,options)=>{requests.push({url,options});if(url==='/api/bootstrap')return ok(bootstrap);if(url==='/api/recovery')return recoveryRead();if(restoreSession&&url===`/api/sessions/${restoreSession.id}`)return ok(restoreSession);return fetchOther(url,options);}});
 const routeSource=strip(await readFile(new URL('../web/route_audition.ts',import.meta.url),'utf8'));
 vm.runInContext(routeSource,context); vm.runInContext(appSource,context);
 if(digest)vm.runInContext('const originalWitnessLoadAudio=loadAudio;globalThis.witnessAudioTasks=[];globalThis.witnessAudioSettled=[];loadAudio=(...args)=>{const task=originalWitnessLoadAudio(...args);const state={done:false};witnessAudioTasks.push(task);witnessAudioSettled.push(state);task.then(()=>{state.done=true;},()=>{state.done=true;});return task;};',context);
 await context.app.initialize();
 return {audioTasks:()=>context.witnessAudioTasks??[],audioTasksSettled:()=>context.witnessAudioSettled?.every(x=>x.done)??true,preparationContext:()=>preparationContext(),app:context.app,element:find,requests,values,bootstrap,urls,revoked,emitWindow:(...args)=>windowEvents.emit(...args),fetchWith:value=>{fetchOther=value;},recoveryWith:value=>{recoveryRead=value;},posts:()=>requests.filter(x=>x.options?.method==='POST'),click:id=>find(id).emit('click'),change(id,value){find(id).value=value;find(id).emit('change');}};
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
async function audition({s=graphSession(),mode='default',outcome={},authority=null,a=draftArtifact(s,mode),audio=null,bookmarkName=null,capabilities={},digest=null}={}) {
 const h=await harness({capabilities,digest}),poll=deferred();h.app.setSession(s);if(mode==='custom'){custom(h);append(h,'end');}
 if(bookmarkName!==null){h.element('route-bookmark-name').value=bookmarkName;h.element('route-bookmark-form').emit('submit');}
 const current=authority||{...s,artifact:a};
 h.fetchWith(async url=>url==='/api/sessions/session/draft-audition'?ok({operationId:'draft-operation'}):url==='/api/operations/draft-operation'?poll.promise:url==='/api/sessions/session'?ok(current):url.startsWith('/api/artifacts/')?audio?audio.promise:wavResponse():rejected());
 h.click('draft-audition');await settle();
 return {h,poll,a,current,complete:async()=>{poll.resolve(ok(receipt(a,{session:{...s,artifact:a},...outcome})));await flush();}};
}

test('ordinary and Cue clean/source-dirty/history-only drafts audition independently with exact hashes and no Save As',async()=>{
 for(const state of ['clean','source','history'])for(const cue of [false,true])for(const mode of ['default','custom']){
  const h=await harness(),s=state==='clean'?graphSession():dirtySession(state);
  if(cue)s.draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',states:[{state:'start',segment:'segment-start',cue:'exit',tick:3001,frame:75025}]};
  s.actionCount=15;s.generation=s.draft.generation=8;h.app.setSession(s);if(mode==='custom'){custom(h);append(h,'end');}
  const before=JSON.stringify(s);assert.equal(h.element('draft-audition').disabled,false);assert.equal(h.element('build').disabled,state!=='clean');
  h.click('draft-audition');h.click('draft-audition');await settle();assert.equal(h.posts().length,1);
  const expected={expectedRevision:2,expectedDraftSha256:sourceHash,expectedPlanSha256:s.draft.plan_sha256,requestId:'request-1'};
  if(mode==='custom')expected.route={stateIds:['start','end'],expectedSourceSha256:sourceHash,expectedPolicySha256:policyHash};
  assert.equal(h.posts()[0].url,'/api/sessions/session/draft-audition');assert.deepEqual(JSON.parse(h.posts()[0].options.body),expected);assert.equal(JSON.stringify(s),before);
  assert.match(h.element('draft-audition-status').textContent,/不会消耗编辑动作或代数/);
 }
});

test('missing capability, legacy/composed projects, invalid identity, locked and preparation-download owners block audition',async()=>{
 for(const reason of ['missing','false','string','v1','v2','stinger','sidechain','hash','locked','preparation','busy']){
  const h=await harness({capabilities:{draftAuditionV3:reason==='missing'?undefined:reason==='false'?false:reason==='string'?'true':true}}),s=graphSession();
  if(['v1','v2'].includes(reason))s.draft={...s.draft,schema:`bugu.sme.web-draft/${reason}`,scenes:[]};
  if(reason==='stinger')s.draft.stinger_overlay={definition:'{}'};if(reason==='sidechain')s.draft.fixed_sidechain={definition:'{}'};if(reason==='hash')s.draft.plan_sha256='invalid';if(reason==='locked')s.locked=true;
  h.app.setSession(s);if(reason==='preparation')h.app.prepBusy(true);if(reason==='busy')h.app.busy(true);
  assert.equal(h.element('draft-audition').disabled,true,reason);h.click('draft-audition');await settle();assert.equal(h.posts().length,0,reason);
  if(reason==='preparation'){h.click('close-project');await settle();assert.equal(h.app.getSession().id,s.id);}
 }
});

test('queued recovery check cannot submit after full draft identity changes or close/reopen',async()=>{
 for(const field of ['id','revision','actionCount','saved','plan_sha256','authority_sha256','history_dirty','saved_revision','generation','close']){
  const h=await harness(),s=graphSession();h.app.setSession(s);const recovery=deferred();h.recoveryWith(()=>recovery.promise);h.app.forgetRecovery();h.click('draft-audition');h.click('draft-audition');
  const next=structuredClone(s);if(field==='close'){h.emitWindow('pagehide');h.app.setSession({...next,id:'other'});h.app.setSession(next);}else if(field==='id')next.id='other';else if(field==='revision'||field==='actionCount')next[field]++;else if(field==='saved')next.saved=false;else if(field==='generation')next.generation=next.draft.generation=1;else if(field==='history_dirty')next.draft[field]=true;else if(field==='saved_revision')next.draft[field]++;else next.draft[field]='7'.repeat(64);
  if(field!=='close')h.app.setSession(next);recovery.resolve(ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));await flush();assert.equal(h.posts().length,0,field);
 }
});

test('successful persisted draft audition loads without autoplay and cannot become saved export/Live authority even when clean',async()=>{
 for(const s of [graphSession(),dirtySession('source'),dirtySession('history')]){
  const run=await audition({s});await run.complete();const {h}=run;
  assert.equal(h.app.isAudioCurrent(),true);assert.equal(h.element('audio-player').paused,true);assert.equal(h.element('build').disabled,!s.saved);
  assert.match(h.element('audio-title').textContent,/当前草稿试听（未保存）/);assert.match(h.element('audio-revision').textContent,/不可导出或用于 Live/);
  assert.equal(h.element('export-project').disabled,true);assert.equal(h.element('live-play').disabled,true);h.click('export-project');h.click('live-play');await settle();assert.equal(h.posts().length,1);
  assert.equal(h.app.getSession().saved,s.saved);assert.deepEqual(h.app.getSession().draft,s.draft);
 }
});

test('cancel/failure/missing persisted receipt/mismatched operation never exposes draft WAV',async()=>{
 for(const outcome of [{status:'cancelled'},{status:'failed'},{receiptStatus:'failed'},{receiptStatus:'pending'},{receiptStatus:undefined},{kind:'build'},{id:'other'},{sessionId:'other'},{phase:'custody-unknown'},{phase:'saving-receipt'},{cancelRequested:true},{cancellable:true},{publication:{status:'unknown'}},{finishedAt:null},{finishedAt:'invalid'},{session:null}]){
  const run=await audition({outcome});await run.complete();assert.equal(run.h.app.isAudioCurrent(),false,JSON.stringify(outcome));assert.equal(run.h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0);
 }
});

test('every draft provenance field and authoritative snapshot must match before any WAV fetch',async()=>{
 for(const field of ['schema','baseProjectSha256','authoritySha256','savedRevision','documentRevision','generation','draftPlanSha256','actionCount','dirty','sourceDirty','historyDirty','missing-route','authority-copy']){
  const s=graphSession(),a=draftArtifact(s);let authority;
  if(field==='missing-route')delete a.routeAudition;else if(field==='authority-copy'){authority={...s,artifact:structuredClone(a)};authority.artifact.draftAudition.actionCount++;}else {const old=a.draftAudition[field];a.draftAudition[field]=typeof old==='boolean'?!old:typeof old==='number'?old+1:field==='schema'?'unknown':'0'.repeat(64);}
  const run=await audition({s,a,authority});await run.complete();assert.equal(run.h.app.isAudioCurrent(),false,field);assert.equal(run.h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0,field);
 }
});

test('late audio bytes are aborted and cannot install after route away/back, edit/undo/redo, history change, close/reopen, pagehide or server replacement',async()=>{
 for(const change of ['route','edit','undo','redo','history','close','pagehide','server']){
  const audio=deferred(),run=await audition({mode:'custom',audio});await run.complete();const {h}=run;
  const request=h.requests.find(x=>x.url.startsWith('/api/artifacts/'));assert.ok(request,change);
  if(change==='route'){h.click('route-audition-default');custom(h);append(h,'end');}
  else if(change==='close'){h.click('close-project');await settle();h.app.setSession(run.current);custom(h);append(h,'end');}
  else if(change==='pagehide')h.emitWindow('pagehide');
  else if(change==='server'){h.recoveryWith(async()=>ok({scope:'current-server',instanceId:'replacement',sessions:[],warnings:[],active:null}));await h.app.refreshRecovery();}
  else {const next=structuredClone(run.current);if(change==='history')next.draft.history_dirty=true;else {next.revision++;next.draft.document_revision++;next.draft.plan_sha256='4'.repeat(64);}h.app.setSession(next);}
  assert.equal(request.options.signal.aborted,true,change);audio.resolve(wavResponse());await flush();assert.equal(h.urls.length,0,change);assert.equal(h.app.isAudioCurrent(),false,change);
 }
});

test('pending audition and delayed authority refresh never overwrite a newer session or revision',async()=>{
 for(const stage of ['poll','refresh']){
  const run=await audition(),fresh=graphSession({id:'new-session'}),read=deferred();
  if(stage==='refresh'){run.h.fetchWith(url=>url==='/api/sessions/session'?read.promise:rejected());run.poll.resolve(ok(receipt(run.a)));await settle();}
  run.h.app.setSession(fresh);if(stage==='refresh')read.resolve(ok(run.current));else await run.complete();await flush();
  assert.equal(run.h.app.getSession().id,'new-session');assert.equal(run.h.app.isAudioCurrent(),false);assert.equal(run.h.urls.length,0);
 }
});

test('unknown exact draft retry preserves body and same-instance id but cannot auto-install restored audio',async()=>{
 for(const instance of ['launch','old-launch',undefined]){
  const s=graphSession(),a=draftArtifact(s),body={requestId:'old-id',expectedRevision:2,expectedDraftSha256:sourceHash,expectedPlanSha256:s.draft.plan_sha256,route:{stateIds:['start','end'],expectedSourceSha256:sourceHash,expectedPolicySha256:policyHash}};
  const pending={kind:'draft-audition',serverInstanceId:instance,requestId:'old-id',path:'/api/sessions/session/draft-audition',body,operationId:null,phase:'preparing',cancellable:false,cancelRequested:false,uncertain:true};
  const h=await harness({stored:[['bugu.editor.pending',JSON.stringify(pending)],['bugu.editor.session','session']],restoreSession:{...s,artifact:a}});
  h.fetchWith(url=>url.endsWith('/draft-audition')?ok({operationId:'draft-operation'}):url==='/api/operations/draft-operation'?ok(receipt(a)):rejected());
  await h.app.submitPending();await flush();assert.equal(h.posts().length,instance==='launch'?1:0);if(instance==='launch')assert.deepEqual(JSON.parse(h.posts()[0].options.body),body);
  assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0);
 }
});

test('restart and pageshow restore the editable draft without audition, old audio or temporary route',async()=>{
 const s=dirtySession('history');s.artifact=draftArtifact(s);
 const h=await harness({stored:[['bugu.editor.session','session']],restoreSession:s});h.emitWindow('pageshow',{persisted:true});await flush();
 assert.equal(h.app.getSession().draft.history_dirty,true);assert.equal(h.element('route-audition-mode').value,'default');assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.posts().length,0);assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0);
});

test('cancel is single-flight and original draft request and operation ownership stay intact',async()=>{
 const run=await audition(),cancel=deferred();run.h.fetchWith(url=>url.endsWith('/cancel')?cancel.promise:rejected());
 run.h.click('draft-audition');run.h.click('cancel-operation');run.h.click('cancel-operation');await settle();assert.equal(run.h.posts().length,2);assert.equal(run.h.element('route-audition-mode').disabled,true);
 cancel.resolve(ok({}));await settle();assert.equal(run.h.app.getPending().cancelRequested,true);run.poll.resolve(ok(receipt(run.a,{status:'cancelled'})));await flush();assert.equal(run.h.app.isAudioCurrent(),false);
});

test('zero-hop and repeated routes remain exact draft-only request choices',async()=>{
 for(const hops of [0,8]){
  const h=await harness(),s=dirtySession();s.draft.edges.push({id:'back',from:'middle',to:'start'});h.app.setSession(s);custom(h);const ids=['start'];
  for(let i=0;i<hops;i++){const id=i%2?'start':'middle';append(h,id);ids.push(id);}h.click('draft-audition');await settle();assert.deepEqual(JSON.parse(h.posts()[0].options.body).route.stateIds,ids);
 }
});

test('pagehide/pageshow revoke an audition still awaiting receipt or authority, not just audio bytes',async()=>{
 for(const stage of ['receipt','authority']){
  const run=await audition(),read=deferred();
  if(stage==='authority'){run.h.fetchWith(url=>url==='/api/sessions/session'?read.promise:rejected());run.poll.resolve(ok(receipt(run.a)));await settle();}
  run.h.emitWindow('pagehide');run.h.emitWindow('pageshow',{persisted:true});
  if(stage==='authority')read.resolve(ok(run.current));else await run.complete();await flush();
  assert.equal(run.h.app.isAudioCurrent(),false,stage);assert.equal(run.h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0,stage);
 }
});

test('terminal recovery refresh retains admission ownership until prior submission and polling fully close',async()=>{
 const run=await audition(),recovery=deferred();let count=0;
 run.h.recoveryWith(()=>++count===1?recovery.promise:ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));
 run.poll.resolve(ok(receipt(run.a)));await settle();await settle();assert.equal(run.h.app.getPending(),null);
 run.h.app.render();assert.equal(run.h.preparationContext().busy,true);run.h.click('draft-audition');await settle();assert.equal(run.h.element('draft-audition').disabled,true);assert.equal(run.h.posts().length,1);assert.equal(run.h.app.getPending(),null);
 recovery.resolve(ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));await flush();
 assert.equal(run.h.app.isAudioCurrent(),true);assert.equal(run.h.element('draft-audition').disabled,false);
 const secondPoll=deferred();run.h.fetchWith(url=>url==='/api/sessions/session/draft-audition'?ok({operationId:'new-operation'}):url==='/api/operations/new-operation'?secondPoll.promise:rejected());
 run.h.click('draft-audition');await settle();assert.equal(run.h.app.getPending().operationId,'new-operation');assert.equal(run.h.app.isAudioCurrent(),false);
 secondPoll.resolve(ok(receipt(run.a,{id:'new-operation',status:'cancelled'})));await flush();
});

test('Save As and subsequent saved Build remain independent of draft audio authority',async()=>{
 const run=await audition({s:dirtySession()}),h=run.h;await run.complete();await waitForUi(()=>h.app.isAudioCurrent(),'verified draft audio before Save As');assert.equal(h.app.isAudioCurrent(),true);
 const saved=graphSession({id:'saved-session',revision:0,actionCount:0,generation:1});saved.draft.saved_revision=saved.draft.document_revision=0;saved.draft.generation=1;saved.draft.dirty=saved.draft.source_dirty=saved.draft.history_dirty=false;
 const savedArtifact=draftArtifact(saved);delete savedArtifact.draftAudition;savedArtifact.id='saved-build';saved.artifact=savedArtifact;
 h.app.setSession(saved);assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.element('build').disabled,false);
 h.fetchWith(async()=>wavResponse());await h.app.loadAudio(savedArtifact);assert.equal(h.app.isAudioCurrent(),true);assert.match(h.element('audio-title').textContent,/已保存版本构建/);assert.equal(h.element('export-project').disabled,false);
});

test('resolving read-only recovered audition receipt does not recreate an audio grant',async()=>{
 const s=graphSession(),a=draftArtifact(s),p={kind:'draft-audition',requestId:'',path:'',body:{},operationId:'draft-operation',phase:'preparing',cancellable:false,cancelRequested:false,uncertain:false};
 const h=await harness();h.app.setSession({...s,artifact:a});
 // Recovery panel watchers deliberately carry no retriable request body.
 h.recoveryWith(async()=>ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:{id:'draft-operation',kind:'draft-audition',phase:'rendering'}}));await h.app.refreshRecovery();
 h.fetchWith(url=>url==='/api/operations/draft-operation'?ok(receipt(a)):url==='/api/sessions/session'?ok({...s,artifact:a}):rejected());
 const button=h.element('recovery-panel').children.find(e=>e.textContent?.startsWith('重新查看正在进行的'));assert.ok(button);button.emit('click');await flush();
 assert.equal(h.app.getPending(),null);assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0);
});
test('draft WAV fetch owns mutation admission, releases only its own busy state, and leaves Close/route abort usable',async()=>{
 for(const release of ['success','failure','route','close']){
  const audio=deferred(),run=await audition({audio});await run.complete();const {h}=run;
  for(const id of ['draft-audition','build','validate','save-as','undo','redo']){assert.equal(h.element(id).disabled,true,`${release}:${id}`);h.click(id);}
  assert.equal(h.preparationContext().busy,true);assert.equal(h.element('close-project').disabled,false);assert.equal(h.element('route-audition-mode').disabled,false);assert.equal(h.posts().length,1);
  if(release==='route')custom(h);if(release==='close'){h.click('close-project');await settle();}
  audio.resolve(release==='failure'?rejected():wavResponse());await flush();
  assert.equal(h.preparationContext().busy,false);assert.equal(h.app.isAudioCurrent(),release==='success',release);assert.equal(h.element('draft-audition').disabled,release==='close',release);
 }
});

test('late obsolete audio-finally cannot release a newer audition pending owner',async()=>{
 const audio=deferred(),run=await audition({audio});await run.complete();const {h}=run;
 custom(h);append(h,'end');const newPoll=deferred();h.fetchWith(url=>url.endsWith('/draft-audition')?ok({operationId:'new-operation'}):url==='/api/operations/new-operation'?newPoll.promise:rejected());h.click('draft-audition');await settle();
 assert.equal(h.app.getPending().operationId,'new-operation');audio.resolve(wavResponse());await flush();assert.equal(h.element('draft-audition').disabled,true);assert.equal(h.app.getPending().operationId,'new-operation');assert.equal(h.urls.length,0);
 newPoll.resolve(ok(receipt(run.a,{id:'new-operation',status:'cancelled'})));await flush();
});
test('actual Save As then saved Build dispatch retires draft provenance and re-enables portable export',async()=>{
 const run=await audition({s:dirtySession()}),h=run.h;await run.complete();
 const saved=graphSession({id:'saved-session',revision:0,actionCount:0,generation:1});saved.draft.document_revision=saved.draft.saved_revision=0;saved.draft.generation=1;
 const a=draftArtifact(saved);delete a.draftAudition;a.id='saved-wav';const built={...saved,artifact:a};
 h.fetchWith(url=>url==='/api/sessions/session/save-as'?ok({operationId:'save-op'}):url==='/api/operations/save-op'?ok({id:'save-op',kind:'save-as',status:'succeeded',phase:'complete',receiptStatus:'persisted',sessionId:saved.id,session:saved,diagnostics:[]}):url==='/api/sessions/saved-session'?ok(saved):rejected());
 await h.app.startOperation('save-as','/api/sessions/session/save-as',{expectedRevision:2,name:'SavedBranch'});await flush();assert.equal(h.app.getSession().id,'saved-session');assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.element('build').disabled,false);
 h.fetchWith(url=>url==='/api/sessions/saved-session/build'?ok({operationId:'build-op'}):url==='/api/operations/build-op'?ok({id:'build-op',kind:'build',status:'succeeded',phase:'complete',receiptStatus:'persisted',sessionId:saved.id,session:built,artifact:a,diagnostics:[]}):url==='/api/sessions/saved-session'?ok(built):url.startsWith('/api/artifacts/')?wavResponse():rejected());
 h.click('build');await flush();assert.equal(h.app.isAudioCurrent(),true);assert.equal(h.element('export-project').disabled,false);assert.match(h.element('audio-title').textContent,/已保存版本构建/);
 assert.deepEqual(h.posts().map(r=>r.url),['/api/sessions/session/draft-audition','/api/sessions/session/save-as','/api/sessions/saved-session/build']);
});

test('actual undo/redo dispatch retires loaded draft audio even for a source-identical history update',async()=>{
 for(const type of ['undo','redo']){
  const run=await audition({s:dirtySession()}),h=run.h;await run.complete();const next=structuredClone(run.current);next.revision++;next.actionCount++;next.draft.document_revision++;next.draft.plan_sha256='4'.repeat(64);next.draft.source_dirty=false;next.artifact=null;
  h.fetchWith(url=>url==='/api/sessions/session/commands'?ok({operationId:'command-op'}):url==='/api/operations/command-op'?ok({id:'command-op',kind:'command',status:'succeeded',phase:'complete',receiptStatus:'persisted',sessionId:'session',session:next,diagnostics:[]}):url==='/api/sessions/session'?ok(next):rejected());
  h.click(type);await flush();assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.app.getSession().draft.source_dirty,false);assert.equal(h.app.getSession().draft.history_dirty,true);assert.equal(h.element('draft-audition').disabled,false);
  assert.deepEqual(JSON.parse(h.posts()[1].options.body).action,{type});
 }
});

test('connection uncertainty retires in-memory request ownership; exact retry confirms result without reviving old audio',async()=>{
 const run=await audition(),h=run.h;run.poll.resolve(rejected());await flush();assert.equal(h.app.getPending().uncertain,true);
 h.fetchWith(url=>url==='/api/operations/draft-operation'?ok(receipt(run.a)):url==='/api/sessions/session'?ok(run.current):url.startsWith('/api/artifacts/')?wavResponse():rejected());
 h.click('retry-operation');await flush();assert.equal(h.app.getPending(),null);assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0);
});

test('draft audio owner survives bookmark save/delete but not explicit equal-route recall, including late WAV bytes',async()=>{
 for(const pendingBytes of [false,true])for(const action of ['save','delete','recall']){
  const audio=pendingBytes?deferred():null,run=await audition({mode:'custom',audio,bookmarkName:action==='save'?null:'Direct'});await run.complete();
  const h=run.h;await waitForUi(()=>h.app.getPending()===null&&h.requests.some(x=>x.url.startsWith('/api/artifacts/')),'draft receipt and WAV request');if(!pendingBytes)await waitForUi(()=>h.app.isAudioCurrent(),'verified draft audio');assert.equal(h.app.getPending(),null);if(!pendingBytes)assert.equal(h.app.isAudioCurrent(),true);
  if(action==='save'){h.element('route-bookmark-name').value='Direct';assert.equal(h.element('route-bookmark-save').disabled,false);h.element('route-bookmark-form').emit('submit');}
  else{const id=`route-bookmark-${action==='delete'?'delete':'use'}-0`;assert.equal(h.element(id).disabled,false);h.click(id);}
  if(pendingBytes){audio.resolve(wavResponse());if(action!=='recall')await waitForUi(()=>h.app.isAudioCurrent(),'late verified draft audio');else await flush();}
  assert.equal(h.app.isAudioCurrent(),action!=='recall',`${action}/late=${pendingBytes}`);assert.equal(h.urls.length,action==='recall'&&pendingBytes?0:1);assert.equal(h.revoked.length,action==='recall'&&!pendingBytes?1:0);
  assert.equal(h.posts().filter(x=>x.url.endsWith('/draft-audition')).length,1);assert.equal(h.posts().filter(x=>!x.url.endsWith('/draft-audition')).length,0);
 }
});

const comboCaps={constantTempoStingerEditV1:true,constantTempoStingerBuildV1:true,constantTempoStingerDraftAuditionV1:true,constantTempoStingerRuntimeExportV1:true,constantTempoStingerPortableV1:true};
function comboSession(kind='source') {
 const s=kind==='clean'?graphSession():dirtySession(kind);
 Object.assign(s.draft,{constant_tempo:constantTempoFacts(128),constant_tempo_stinger_edit:{schema:'bugu.sme.constant-tempo-stinger-edit/v1'},stinger_overlay:{definition:JSON.stringify({schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:'ffffffffffffffff',source_path:'media/stinger.wav',audio_sha256:'a'.repeat(64),frames:12000,sync:'next_bar'}),runtime_qualified:false,requires_explicit_overlay_bundle:true}});return s;
}
function comboArtifact(s) {
 const ordinary=draftArtifact(s);delete ordinary.routeAudition;
 ordinary.constantTempoStinger={schema:'bugu.sme.constant-tempo-stinger-artifact/v1',bpm:128};
 ordinary.constantTempoStingerDraft={...ordinary.draftAudition,schema:'bugu.sme.constant-tempo-stinger-draft-audition/v1',renderedGeneration:s.generation+1};delete ordinary.draftAudition;
 ordinary.overlay={eventId:'ffffffffffffffff',sync:'next_bar',requestedFrame:32768,effectiveFrame:90000,boundaryFrame:360000,drainedFrame:366000,acknowledged:true};return ordinary;
}
test('versioned tempo Stinger private audition completes for clean/source/history copies without export authority or mutation',async()=>{
 for(const kind of ['clean','source','history']){
  const s=comboSession(kind),a=comboArtifact(s),run=await audition({s,a,capabilities:comboCaps});await run.complete();const {h}=run;
  await waitForUi(()=>h.app.isAudioCurrent(),`verified tempo Stinger ${kind} draft audio`);
  assert.equal(h.app.isAudioCurrent(),true);assert.equal(h.urls.length,1);assert.equal(h.element('audio-player').paused,true);assert.equal(h.element('export-project').disabled,true);assert.equal(h.element('export-runtime').disabled,true);assert.equal(h.element('live-play').disabled,true);
  assert.match(h.element('audio-title').textContent,/当前草稿试听/);assert.deepEqual(h.app.getSession().draft,s.draft);assert.equal(h.app.getSession().saved,s.saved);
  h.element('stinger-trigger-frame').value='33024';h.element('stinger-trigger-frame').emit('input');assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.revoked.length,1);
 }
});
test('tempo Stinger private proof rejects wrong generation/schema/BPM, altered snapshot, stale triggers and incomplete receipts',async()=>{
 const cases=['rendered-generation','schema','bpm','marker','authority','trigger','missing-proof','ordinary-proof','receipt','cancel'];
 for(const change of cases){
  const s=comboSession(),a=comboArtifact(s);let authority=null,outcome={};
  if(change==='rendered-generation')a.constantTempoStingerDraft.renderedGeneration=0;
  if(change==='schema')a.constantTempoStingerDraft.schema='bugu.sme.draft-audition/v1';
  if(change==='bpm')a.constantTempoStinger.bpm=120;
  if(change==='missing-proof')delete a.constantTempoStingerDraft;
  if(change==='ordinary-proof')a.draftAudition=draftArtifact(s).draftAudition;
  if(change==='authority'){authority=structuredClone({...s,artifact:a});authority.draft.plan_sha256='7'.repeat(64);}
  if(change==='marker'){authority=structuredClone({...s,artifact:a});delete authority.draft.constant_tempo_stinger_edit;}
  if(change==='receipt')outcome.receiptStatus='pending';if(change==='cancel')outcome.cancelRequested=true;
  const run=await audition({s,a,authority,outcome,capabilities:comboCaps});
  if(change==='trigger'){run.h.element('stinger-trigger-frame').value='33024';run.h.element('stinger-trigger-frame').emit('input');}
  await run.complete();assert.equal(run.h.app.isAudioCurrent(),false,change);assert.equal(run.h.urls.length,0,change);assert.equal(run.h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0,change);
 }
});
test('restored private tempo Stinger audio never gains an in-memory audition owner',async()=>{
 const s=comboSession('clean');s.artifact=comboArtifact(s);const h=await harness({capabilities:comboCaps,restoreSession:s,stored:[['bugu.editor.session',s.id]]});await flush();
 assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.urls.length,0);assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0);
});


for(const stale of [false,true])test(`controlled-boundary audio digest release ${stale?'rejects stale trigger':'preserves exact success assertions'}`,async()=>{
 const gate=controlledDigestGate(1);let run,primaryError;
 try {
  const s=comboSession('clean'),a=comboArtifact(s);run=await audition({s,a,capabilities:comboCaps,digest:gate.digest});
  const {h}=run;run.poll.resolve(ok(receipt(a,{session:{...s,artifact:a}})));
  await waitForUi(gate.entered,'controlled WAV digest entered');await flush();
  assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.urls.length,0);assert.equal(gate.events.find(e=>e.event==='real-digest-computed'&&e.call===1).sha256,wavHash);
  gate.events.push({event:'old-six-turn-boundary',current:h.app.isAudioCurrent(),pending:h.app.getPending(),urls:h.urls.length});
  if(stale){h.element('stinger-trigger-frame').value='33024';h.element('stinger-trigger-frame').emit('input');}
  gate.release();await waitForUi(gate.completed,'controlled WAV digest returned');
  await waitForUi(h.audioTasksSettled,'controlled WAV load task settled');await Promise.all(h.audioTasks());
  if(stale){assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.urls.length,0);assert.equal(h.element('audio-player').paused,true);}
  else {
   assert.equal(h.app.isAudioCurrent(),true);assert.equal(h.urls.length,1);assert.equal(h.element('audio-player').paused,true);assert.equal(h.element('export-project').disabled,true);assert.equal(h.element('export-runtime').disabled,true);assert.equal(h.element('live-play').disabled,true);
   assert.match(h.element('audio-title').textContent,/当前草稿试听/);assert.deepEqual(h.app.getSession().draft,s.draft);assert.equal(h.app.getSession().saved,s.saved);
   h.element('stinger-trigger-frame').value='33024';h.element('stinger-trigger-frame').emit('input');assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.revoked.length,1);
  }
 }catch(error){primaryError=error;throw error;}finally{
  gate.release();let cleanupError;
  try{if(run){await waitForUi(run.h.audioTasksSettled,'controlled audio cleanup');await Promise.allSettled(run.h.audioTasks());}}
  catch(error){cleanupError=error;if(!primaryError)throw error;}
  finally{console.log(JSON.stringify({witness:'controlled-audio',stale,primaryError:primaryError?.message,cleanupError:cleanupError?.message,events:gate.events}));}
 }
});
