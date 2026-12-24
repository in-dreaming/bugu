import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
import {waitForUi,digestForUiTest} from './ui-async-test-support.mjs';
import {sameConstantTempo,constantTempoFacts} from '../constant_tempo.ts';
// Production app plus production route component DOM/network intent; not layout or native audio evidence.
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
 draft:{schema:'bugu.sme.web-draft/v3',dirty:false,document_revision:2,draft_sha256:sourceHash,base_project_sha256:'a'.repeat(64),policy_sha256:policyHash,script_sha256:'d'.repeat(64),provenance_sha256:'e'.repeat(64),route_binding_sha256:'f'.repeat(64),can_undo:true,can_redo:true,
 states:['start','middle','end'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,gain_db:-10}]})),
 edges:[{id:'first',from:'start',to:'middle'},{id:'last',from:'middle',to:'end'},{id:'shortcut',from:'start',to:'end'}],initial_state:'start',route:{state_ids:['start','middle','end'],edge_ids:['first','last']}},...overrides};
}
async function harness({capabilities={},stored=[],restoreSession=null}={}) {
 const elements=new Map();
 for(const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g))elements.set(match[2],new Element(match[1]));
 const find=id=>{ for(const root of elements.values()){if(root.id===id)return root; const found=root.querySelectorAll('button,select,option,input,p,div,ol,li,label,span,section,h2,h3,strong,form').find(x=>x.id===id);if(found)return found;} return elements.get(id); };
 const requests=[],values=new Map(stored),windowEvents=new Element(),urls=[],revoked=[]; let id=0;
 let recoveryRead=async()=>ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}),fetchOther=async()=>rejected();
 const bootstrap={projects:[],recipes:[],capabilities:{explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,runtimeBundleExportV3:true,maxActions:15,maxGenerations:8,...capabilities},limits:{}};
 class LocalURL extends URL { static createObjectURL(){const url=`blob:verified-${urls.length}`;urls.push(url);return url;} static revokeObjectURL(url){revoked.push(url);} }
 const context=vm.createContext({isAuthoredTiming,sameConstantTempo,AuthoredTimingBuffer:class{constructor(identity){this.identity=identity;}},renderAuthoredTimingTable:()=>{},mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:{digest:digestForUiTest}},setTimeout,
 document:{getElementById:find,createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener:(...args)=>windowEvents.addEventListener(...args),setTimeout},history:{state:null,replaceState(){}},sessionStorage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value),removeItem:key=>values.delete(key)},
 fetch:async(url,options)=>{requests.push({url,options});if(url==='/api/bootstrap')return ok(bootstrap);if(url==='/api/recovery')return recoveryRead();if(restoreSession&&url===`/api/sessions/${restoreSession.id}`)return ok(restoreSession);return fetchOther(url,options);}});
 const routeSource=strip(await readFile(new URL('../web/route_audition.ts',import.meta.url),'utf8'));
 vm.runInContext(routeSource,context); vm.runInContext(appSource,context); await context.app.initialize();
 return {app:context.app,element:find,requests,values,bootstrap,urls,revoked,emitWindow:(...args)=>windowEvents.emit(...args),fetchWith:value=>{fetchOther=value;},recoveryWith:value=>{recoveryRead=value;},posts:()=>requests.filter(x=>x.options?.method==='POST'),click:id=>find(id).emit('click'),change(id,value){find(id).value=value;find(id).emit('change');}};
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
const portable=(changes={})=>({schema:'bugu.sme.runtime-export/v1',bundleSha256:'a'.repeat(64),routeBindingSha256:'f'.repeat(64),id:'export-id',url:'/api/runtime-exports/export-id',filename:'portable-project-r2.zip',revision:2,sourceSha256:sourceHash,artifactId:'artifact-default',sha256:zipHash,bytes:zip.length,mediaType:'application/zip',...changes});
const zipResponse=(data=zip,headers={})=>({ok:true,headers:{get:name=>name in headers?headers[name]:name==='Content-Length'?String(zip.length):name==='Content-Type'?'application/zip':null},body:new ReadableStream({start(controller){controller.enqueue(data);controller.close();}})});
const terminal=(status='succeeded',changes={})=>({id:'export-op',sessionId:'session',kind:'runtime-export',status,phase:'completed',cancellable:false,cancelRequested:false,receiptStatus:'persisted',diagnostics:[],runtimeExport:portable(),...changes});
async function ready(mode='default') { const h=await harness(),s=graphSession({artifact:artifact(mode)});h.app.setSession(s);if(mode==='custom'){custom(h);append(h,'end');}return {h,s}; }

test('export requires explicit capability, clean saved ordinary/Cue V3 and matching current WAV',async()=>{
 for(const reason of ['capability','dirty','unsaved','no-wav','old-wav','wrong-route','v1','v2','stinger','sidechain','draft-audition']) {
  const {h,s}=await ready();
  if(reason==='capability')h.bootstrap.capabilities.runtimeBundleExportV3=false;
  if(reason==='dirty')s.draft.dirty=true;if(reason==='unsaved')s.saved=false;if(reason==='no-wav')s.artifact=null;
  if(reason==='old-wav')s.artifact.revision--;if(reason==='wrong-route')s.artifact=artifact('custom');
  if(reason==='v1'||reason==='v2')s.draft={...s.draft,schema:`bugu.sme.web-draft/${reason}`,scenes:[]};
  if(reason==='draft-audition')s.artifact.draftAudition={schema:'bugu.sme.draft-audition/v1'};
  if(reason==='stinger')s.draft.stinger_overlay={definition:'{}'};if(reason==='sidechain')s.draft.fixed_sidechain={definition:'{}'};
  h.app.setSession(s);assert.equal(h.element('export-runtime').disabled,true,reason);h.click('export-runtime');await settle();assert.equal(h.posts().length,0,reason);
 }
 for(const cue of [false,true]) { const {h,s}=await ready();if(cue)s.draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',states:[]};h.app.setSession(s);assert.equal(h.element('export-runtime').disabled,false); }
});

test('repeated exports use one exact bounded request and preserve source/history/audio',async()=>{
 const {h,s}=await ready(),before=JSON.stringify(s),poll=deferred();
 h.element('audio-player').paused=false;
 h.fetchWith(url=>url.endsWith('/export-runtime')?ok({operationId:'export-op'}):poll.promise);
 h.click('export-runtime');h.click('export-runtime');await settle();
 assert.equal(h.posts().length,1);assert.deepEqual(JSON.parse(h.posts()[0].options.body),{requestId:'request-1',expectedRevision:2,artifactId:'artifact-default',expectedSourceSha256:sourceHash,expectedPolicySha256:policyHash});
 assert.equal(JSON.stringify(s),before);assert.equal(h.element('audio-player').paused,false);
 poll.resolve(rejected());await settle();
});

test('cancel is idempotent and cancelled/failed exports never fetch or expose a ZIP',async()=>{
 for(const status of ['cancelled','failed']) {
  const {h,s}=await ready(),poll=deferred(),cancel=deferred();
  h.fetchWith(url=>url.endsWith('/export-runtime')?ok({operationId:'export-op'}):url.endsWith('/cancel')?cancel.promise:url==='/api/operations/export-op'?poll.promise:url==='/api/sessions/session'?ok(s):rejected());
  h.click('export-runtime');await settle();h.click('cancel-operation');h.click('cancel-operation');await settle();assert.equal(h.posts().length,2);
  cancel.resolve(ok({}));poll.resolve(ok(terminal(status)));await settle();await settle();
  assert.equal(h.requests.some(r=>r.url.startsWith('/api/runtime-exports/')),false);assert.equal(h.element('download-runtime').hidden,true);
 }
});

test('successful ZIP is authenticated, hash checked and waits for an explicit download gesture',async()=>{
 const {h,s}=await ready();
 h.fetchWith(url=>url.endsWith('/export-runtime')?ok({operationId:'export-op'}):url==='/api/operations/export-op'?ok(terminal()):url==='/api/sessions/session'?ok(s):zipResponse());
 h.click('export-runtime');await waitForUi(()=>h.urls.length>0,'authenticated ZIP hash and blob publication');
 const read=h.requests.find(r=>r.url==='/api/runtime-exports/export-id');assert.equal(read.options.headers['X-Bugu-Token'],'test');assert.equal(h.urls.length,1);assert.equal(h.element('download-runtime').hidden,false);
 assert.equal(h.requests.some(r=>r.url.includes('token')),false);assert.match(h.element('runtime-export-status').textContent,/点击下载/);
 assert.equal(h.element('runtime-export-handoff').hidden,false);assert.match(h.element('runtime-export-handoff').value,new RegExp(portable().sha256));assert.match(h.element('runtime-export-handoff').value,/inspect-handoff/);assert.match(h.element('runtime-export-handoff').value,/reproduce-handoff/);assert.equal(h.element('runtime-export-handoff').value.includes('token='),false);
 h.click('download-runtime');assert.equal(h.posts().length,1);
 h.app.setSession({...s,revision:3});assert.equal(h.element('download-runtime').hidden,true);assert.equal(h.revoked.length,1);assert.equal(h.element('runtime-export-handoff').hidden,true);assert.equal(h.element('runtime-export-handoff').value,'');
});

test('late download and late completion cannot attach to another revision/session/artifact/route',async()=>{
 for(const change of ['session','revision','artifact','route','close']) {
  const {h,s}=await ready(),bytes=deferred();
  h.fetchWith(()=>({...zipResponse(),body:new ReadableStream({async start(controller){controller.enqueue(new Uint8Array(await bytes.promise));controller.close();}})}));
  const work=h.app.loadRuntimeExport(portable(),h.app.runtimeBinding());await settle();
  if(change==='route')custom(h);else if(change==='close')h.click('close-project');else h.app.setSession({...s,...(change==='session'?{id:'new'}:change==='revision'?{revision:3}:{artifact:{...s.artifact,id:'new'}})});
  await settle();bytes.resolve(zip.buffer);await work;assert.equal(h.urls.length,0,change);assert.equal(h.element('download-runtime').hidden,true,change);assert.equal(h.element('runtime-export-handoff').value,'',change);
 }
 const {h,s}=await ready(),poll=deferred();
 h.fetchWith(url=>url.endsWith('/export-runtime')?ok({operationId:'export-op'}):url==='/api/operations/export-op'?poll.promise:ok(s));
 h.click('export-runtime');await settle();h.app.setSession({...s,id:'new'});poll.resolve(ok(terminal()));for(let i=0;i<4;i++)await settle();
 assert.equal(h.app.getSession().id,'new');assert.equal(h.requests.some(r=>r.url.startsWith('/api/runtime-exports/')),false);
});

test('corrupt hash/framing, unsafe filename, wrong binding and network errors never create download URLs',async()=>{
 for(const failure of ['hash','length','encoding','filename','revision','network']) {
  const {h}=await ready();const record=portable(failure==='filename'?{filename:'../evil.zip'}:failure==='revision'?{revision:3}:{});
  h.fetchWith(()=>failure==='network'?rejected():failure==='hash'?zipResponse(Uint8Array.from([1,2,3,4,5,6,7,8])):failure==='length'?zipResponse(zip,{'Content-Length':'999'}):failure==='encoding'?zipResponse(zip,{'Content-Encoding':'gzip'}):zipResponse());
  await h.app.loadRuntimeExport(record,h.app.runtimeBinding());assert.equal(h.urls.length,0,failure);assert.equal(h.element('runtime-export-handoff').value,'',failure);assert.match(h.element('notice-text').textContent,/失败/);assert.equal(h.element('export-runtime').disabled,false);
 }
});

test('custom WAV copy distinguishes saved default from temporary route and reopening is local config only',async()=>{
 const {h}=await ready('custom');assert.equal(h.element('export-runtime').disabled,false);
 assert.match(h.element('runtime-export-route').textContent,/保存的默认路线：start → middle → end/);assert.match(h.element('runtime-export-route').textContent,/WAV 临时自定义路线：start → end/);
 assert.match(html,/受信任的本地启动配置中登记 project\//);assert.match(html,/显式导入入口/);
});

test('export admission failure clears busy state; uncertain retries preserve the same request identity',async()=>{
 for(const status of [400,503]) {
  const {h}=await ready();h.fetchWith(()=>rejected(status));h.click('export-runtime');await settle();
  if(status===400){assert.equal(h.app.getPending(),null);assert.equal(h.element('export-runtime').disabled,false);}
  else {const original=JSON.parse(h.posts()[0].options.body);assert.equal(h.app.getPending().uncertain,true);h.click('export-runtime');assert.equal(h.posts().length,1);h.click('retry-operation');await settle();assert.equal(h.posts().length,2);assert.deepEqual(JSON.parse(h.posts()[1].options.body),original);}
 }
});

test('asynchronous recovery identity refresh cannot send export for a newer session',async()=>{
 const {h,s}=await ready(),recovery=deferred();h.app.forgetRecovery();h.recoveryWith(()=>recovery.promise);
 h.click('export-runtime');h.click('export-runtime');h.app.setSession({...s,id:'new'});
 recovery.resolve(ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));await settle();await settle();assert.equal(h.posts().length,0);
});

test('pagehide aborts ZIP bytes and revokes ready downloads without automatic re-download on return',async()=>{
 const {h}=await ready();h.fetchWith(()=>zipResponse());await h.app.loadRuntimeExport(portable(),h.app.runtimeBinding());
 assert.equal(h.urls.length,1);h.emitWindow('pagehide');h.app.render();assert.equal(h.revoked.length,1);assert.equal(h.element('download-runtime').hidden,true);
 const requests=h.requests.length;h.emitWindow('pageshow',{persisted:false});assert.equal(h.requests.length,requests);
});

test('runtime descriptor, fixed framing and bounded streaming reject malformed delivery',async()=>{
 for(const failure of ['schema','route','bundle','url','type','transfer','oversize','short','limit']) {
  const {h}=await ready();
  const record=portable(failure==='schema'?{schema:'wrong'}:failure==='route'?{routeBindingSha256:'0'.repeat(64)}:failure==='bundle'?{bundleSha256:'bad'}:failure==='url'?{url:'https://evil.invalid'}:failure==='limit'?{bytes:24*1024*1024+1}:{});
  h.fetchWith(()=>zipResponse(failure==='oversize'?new Uint8Array(9):failure==='short'?new Uint8Array(7):zip,failure==='type'?{'Content-Type':'text/html'}:failure==='transfer'?{'Transfer-Encoding':'chunked'}:{}));
  await h.app.loadRuntimeExport(record,h.app.runtimeBinding());assert.equal(h.urls.length,0,failure);
 }
});
test('dismiss during pending completion or download suppresses stale URL, ready dismissal revokes',async()=>{
 const {h,s}=await ready(),poll=deferred();
 h.fetchWith(url=>url.endsWith('/export-runtime')?ok({operationId:'export-op'}):url==='/api/operations/export-op'?poll.promise:url==='/api/sessions/session'?ok(s):zipResponse());
 h.click('export-runtime');await settle();h.click('dismiss-runtime');poll.resolve(ok(terminal()));for(let i=0;i<6;i++)await settle();assert.equal(h.urls.length,0);
 await h.app.loadRuntimeExport(portable(),h.app.runtimeBinding());assert.equal(h.urls.length,1);h.click('dismiss-runtime');assert.equal(h.revoked.length,1);assert.equal(h.element('download-runtime').hidden,true);
 const bytes=deferred();h.fetchWith(()=>({...zipResponse(),body:new ReadableStream({async start(controller){controller.enqueue(new Uint8Array(await bytes.promise));controller.close();}})}));
 const work=h.app.loadRuntimeExport(portable(),h.app.runtimeBinding());await settle();h.click('dismiss-runtime');bytes.resolve(zip.buffer);await work;assert.equal(h.urls.length,1);
});

test('source, policy, complete artifact proof and capability changes retire verified downloads',async()=>{
 for(const change of ['source','policy','proof','capability']) {
  const {h,s}=await ready();h.fetchWith(()=>zipResponse());await h.app.loadRuntimeExport(portable(),h.app.runtimeBinding());assert.equal(h.urls.length,1);
  if(change==='source')s.draft.draft_sha256='0'.repeat(64);
  if(change==='policy')s.draft.policy_sha256='0'.repeat(64);
  if(change==='proof')s.artifact.routeAudition.routeBindingSha256='0'.repeat(64);
  if(change==='capability')h.bootstrap.capabilities.runtimeBundleExportV3=false;
  h.app.render();assert.equal(h.revoked.length,1,change);assert.equal(h.element('download-runtime').hidden,true,change);
 }
});
test('cancel requested successful completion and unpersisted receipt never expose runtime ZIP',async()=>{
 for(const changes of [{cancelRequested:true},{receiptStatus:'failed'}]) {
  const {h,s}=await ready();h.fetchWith(url=>url.endsWith('/export-runtime')?ok({operationId:'export-op'}):url==='/api/operations/export-op'?ok(terminal('succeeded',changes)):ok(s));
  h.click('export-runtime');for(let i=0;i<6;i++)await settle();assert.equal(h.urls.length,0);assert.equal(h.requests.some(r=>r.url.startsWith('/api/runtime-exports/')),false);
 }
});

test('pagehide before pending completion prevents hidden-page URL creation',async()=>{
 const {h,s}=await ready(),poll=deferred();h.fetchWith(url=>url.endsWith('/export-runtime')?ok({operationId:'export-op'}):url==='/api/operations/export-op'?poll.promise:url==='/api/sessions/session'?ok(s):zipResponse());
 h.click('export-runtime');await settle();h.emitWindow('pagehide');poll.resolve(ok(terminal()));for(let i=0;i<6;i++)await settle();assert.equal(h.urls.length,0);assert.equal(h.requests.some(r=>r.url.startsWith('/api/runtime-exports/')),false);
});

async function comboReady() {
 const h=await harness({capabilities:{runtimeBundleExportV3:false,constantTempoStingerBuildV1:true,constantTempoStingerRuntimeExportV1:true}}),s=graphSession({artifact:artifact()});
 Object.assign(s.draft,{constant_tempo:constantTempoFacts(128),constant_tempo_stinger_edit:{schema:'bugu.sme.constant-tempo-stinger-edit/v1'},stinger_overlay:{definition:JSON.stringify({schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:'ffffffffffffffff',source_path:'media/stinger.wav',audio_sha256:'a'.repeat(64),frames:12000,sync:'next_bar'}),runtime_qualified:false,requires_explicit_overlay_bundle:true}});
 delete s.artifact.routeAudition;s.artifact.constantTempoStinger={schema:'bugu.sme.constant-tempo-stinger-artifact/v1',bpm:128};s.artifact.overlay={eventId:'ffffffffffffffff',sync:'next_bar',requestedFrame:32768,effectiveFrame:90000,boundaryFrame:360000,drainedFrame:366000,acknowledged:true};h.app.setSession(s);return {h,s};
}
test('versioned tempo Stinger runtime ZIP verifies new schema and draft binding with distinct handoff instructions',async()=>{
 const {h,s}=await comboReady(),record=portable({schema:'bugu.sme.constant-tempo-stinger-runtime-export/v1'});
 assert.equal(h.element('export-runtime').disabled,false);
 h.fetchWith(url=>url.endsWith('/export-runtime')?ok({operationId:'export-op'}):url==='/api/operations/export-op'?ok(terminal('succeeded',{runtimeExport:record})):url==='/api/sessions/session'?ok(s):zipResponse());
 h.click('export-runtime');for(let i=0;i<8;i++)await settle();
 assert.equal(h.urls.length,1);assert.equal(h.element('download-runtime').hidden,false);const caption=h.element('runtime-export-handoff').value;assert.match(caption,/恒定速度 Stinger/);assert.match(caption,/明确匹配/);assert.match(caption,new RegExp(zipHash));assert.doesNotMatch(caption,/inspect-handoff|reproduce-handoff/);
 h.element('stinger-trigger-frame').value='33024';h.element('stinger-trigger-frame').emit('input');assert.equal(h.element('download-runtime').hidden,true);assert.equal(h.element('runtime-export-handoff').hidden,true);assert.equal(h.revoked.length,1);
});
test('tempo Stinger runtime export refuses legacy schema and mismatched default-route binding before fetching bytes',async()=>{
 for(const changes of [{schema:'bugu.sme.runtime-export/v1'},{routeBindingSha256:'1'.repeat(64)}]){
  const {h}=await comboReady();h.fetchWith(()=>zipResponse());await h.app.loadRuntimeExport(portable({schema:'bugu.sme.constant-tempo-stinger-runtime-export/v1',...changes}),h.app.runtimeBinding());assert.equal(h.urls.length,0);assert.equal(h.requests.some(r=>r.url.startsWith('/api/runtime-exports/')),false);
 }
});

test('authored runtime ZIP has its own capability, script binding and independent native consumer instructions',async()=>{
 const h=await harness({capabilities:{runtimeBundleExportV3:false,authoredTimingBuildV1:true,authoredTimingRuntimeExportV1:true}}),s=graphSession({actionCount:0,artifact:artifact()});
 Object.assign(s.draft,{authored_timing_edit:{schema:'bugu.sme.authored-timing-edit/v1'},authored_timing:{loop_frames:96000,regions:[{}],exit_cues:[],transitions:[]}});
 delete s.artifact.routeAudition;s.artifact.authoredTiming={schema:'bugu.sme.authored-scene-artifact/v1',projectSha256:sourceHash,policySha256:policyHash,sourceProvenanceSha256:s.draft.provenance_sha256,bankSha256:'a'.repeat(64),timingSha256:'b'.repeat(64),loopFrames:96000,regionCount:1,overlaySha256:null,audioSha256:null,sidechainSha256:null};
 h.app.setSession(s);
 assert.equal(h.element('export-runtime').disabled,false,h.element('export-runtime').title);
 const good=portable({schema:'bugu.sme.authored-runtime-export/v1',routeBindingSha256:s.draft.script_sha256});
 h.fetchWith(()=>zipResponse());
 await h.app.loadRuntimeExport({...good,routeBindingSha256:'0'.repeat(64)},h.app.runtimeBinding());assert.equal(h.urls.length,0);
 await h.app.loadRuntimeExport({...good,schema:'bugu.sme.runtime-export/v1'},h.app.runtimeBinding());assert.equal(h.urls.length,0);
 await h.app.loadRuntimeExport(good,h.app.runtimeBinding());assert.equal(h.urls.length,1);
 assert.match(h.element('runtime-export-handoff').value,/sme-authored-scene-project-v1/);assert.doesNotMatch(h.element('runtime-export-handoff').value,/inspect-handoff|reproduce-handoff/);
 h.bootstrap.capabilities.authoredTimingRuntimeExportV1=false;h.app.render();assert.equal(h.revoked.length,1);assert.equal(h.element('export-runtime').disabled,true);
});
