import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
// Synthetic production app/component DOM and network ownership tests. Not browser, native PCM or layout qualification.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { webcrypto } from 'node:crypto';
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
const appSource=strip(await readFile(new URL('../web/app.ts',import.meta.url),'utf8')).replace('void initialize();',`globalThis.app={initialize,setSession,render,live:()=>live,destroyRoute:()=>routeAudition.destroy(),routeSelection:()=>routeAudition.selection(),loadAudio,isAudioCurrent,submitPending,cancelOperation,getPending:()=>pending,getSession:()=>session,finishOperation,refreshRecovery,startOperation,sendCommand,prepBusy:value=>{setPreparationBusy(value);render();},busy:value=>{loading=value;render();},forgetRecovery:()=>{recovery=null;recoveryUnavailable=true;}};`);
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
class AudioContext {
 constructor(){this.sampleRate=48000;this.state='suspended';this.currentTime=0;}
 async resume(){this.state='running';} async close(){this.state='closed';}
}
async function harness({capabilities={},stored=[],restoreSession=null}={}) {
 preparationBusy=false;
 const elements=new Map();
 for(const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g))elements.set(match[2],new Element(match[1]));
 const find=id=>{ for(const root of elements.values()){if(root.id===id)return root; const found=root.querySelectorAll('button,select,option,input,p,div,ol,li,label,span,section,h2,h3,strong,form').find(x=>x.id===id);if(found)return found;} return elements.get(id); };
 const requests=[],values=new Map(stored),windowEvents=new Element(),urls=[],revoked=[]; let id=0,preparationContext;
 let recoveryRead=async()=>ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}),fetchOther=async()=>rejected();
 const bootstrap={projects:[],recipes:[],capabilities:{wavPreparationV1:true,draftAuditionV3:true,portableProjectExportV3:true,explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,maxActions:15,maxGenerations:8,...capabilities},limits:{}};
 class LocalURL extends URL { static createObjectURL(){const url=`blob:verified-${urls.length}`;urls.push(url);return url;} static revokeObjectURL(url){revoked.push(url);} }
 const context=vm.createContext({isAuthoredTiming,setPreparationBusy:value=>{preparationBusy=value;},mountWavPreparation:options=>{preparationContext=options.context;return {update(){},busy:()=>preparationBusy,isOpen:()=>false};},mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),AudioContext,canResubmitPending,performance,setInterval,clearInterval,TextDecoder,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:webcrypto.subtle},setTimeout,
 document:{getElementById:find,createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener:(...args)=>windowEvents.addEventListener(...args),setTimeout},history:{state:null,replaceState(){}},sessionStorage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value),removeItem:key=>values.delete(key)},
 fetch:async(url,options)=>{requests.push({url,options});if(url==='/api/bootstrap')return ok(bootstrap);if(url==='/api/recovery')return recoveryRead();if(restoreSession&&url===`/api/sessions/${restoreSession.id}`)return ok(restoreSession);return fetchOther(url,options);}});
 const routeSource=strip(await readFile(new URL('../web/route_audition.ts',import.meta.url),'utf8'));
 vm.runInContext(strip(await readFile(new URL('../web/live.ts',import.meta.url),'utf8')),context);vm.runInContext(routeSource,context); vm.runInContext(appSource,context); await context.app.initialize();
 return {preparationContext:()=>preparationContext(),app:context.app,element:find,requests,values,bootstrap,urls,revoked,emitWindow:(...args)=>windowEvents.emit(...args),fetchWith:value=>{fetchOther=value;},recoveryWith:value=>{recoveryRead=value;},posts:()=>requests.filter(x=>x.options?.method==='POST'),click:id=>find(id).emit('click'),change(id,value){find(id).value=value;find(id).emit('change');}};
}

const flush=async()=>{for(let i=0;i<6;i++)await settle();};
function v1Session(overrides={}){return {...graphSession(),draft:{schema:'bugu.sme.web-draft/v1',scenes:[],dirty:false,can_undo:true,can_redo:false,document_revision:2,draft_sha256:sourceHash,base_project_sha256:'a'.repeat(64)},artifact:{id:'saved-wav',revision:2,bytes:12,sha256:'e'.repeat(64),mediaType:'audio/wav',url:'/api/artifacts/saved-wav'},...overrides};}
function owner(extra={}){return {schema:'bugu.sme.browser-live-owner/v1',sessionId:'session',revision:2,artifactId:'saved-wav',instanceId:'launch',requestId:'request-1',operationId:'live-operation',streamIssued:false,...extra};}
function closed(extra={}){return {id:'live-operation',kind:'initial-live',sessionId:'session',status:'cancelled',phase:'cancelled',receiptStatus:'persisted',cancellable:false,cancelRequested:true,finishedAt:'2026-11-06T01:00:00Z',diagnostics:[],live:{schema:'bugu.sme.initial-live-operation/v1',requestId:'request-1',instanceId:'launch',revision:2,artifactId:'saved-wav',consumedAt:null,native:null},admission:{activeOperationId:null,poisoned:false},...extra};}

test('V3 Live remains disabled with honest reason and existing ordinary/Cue offline draft alternative',async()=>{
 for(const cue of [false,true]){
  const h=await harness({capabilities:{initialLive:true}}),s=graphSession();if(cue)s.draft.cue_timing={states:[]};h.app.setSession(s);
  assert.equal(h.element('live-play').disabled,true);assert.match(h.element('live-availability').textContent,/V3.*尚未实现/);assert.match(h.element('live-availability').textContent,/试听当前草稿.*离线 WAV/);
  assert.equal(h.element('draft-audition').disabled,false);h.click('live-play');await flush();assert.equal(h.posts().length,0);
 }
});
test('early Stop retains busy UI and identity until native-free terminal receipt, never requests stream',async()=>{
 const h=await harness({capabilities:{initialLive:true}}),admission=deferred(),receipt=deferred();h.app.setSession(v1Session());
 h.fetchWith(url=>url.endsWith('/live')?admission.promise:url.endsWith('/cancel')?ok({}):receipt.promise);
 h.click('live-play');h.click('live-play');await settle();assert.equal(h.posts().length,1);h.click('live-stop');
 assert.equal(h.element('live-play').disabled,true);assert.equal(h.element('validate').disabled,true);assert.ok(h.values.has('bugu.editor.live'));
 admission.resolve(ok({operationId:'live-operation',instanceId:'launch'}));await flush();assert.equal(h.requests.filter(x=>x.url.endsWith('/live-stream')).length,0);
 assert.equal(h.element('live-play').disabled,true);receipt.resolve(ok(closed()));await flush();
 assert.equal(h.app.live().active,false);assert.equal(h.element('live-play').disabled,false);assert.equal(h.values.has('bugu.editor.live'),false);assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0);
});
test('Close detaches session but retains outstanding owner and never restores session or audio on closure',async()=>{
 const h=await harness({capabilities:{initialLive:true}}),admission=deferred(),receipt=deferred();h.app.setSession(v1Session());
 h.fetchWith(url=>url.endsWith('/live')?admission.promise:url.endsWith('/cancel')?ok({}):receipt.promise);
 h.click('live-play');await settle();h.click('close-project');await flush();assert.equal(h.app.getSession(),null);assert.equal(h.app.live().active,true);assert.equal(h.element('new-project').disabled,true);
 admission.resolve(ok({operationId:'live-operation',instanceId:'launch'}));await flush();receipt.resolve(ok(closed({session:v1Session()})));await flush();
 assert.equal(h.app.getSession(),null);assert.equal(h.app.live().active,false);assert.equal(h.requests.filter(x=>x.url==='/api/sessions/session'||x.url.startsWith('/api/artifacts/')||x.url.endsWith('/live-stream')).length,0);
});
test('pagehide and pageshow during admission permanently revoke playback without aborting reservation',async()=>{
 const h=await harness({capabilities:{initialLive:true}}),admission=deferred();h.app.setSession(v1Session());
 h.fetchWith(url=>url.endsWith('/live')?admission.promise:url.endsWith('/cancel')?ok({}):ok(closed()));
 h.click('live-play');await settle();h.emitWindow('pagehide');h.emitWindow('pageshow',{persisted:true});
 admission.resolve(ok({operationId:'live-operation',instanceId:'launch'}));await flush();
 assert.equal(h.requests.filter(x=>x.url.endsWith('/live-stream')||x.url.startsWith('/api/artifacts/')).length,0);assert.equal(h.app.live().active,false);
});
test('refresh restores locked owner without network consumption; known-ID recheck is read-only and cannot load WAV',async()=>{
 const h=await harness({capabilities:{initialLive:true},stored:[['bugu.editor.live',JSON.stringify(owner())]]});h.app.setSession(v1Session());
 assert.equal(h.element('live-play').disabled,true);assert.equal(h.element('live-recheck').disabled,false);assert.equal(h.posts().length,0);
 h.fetchWith(url=>url==='/api/operations/live-operation'?ok(closed()):rejected());h.click('live-recheck');await flush();
 assert.equal(h.app.live().active,false);assert.equal(h.posts().length,0);assert.equal(h.requests.filter(x=>x.url.endsWith('/live-stream')||x.url.startsWith('/api/artifacts/')).length,0);
});

test('changed or unconfirmed service identity during admission permanently prevents late stream consumption',async()=>{
 for(const unavailable of [false,true]){
  const h=await harness({capabilities:{initialLive:true}}),admission=deferred();h.app.setSession(v1Session());
  h.fetchWith(url=>url.endsWith('/live')?admission.promise:url.endsWith('/cancel')?ok({}):rejected(404));
  h.click('live-play');await settle();
  h.recoveryWith(()=>unavailable?rejected():ok({scope:'current-server',instanceId:'replacement-server',sessions:[],warnings:[],active:null}));
  await h.app.refreshRecovery();admission.resolve(ok({operationId:'live-operation',instanceId:'launch'}));await flush();
  assert.equal(h.requests.filter(x=>x.url.endsWith('/live-stream')).length,0);assert.equal(h.app.live().active,true);assert.equal(h.element('live-play').disabled,true);
  assert.equal(h.app.live().identity.instanceId,'launch');
 }
});

test('idle project replacement and Close clear obsolete playback captions without claiming native cleanup',async()=>{
 const h=await harness({capabilities:{initialLive:true}});h.app.setSession(v1Session());
 h.element('live-status').textContent='实时初始状态已启动';h.app.setSession(v1Session({revision:3}));
 assert.match(h.element('live-status').textContent,/实时输出已停止/);assert.doesNotMatch(h.element('live-status').textContent,/已启动|原生清理已确认|持久回执已确认/);
 h.element('live-status').textContent='实时初始状态已启动';h.click('close-project');await flush();
 assert.equal(h.app.getSession(),null);assert.match(h.element('live-status').textContent,/项目已关闭.*已停止/);assert.equal(h.element('live-stop').disabled,true);assert.equal(h.element('live-play').disabled,true);
});
test('replacing or closing project preserves unresolved Live owner and its closure feedback',async()=>{
 const h=await harness({capabilities:{initialLive:true}}),admission=deferred();h.app.setSession(v1Session());
 h.fetchWith(url=>url.endsWith('/live')?admission.promise:url.endsWith('/cancel')?ok({}):rejected(404));
 h.click('live-play');await settle();h.click('live-stop');const retained=JSON.stringify(h.app.live().identity);
 h.app.setSession(v1Session({id:'replacement'}));
 assert.equal(JSON.stringify(h.app.live().identity),retained);assert.match(h.element('live-status').textContent,/浏览器已静音.*确认预约释放/);assert.doesNotMatch(h.element('live-status').textContent,/当前项目尚未开始/);
 h.click('close-project');await flush();assert.equal(h.app.getSession(),null);assert.equal(JSON.stringify(h.app.live().identity),retained);assert.match(h.element('live-status').textContent,/浏览器已静音.*确认预约释放/);assert.doesNotMatch(h.element('live-status').textContent,/项目已关闭/);
 admission.resolve(ok({operationId:'live-operation',instanceId:'launch'}));await flush();assert.match(h.element('live-status').textContent,/关闭结果未知/);
 const unknownIdentity=JSON.stringify(h.app.live().identity),unknownStatus=h.element('live-status').textContent;
 h.app.setSession(v1Session({id:'after-close'}));assert.equal(JSON.stringify(h.app.live().identity),unknownIdentity);assert.equal(h.element('live-status').textContent,unknownStatus);
 h.fetchWith(url=>url==='/api/operations/live-operation'?ok(closed()):rejected());h.click('live-recheck');await flush();
 assert.equal(h.app.live().active,false);assert.equal(h.app.getSession().id,'after-close');assert.equal(h.requests.filter(x=>x.url.endsWith('/live-stream')).length,0);
});
