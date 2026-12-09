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
const appSource=strip(await readFile(new URL('../web/app.ts',import.meta.url),'utf8')).replace('void initialize();',`globalThis.app={initialize,setSession,render,importProject,loadPortableExport,portableBinding,destroyRoute:()=>routeAudition.destroy(),routeSelection:()=>routeAudition.selection(),loadAudio,isAudioCurrent,submitPending,cancelOperation,getPending:()=>pending,getSession:()=>session,busy:value=>{loading=value;render();},forgetRecovery:()=>{recovery=null;recoveryUnavailable=true;}};`);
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
 const bootstrap={projects:[],recipes:[],capabilities:{explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,portableProjectExportV3:true,portableProjectImportV3:true,maxActions:15,maxGenerations:8,...capabilities},limits:{}};
 class LocalURL extends URL { static createObjectURL(){const url=`blob:verified-${urls.length}`;urls.push(url);return url;} static revokeObjectURL(url){revoked.push(url);} }
 const context=vm.createContext({isAuthoredTiming,mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:webcrypto.subtle},setTimeout,
 document:{getElementById:find,createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener:(...args)=>windowEvents.addEventListener(...args),setTimeout},history:{state:null,replaceState(){}},sessionStorage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value),removeItem:key=>values.delete(key)},
 fetch:async(url,options)=>{requests.push({url,options});if(url==='/api/bootstrap')return ok(bootstrap);if(url==='/api/recovery')return recoveryRead();if(restoreSession&&url===`/api/sessions/${restoreSession.id}`)return ok(restoreSession);return fetchOther(url,options);}});
 const routeSource=strip(await readFile(new URL('../web/route_audition.ts',import.meta.url),'utf8'));
 vm.runInContext(routeSource,context); vm.runInContext(appSource,context); await context.app.initialize();
 return {app:context.app,element:find,requests,values,bootstrap,urls,revoked,emitWindow:(...args)=>windowEvents.emit(...args),fetchWith:value=>{fetchOther=value;},recoveryWith:value=>{recoveryRead=value;},posts:()=>requests.filter(x=>x.options?.method==='POST'),click:id=>find(id).emit('click'),change(id,value){find(id).value=value;find(id).emit('change');}};
}

const bytes=Uint8Array.from([80,75,3,4,0,0,0,0]);
const hash=Buffer.from(await webcrypto.subtle.digest('SHA-256',bytes)).toString('hex');
function file(changes={}) { return {name:'project.zip',size:bytes.length,arrayBuffer:async()=>bytes.buffer,...changes}; }
function choose(h,f=file(),name='Imported Project') {h.element('import-file').files=[f];h.element('import-file').emit('change');h.element('import-name').value=name;}
function submit(h) {h.element('import-form').emit('submit');}
async function flush() {for(let i=0;i<8;i++)await settle();}

test('local ZIP is explicit, bounded, capability gated and posts raw bytes with identity headers',async()=>{
 const h=await harness();const f=file();choose(h,f);assert.equal(h.posts().length,0);
 h.fetchWith(()=>rejected());submit(h);submit(h);await flush();assert.equal(h.posts().length,1);
 const {url,options}=h.posts()[0];assert.equal(url,'/api/projects/import');assert.equal(options.body,f);
 assert.deepEqual({...options.headers},{'Content-Type':'application/zip','X-Bugu-Token':'test','X-Bugu-Request-Id':'request-1','X-Bugu-Import-Name':encodeURIComponent('Imported Project'),'X-Bugu-Archive-Sha256':hash,'X-Bugu-Archive-Bytes':'8','X-Bugu-Instance-Id':'launch'});
 const saved=JSON.parse(h.values.get('bugu.editor.pending'));assert.deepEqual(saved.body,{name:'Imported Project',archiveSha256:hash,archiveBytes:8,instanceId:'launch'});
 for(const bad of [file({name:'audio.wav'}),file({size:0}),file({size:32*1024*1024+1})]) {const x=await harness();choose(x,bad);submit(x);await flush();assert.equal(x.posts().length,0);}
 const x=await harness({capabilities:{portableProjectImportV3:false}});choose(x);submit(x);await flush();assert.equal(x.posts().length,0);
});

test('file reads are invalidated by newer file, session, and pagehide',async()=>{
 for(const action of ['file','session','pagehide']) {
  const h=await harness(),read=deferred();choose(h,file({arrayBuffer:()=>read.promise}));submit(h);await settle();
  if(action==='file')choose(h);if(action==='session')h.app.setSession(graphSession());if(action==='pagehide')h.emitWindow('pagehide');
  read.resolve(bytes.buffer);await flush();assert.equal(h.posts().length,0,action);
 }
});

test('dirty import requires confirmation and cancel leaves source unchanged',async()=>{
 for(const confirm of [false,true]) {
  const h=await harness();h.app.setSession(graphSession({draft:{...graphSession().draft,dirty:true}}));choose(h);h.fetchWith(()=>rejected());submit(h);await settle();assert.equal(h.posts().length,0);assert.equal(h.element('confirm-dialog').open,true);
  h.element('confirm-dialog').returnValue=confirm?'confirm':'cancel';h.element('confirm-dialog').close();await flush();assert.equal(h.posts().length,confirm?1:0);
 }
});

test('ambiguous retries preserve original request and reject mismatched reselection',async()=>{
 const h=await harness();choose(h);h.fetchWith(()=>rejected());submit(h);await flush();const original=h.posts()[0];assert.equal(h.app.getPending().uncertain,true);
 h.click('retry-operation');await flush();assert.equal(h.posts().length,2);assert.deepEqual(h.posts()[1].options.headers,original.options.headers);
 choose(h,file({arrayBuffer:async()=>Uint8Array.from([80,75,9,4,0,0,0,0]).buffer}));submit(h);await flush();assert.equal(h.posts().length,2);assert.match(h.element('notice-text').textContent,/不符/);
});

test('refresh never auto uploads; same hash reselection resumes original identity; wrong instance cannot retry',async()=>{
 const saved={kind:'import',serverInstanceId:'launch',requestId:'original',path:'/api/projects/import',body:{name:'Original',archiveSha256:hash,archiveBytes:bytes.length,instanceId:'launch'},operationId:null,phase:'preparing',cancellable:false,cancelRequested:false,uncertain:true};
 for(const instance of ['launch','old-launch']) {
  const h=await harness({stored:[['bugu.editor.pending',JSON.stringify({...saved,serverInstanceId:instance})]]});assert.equal(h.posts().length,0);assert.match(h.element('notice-text').textContent,instance==='launch'?/ZIP/:/不同/);
  h.click('retry-operation');await flush();assert.equal(h.posts().length,0);assert.ok(h.app.getPending());
  choose(h);h.fetchWith(()=>rejected());submit(h);await flush();assert.equal(h.posts().length,instance==='launch'?1:0);
  if(instance==='launch')assert.equal(h.posts()[0].options.headers['X-Bugu-Request-Id'],'original');
 }
});

test('successful import resets route and audio, keeps no imported WAV, and enables fresh build',async()=>{
 const h=await harness();h.app.setSession(graphSession());choose(h);
 const imported=graphSession({id:'imported',projectId:'imported-project',artifact:null});
 h.fetchWith(url=>url==='/api/projects/import'?ok({operationId:'import-op'}):url==='/api/operations/import-op'?ok({id:'import-op',kind:'import',sessionId:'imported',status:'succeeded',phase:'completed',cancellable:false,cancelRequested:false,receiptStatus:'persisted',diagnostics:[]}):url==='/api/sessions/imported'?ok(imported):rejected());
 submit(h);await flush();assert.equal(h.app.getSession().id,'imported');assert.equal(h.app.getSession().artifact,null);assert.equal(h.app.getPending(),null);assert.equal(h.element('build').disabled,false);assert.match(h.element('notice-text').textContent,/重新构建/);
 assert.equal(h.requests.some(r=>r.url.includes('/artifacts/')),false);
});


test('definitive admission rejection releases import, while instance mismatch retains original request',async()=>{
 for(const mismatch of [false,true]) {
  const h=await harness();choose(h);h.fetchWith(()=>mismatch?{ok:false,status:409,json:async()=>({error:{code:'import_instance_mismatch',message:'Wrong instance'}})}:rejected(400));submit(h);await flush();
  assert.equal(Boolean(h.app.getPending()),mismatch);assert.equal(h.element('import-project').disabled,false);
  if(mismatch)assert.equal(h.app.getPending().requestId,'request-1');
 }
});

test('late import operation cannot replace a newer session',async()=>{
 const h=await harness(),poll=deferred();choose(h);
 h.fetchWith(url=>url==='/api/projects/import'?ok({operationId:'import-op'}):poll.promise);
 submit(h);await flush();h.app.setSession(graphSession({id:'newer'}));
 poll.resolve(ok({id:'import-op',kind:'import',sessionId:'imported',status:'succeeded',phase:'completed',cancellable:false,cancelRequested:false,receiptStatus:'persisted',diagnostics:[]}));await flush();
 assert.equal(h.app.getSession().id,'newer');assert.equal(h.requests.some(r=>r.url==='/api/sessions/imported'),false);
});


test('admitted import publication is not optimistically cancellable',async()=>{
 const h=await harness(),poll=deferred();choose(h);
 h.fetchWith(url=>url==='/api/projects/import'?ok({operationId:'import-op'}):poll.promise);
 submit(h);await flush();assert.equal(h.app.getPending().operationId,'import-op');assert.equal(h.app.getPending().cancellable,false);assert.equal(h.element('cancel-operation').hidden,true);
 h.click('cancel-operation');await flush();assert.equal(h.posts().length,1);
 poll.resolve(rejected());await flush();
});
