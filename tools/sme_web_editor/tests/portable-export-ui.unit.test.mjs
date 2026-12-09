import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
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
const appSource=strip(await readFile(new URL('../web/app.ts',import.meta.url),'utf8')).replace('void initialize();',`globalThis.app={initialize,setSession,render,loadPortableExport,portableBinding,destroyRoute:()=>routeAudition.destroy(),routeSelection:()=>routeAudition.selection(),loadAudio,isAudioCurrent,submitPending,cancelOperation,getPending:()=>pending,getSession:()=>session,busy:value=>{loading=value;render();},forgetRecovery:()=>{recovery=null;recoveryUnavailable=true;}};`);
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
 const bootstrap={projects:[],recipes:[],capabilities:{explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,portableProjectExportV3:true,maxActions:15,maxGenerations:8,...capabilities},limits:{}};
 class LocalURL extends URL { static createObjectURL(){const url=`blob:verified-${urls.length}`;urls.push(url);return url;} static revokeObjectURL(url){revoked.push(url);} }
 const context=vm.createContext({isAuthoredTiming,mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:webcrypto.subtle},setTimeout,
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
const portable=(changes={})=>({id:'export-id',url:'/api/exports/export-id',filename:'portable-project-r2.zip',revision:2,sourceSha256:sourceHash,artifactId:'artifact-default',sha256:zipHash,bytes:zip.length,mediaType:'application/zip',...changes});
const zipResponse=(data=zip,headers={})=>({ok:true,headers:{get:name=>name in headers?headers[name]:name==='Content-Length'?String(zip.length):null},arrayBuffer:async()=>data.buffer});
const terminal=(status='succeeded',changes={})=>({id:'export-op',sessionId:'session',kind:'export',status,phase:'completed',cancellable:false,cancelRequested:false,receiptStatus:'persisted',diagnostics:[],portableExport:portable(),...changes});
async function ready(mode='default') { const h=await harness(),s=graphSession({artifact:artifact(mode)});h.app.setSession(s);if(mode==='custom'){custom(h);append(h,'end');}return {h,s}; }

test('export requires explicit capability, clean saved ordinary/Cue V3 and matching current WAV',async()=>{
 for(const reason of ['capability','dirty','unsaved','no-wav','old-wav','wrong-route','v1','v2','stinger','sidechain']) {
  const {h,s}=await ready();
  if(reason==='capability')h.bootstrap.capabilities.portableProjectExportV3=false;
  if(reason==='dirty')s.draft.dirty=true;if(reason==='unsaved')s.saved=false;if(reason==='no-wav')s.artifact=null;
  if(reason==='old-wav')s.artifact.revision--;if(reason==='wrong-route')s.artifact=artifact('custom');
  if(reason==='v1'||reason==='v2')s.draft={...s.draft,schema:`bugu.sme.web-draft/${reason}`,scenes:[]};
  if(reason==='stinger')s.draft.stinger_overlay={definition:'{}'};if(reason==='sidechain')s.draft.fixed_sidechain={definition:'{}'};
  h.app.setSession(s);assert.equal(h.element('export-project').disabled,true,reason);h.click('export-project');await settle();assert.equal(h.posts().length,0,reason);
 }
 for(const cue of [false,true]) { const {h,s}=await ready();if(cue)s.draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',states:[]};h.app.setSession(s);assert.equal(h.element('export-project').disabled,false); }
});

test('repeated exports use one exact bounded request and preserve source/history/audio',async()=>{
 const {h,s}=await ready(),before=JSON.stringify(s),poll=deferred();
 h.element('audio-player').paused=false;
 h.fetchWith(url=>url.endsWith('/export')?ok({operationId:'export-op'}):poll.promise);
 h.click('export-project');h.click('export-project');await settle();
 assert.equal(h.posts().length,1);assert.deepEqual(JSON.parse(h.posts()[0].options.body),{requestId:'request-1',expectedRevision:2,artifactId:'artifact-default',expectedSourceSha256:sourceHash,expectedPolicySha256:policyHash});
 assert.equal(JSON.stringify(s),before);assert.equal(h.element('audio-player').paused,false);
 poll.resolve(rejected());await settle();
});

test('cancel is idempotent and cancelled/failed exports never fetch or expose a ZIP',async()=>{
 for(const status of ['cancelled','failed']) {
  const {h,s}=await ready(),poll=deferred(),cancel=deferred();
  h.fetchWith(url=>url.endsWith('/export')?ok({operationId:'export-op'}):url.endsWith('/cancel')?cancel.promise:url==='/api/operations/export-op'?poll.promise:url==='/api/sessions/session'?ok(s):rejected());
  h.click('export-project');await settle();h.click('cancel-operation');h.click('cancel-operation');await settle();assert.equal(h.posts().length,2);
  cancel.resolve(ok({}));poll.resolve(ok(terminal(status)));await settle();await settle();
  assert.equal(h.requests.some(r=>r.url.startsWith('/api/exports/')),false);assert.equal(h.element('download-project').hidden,true);
 }
});

test('successful ZIP is authenticated, hash checked and waits for an explicit download gesture',async()=>{
 const {h,s}=await ready();
 h.fetchWith(url=>url.endsWith('/export')?ok({operationId:'export-op'}):url==='/api/operations/export-op'?ok(terminal()):url==='/api/sessions/session'?ok(s):zipResponse());
 h.click('export-project');for(let i=0;i<8;i++)await settle();
 const read=h.requests.find(r=>r.url==='/api/exports/export-id');assert.equal(read.options.headers['X-Bugu-Token'],'test');assert.equal(h.urls.length,1);assert.equal(h.element('download-project').hidden,false);
 assert.equal(h.requests.some(r=>r.url.includes('token')),false);assert.match(h.element('export-status').textContent,/点击下载/);
 h.click('download-project');assert.equal(h.posts().length,1);
 h.app.setSession({...s,revision:3});assert.equal(h.element('download-project').hidden,true);assert.equal(h.revoked.length,1);
});

test('late download and late completion cannot attach to another revision/session/artifact/route',async()=>{
 for(const change of ['session','revision','artifact','route','close']) {
  const {h,s}=await ready(),bytes=deferred();
  h.fetchWith(()=>({...zipResponse(),arrayBuffer:()=>bytes.promise}));
  const work=h.app.loadPortableExport(portable(),h.app.portableBinding());await settle();
  if(change==='route')custom(h);else if(change==='close')h.click('close-project');else h.app.setSession({...s,...(change==='session'?{id:'new'}:change==='revision'?{revision:3}:{artifact:{...s.artifact,id:'new'}})});
  await settle();bytes.resolve(zip.buffer);await work;assert.equal(h.urls.length,0,change);assert.equal(h.element('download-project').hidden,true,change);
 }
 const {h,s}=await ready(),poll=deferred();
 h.fetchWith(url=>url.endsWith('/export')?ok({operationId:'export-op'}):url==='/api/operations/export-op'?poll.promise:ok(s));
 h.click('export-project');await settle();h.app.setSession({...s,id:'new'});poll.resolve(ok(terminal()));for(let i=0;i<4;i++)await settle();
 assert.equal(h.app.getSession().id,'new');assert.equal(h.requests.some(r=>r.url.startsWith('/api/exports/')),false);
});

test('corrupt hash/framing, unsafe filename, wrong binding and network errors never create download URLs',async()=>{
 for(const failure of ['hash','length','encoding','filename','revision','network']) {
  const {h}=await ready();const record=portable(failure==='filename'?{filename:'../evil.zip'}:failure==='revision'?{revision:3}:{});
  h.fetchWith(()=>failure==='network'?rejected():failure==='hash'?zipResponse(Uint8Array.from([1,2,3,4,5,6,7,8])):failure==='length'?zipResponse(zip,{'Content-Length':'999'}):failure==='encoding'?zipResponse(zip,{'Content-Encoding':'gzip'}):zipResponse());
  await h.app.loadPortableExport(record,h.app.portableBinding());assert.equal(h.urls.length,0,failure);assert.match(h.element('notice-text').textContent,/失败/);assert.equal(h.element('export-project').disabled,false);
 }
});

test('custom WAV copy distinguishes saved default from temporary route and reopening is local config only',async()=>{
 const {h}=await ready('custom');assert.equal(h.element('export-project').disabled,false);
 assert.match(h.element('export-route').textContent,/保存的默认路线：start → middle → end/);assert.match(h.element('export-route').textContent,/WAV 临时自定义路线：start → end/);
 assert.match(html,/受信任的本地启动配置中登记 project\//);assert.match(html,/显式导入入口/);
});

test('export admission failure clears busy state; uncertain retries preserve the same request identity',async()=>{
 for(const status of [400,503]) {
  const {h}=await ready();h.fetchWith(()=>rejected(status));h.click('export-project');await settle();
  if(status===400){assert.equal(h.app.getPending(),null);assert.equal(h.element('export-project').disabled,false);}
  else {const original=JSON.parse(h.posts()[0].options.body);assert.equal(h.app.getPending().uncertain,true);h.click('export-project');assert.equal(h.posts().length,1);h.click('retry-operation');await settle();assert.equal(h.posts().length,2);assert.deepEqual(JSON.parse(h.posts()[1].options.body),original);}
 }
});

test('asynchronous recovery identity refresh cannot send export for a newer session',async()=>{
 const {h,s}=await ready(),recovery=deferred();h.app.forgetRecovery();h.recoveryWith(()=>recovery.promise);
 h.click('export-project');h.click('export-project');h.app.setSession({...s,id:'new'});
 recovery.resolve(ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));await settle();await settle();assert.equal(h.posts().length,0);
});

test('pagehide aborts ZIP bytes and revokes ready downloads without automatic re-download on return',async()=>{
 const {h}=await ready();h.fetchWith(()=>zipResponse());await h.app.loadPortableExport(portable(),h.app.portableBinding());
 assert.equal(h.urls.length,1);h.emitWindow('pagehide');h.app.render();assert.equal(h.revoked.length,1);assert.equal(h.element('download-project').hidden,true);
 const requests=h.requests.length;h.emitWindow('pageshow',{persisted:false});assert.equal(h.requests.length,requests);
});
