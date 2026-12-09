import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
// Synthetic production app/component DOM and network ownership tests. Not browser, native PCM or layout qualification.
import {constantTempoFacts,sameConstantTempo} from '../constant_tempo.ts';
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
async function harness({capabilities={},stored=[],restoreSession=null}={}) {
 preparationBusy=false;
 const elements=new Map();
 for(const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g))elements.set(match[2],new Element(match[1]));
 const find=id=>{ for(const root of elements.values()){if(root.id===id)return root; const found=root.querySelectorAll('button,select,option,input,p,div,ol,li,label,span,section,h2,h3,strong,form').find(x=>x.id===id);if(found)return found;} return elements.get(id); };
 const requests=[],values=new Map(stored),windowEvents=new Element(),urls=[],revoked=[]; let id=0,preparationContext;
 let recoveryRead=async()=>ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}),fetchOther=async()=>rejected();
 const bootstrap={projects:[],recipes:[],capabilities:{constantTempoStingerCheckpointV1:true,graphCheckpointV3:true,wavPreparationV1:true,draftAuditionV3:true,portableProjectExportV3:true,explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,maxActions:15,maxGenerations:8,...capabilities},limits:{}};
 class LocalURL extends URL { static createObjectURL(){const url=`blob:verified-${urls.length}`;urls.push(url);return url;} static revokeObjectURL(url){revoked.push(url);} }
 const context=vm.createContext({isAuthoredTiming,sameConstantTempo,setPreparationBusy:value=>{preparationBusy=value;},mountWavPreparation:options=>{preparationContext=options.context;return {update(){},busy:()=>preparationBusy,isOpen:()=>false};},mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:webcrypto.subtle},setTimeout,
 document:{getElementById:find,createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener:(...args)=>windowEvents.addEventListener(...args),setTimeout},history:{state:null,replaceState(){}},sessionStorage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value),removeItem:key=>values.delete(key)},
 fetch:async(url,options)=>{requests.push({url,options});if(url==='/api/bootstrap')return ok(bootstrap);if(url==='/api/recovery')return recoveryRead();if(restoreSession&&url===`/api/sessions/${restoreSession.id}`)return ok(restoreSession);return fetchOther(url,options);}});
 const routeSource=strip(await readFile(new URL('../web/route_audition.ts',import.meta.url),'utf8'));
 vm.runInContext(routeSource,context); vm.runInContext(appSource,context); await context.app.initialize();
 return {preparationContext:()=>preparationContext(),app:context.app,element:find,requests,values,bootstrap,urls,revoked,emitWindow:(...args)=>windowEvents.emit(...args),fetchWith:value=>{fetchOther=value;},recoveryWith:value=>{recoveryRead=value;},posts:()=>requests.filter(x=>x.options?.method==='POST'),click:id=>find(id).emit('click'),change(id,value){find(id).value=value;find(id).emit('change');}};
}
const flush=async()=>{for(let i=0;i<8;i++)await settle();};
function open(h,name='continued') { h.click('checkpoint-project');h.element('checkpoint-name').value=name;h.element('checkpoint-ack').checked=true; }
function submit(h) { h.element('checkpoint-form').emit('submit'); }
function copy(s) {return {...s,projectId:'copy',projectName:'continued',revision:s.revision+1,actionCount:0,generation:0,saved:true,artifact:null,draft:{...s.draft,dirty:false,source_dirty:false,history_dirty:false,generation:0,document_revision:1,saved_revision:1,can_undo:false,can_redo:false}};}
function receipt(s,extra={}) {return {id:'checkpoint-op',kind:'stinger-checkpoint',publication:{status:'observed',registered:true,purpose:'stinger-checkpoint'},status:'succeeded',phase:'complete',cancellable:false,cancelRequested:false,sessionId:s.id,session:s,receiptStatus:'persisted',diagnostics:[],...extra};}

function stinger(overrides={}) { const s=graphSession(overrides);s.draft.constant_tempo=constantTempoFacts(128);s.draft.constant_tempo_stinger_edit={schema:'bugu.sme.constant-tempo-stinger-edit/v1'};s.draft.stinger_overlay={definition:JSON.stringify({audio_sha256:'1'.repeat(64)})};return s; }
function route(h,s,extra={}) {h.fetchWith(url=>url.endsWith('/stinger-checkpoint')?ok({operationId:'checkpoint-op'}):url==='/api/operations/checkpoint-op'?ok(receipt(s,extra)):url==='/api/sessions/session'?ok(s):rejected());}
test('independent checkpoint captures clean, dirty, history-only, undo/redo and gen8 current draft without upload',async()=>{
 for(const variant of ['clean','dirty','history','undo','redo','gen8']) {
  const h=await harness(),s=stinger({generation:8,actionCount:15});s.draft.generation=8;s.draft.dirty=variant==='dirty';s.draft.source_dirty=variant==='dirty';s.draft.history_dirty=['history','undo','redo'].includes(variant);s.draft.can_undo=variant!=='undo';s.draft.can_redo=variant!=='redo';
  h.app.setSession(s);assert.equal(h.element('checkpoint-project').disabled,false);route(h,copy(s));open(h);assert.equal(h.element('stinger-checkpoint-description').hidden,false);assert.equal(h.element('checkpoint-description').hidden,true);submit(h);submit(h);await flush();assert.equal(h.posts().length,1);
  const p=h.posts()[0];assert.equal(p.url,'/api/sessions/session/stinger-checkpoint');assert.deepEqual(JSON.parse(p.options.body),{name:'continued',expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true,instanceId:'launch',requestId:'request-1'});assert.equal(p.options.headers['Content-Type'],'application/json');assert.equal(h.app.getSession().projectId,'copy');assert.equal(h.app.getSession().draft.document_revision,1);assert.equal(h.app.getSession().generation,0);assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.urls.length,0);
 }
});
test('ordinary checkpoint capability never grants Stinger permission and malformed profiles fail closed',async()=>{
 for(const invalid of ['cap','marker','tempo','overlay','cue','sidechain','hash']) {const h=await harness({capabilities:invalid==='cap'?{constantTempoStingerCheckpointV1:false}:{}}),s=stinger();if(invalid==='marker')delete s.draft.constant_tempo_stinger_edit;if(invalid==='tempo')delete s.draft.constant_tempo;if(invalid==='overlay')delete s.draft.stinger_overlay;if(invalid==='cue')s.draft.cue_timing={states:[]};if(invalid==='sidechain')s.draft.fixed_sidechain={definition:'{}'};if(invalid==='hash')s.draft.draft_sha256='bad';h.app.setSession(s);assert.equal(h.element('checkpoint-project').disabled,true,invalid);open(h);submit(h);await flush();assert.equal(h.posts().length,0,invalid);}
});
test('dedicated Stinger capability works independently of generic cap, while plain graph still requires generic cap',async()=>{const h=await harness({capabilities:{graphCheckpointV3:false}});h.app.setSession(stinger());assert.equal(h.element('checkpoint-project').disabled,false);h.app.setSession(graphSession());assert.equal(h.element('checkpoint-project').disabled,true);});
test('name/history consent and cancelled or changed draft prevent publication',async()=>{
 for(const action of ['name','ack','cancel','escape','draft']) {const h=await harness();h.app.setSession(stinger());open(h);if(action==='name'){h.element('checkpoint-name').value='new';h.element('checkpoint-name').emit('input');}if(action==='ack')h.element('checkpoint-ack').checked=false;if(action==='cancel')h.click('cancel-checkpoint');if(action==='escape')h.element('checkpoint-dialog').emit('cancel');if(action==='draft')h.app.setSession(stinger({revision:3}));submit(h);await flush();assert.equal(h.posts().length,0,action);}
});
test('deferred admission and late operation/session response cannot switch a newer owner',async()=>{
 for(const stage of ['admission','poll','refresh']) {const h=await harness(),s=stinger(),next=copy(s),delay=deferred();h.app.setSession(s);if(stage==='admission'){h.app.forgetRecovery();h.recoveryWith(()=>delay.promise);}else h.fetchWith(url=>url.endsWith('/stinger-checkpoint')?ok({operationId:'checkpoint-op'}):url==='/api/operations/checkpoint-op'?(stage==='poll'?delay.promise:ok(receipt(next))):delay.promise);open(h);submit(h);await settle();h.app.setSession(stinger({id:'new-owner'}));delay.resolve(ok(stage==='admission'?{scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}:stage==='poll'?receipt(next):next));await flush();assert.equal(h.app.getSession().id,'new-owner');if(stage==='admission')assert.equal(h.posts().length,0);assert.equal(h.app.isAudioCurrent(),false);}
});
test('unknown, unregistered, wrong-purpose or mismatched receipts retain identity and never open copy',async()=>{
 for(const extra of [{receiptStatus:'pending'},{publication:undefined},{publication:{status:'unknown'}},{publication:{status:'observed',registered:false,purpose:'stinger-checkpoint'}},{publication:{status:'observed',registered:true,purpose:'checkpoint'}},{id:'wrong'},{kind:'checkpoint'},{admission:{poisoned:true}}]) {const h=await harness(),s=stinger();h.app.setSession(s);route(h,copy(s),extra);open(h);submit(h);await flush();assert.equal(h.app.getPending()?.uncertain,true);assert.equal(h.app.getSession().projectId,'project');assert.equal(h.element('cancel-operation').hidden,true);await h.app.submitPending();await flush();assert.equal(h.posts().length,1);}
});
test('refresh same-instance retry uses exact JSON identity and no new materials; cross-instance never reposts',async()=>{
 const s=stinger(),body={name:'continued',expectedRevision:2,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true,instanceId:'launch',requestId:'old-request'};
 for(const instance of ['launch','other-launch']) {const pending={kind:'stinger-checkpoint',serverInstanceId:instance,requestId:'old-request',path:'/api/sessions/session/stinger-checkpoint',body,operationId:null,phase:'preparing',cancellable:false,cancelRequested:false,uncertain:true};const h=await harness({stored:[['bugu.editor.pending',JSON.stringify(pending)],['bugu.editor.session','session']],restoreSession:s});assert.equal(h.posts().length,0);route(h,copy(s));await h.app.submitPending();await flush();assert.equal(h.posts().length,instance==='launch'?1:0);if(instance==='launch')assert.deepEqual(JSON.parse(h.posts()[0].options.body),body);}
});
test('instance mismatch preserves uncertain original request',async()=>{const h=await harness();h.app.setSession(stinger());h.fetchWith(()=>({ok:false,status:409,json:async()=>({error:{code:'instance_mismatch',message:'Different instance'}})}));open(h);submit(h);await flush();assert.equal(h.app.getPending()?.kind,'stinger-checkpoint');assert.equal(h.app.getPending()?.uncertain,true);assert.equal(h.posts().length,1);});
test('dialog discloses no WAV replacement, current-state/history reset, budget and no playback/Live expansion',()=>{const text=html.match(/<p id="stinger-checkpoint-description"[^>]*>([^<]+)<\/p>/)?.[1];assert.ok(text);for(const term of ['不上传或替换 WAV','未保存修改','第 8 代','文档修订 1','第 65 个动作','不扩大 Live','不自动播放'])assert.ok(text.includes(term),term);});
