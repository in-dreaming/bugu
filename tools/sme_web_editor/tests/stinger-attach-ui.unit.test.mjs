import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
import {waitForUi,digestForUiTest} from './ui-async-test-support.mjs';
// Synthetic production app/component DOM and network ownership tests. Not browser, native PCM or layout qualification.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { webcrypto } from 'node:crypto';
import { sameConstantTempo, constantTempoFacts } from '../constant_tempo.ts';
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
const appSource=strip(await readFile(new URL('../web/app.ts',import.meta.url),'utf8')).replace('void initialize();',`globalThis.app={capturePreparedHandoff,getPrepared:()=>mediaPreparedFile,initialize,setSession,render,destroyRoute:()=>routeAudition.destroy(),routeSelection:()=>routeAudition.selection(),loadAudio,isAudioCurrent,submitPending,cancelOperation,getPending:()=>pending,getSession:()=>session,finishOperation,refreshRecovery,startOperation,sendCommand,prepBusy:value=>{setPreparationBusy(value);render();},busy:value=>{loading=value;render();},forgetRecovery:()=>{recovery=null;recoveryUnavailable=true;}};`);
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
 const bootstrap={projects:[],recipes:[],capabilities:{constantTempoStingerAttachV1:true,mediaUpdateV3:true,graphCheckpointV3:true,wavPreparationV1:true,draftAuditionV3:true,portableProjectExportV3:true,explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,maxActions:15,maxGenerations:8,...capabilities},limits:{}};
 class LocalURL extends URL { static createObjectURL(){const url=`blob:verified-${urls.length}`;urls.push(url);return url;} static revokeObjectURL(url){revoked.push(url);} }
 const context=vm.createContext({isAuthoredTiming,sameConstantTempo,setPreparationBusy:value=>{preparationBusy=value;},mountWavPreparation:options=>{preparationContext=options.context;return {update(){},busy:()=>preparationBusy,isOpen:()=>false};},mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:{digest:digestForUiTest}},setTimeout,
 document:{getElementById:find,createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener:(...args)=>windowEvents.addEventListener(...args),setTimeout},history:{state:null,replaceState(){}},sessionStorage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value),removeItem:key=>values.delete(key)},
 fetch:async(url,options)=>{requests.push({url,options});if(url==='/api/bootstrap')return ok(bootstrap);if(url==='/api/recovery')return recoveryRead();if(restoreSession&&url===`/api/sessions/${restoreSession.id}`)return ok(restoreSession);return fetchOther(url,options);}});
 const routeSource=strip(await readFile(new URL('../web/route_audition.ts',import.meta.url),'utf8'));
 vm.runInContext(routeSource,context); vm.runInContext(appSource,context); await context.app.initialize();
 return {preparationContext:()=>preparationContext(),app:context.app,element:find,requests,values,bootstrap,urls,revoked,emitWindow:(...args)=>windowEvents.emit(...args),fetchWith:value=>{fetchOther=value;},recoveryWith:value=>{recoveryRead=value;},posts:()=>requests.filter(x=>x.options?.method==='POST'),click:id=>find(id).emit('click'),change(id,value){find(id).value=value;find(id).emit('change');}};
}
const flush=async()=>{for(let i=0;i<8;i++)await settle();};
function checkpointOpen(h,name='continued') { h.click('checkpoint-project');h.element('checkpoint-name').value=name;h.element('checkpoint-ack').checked=true; }
function submit(h) { h.element('checkpoint-form').emit('submit'); }
function copy(s) {return {...s,projectId:'copy',projectName:'continued',revision:s.revision+1,actionCount:0,generation:0,saved:true,artifact:null,draft:{...s.draft,dirty:false,source_dirty:false,history_dirty:false,generation:0,document_revision:1,saved_revision:1,can_undo:false,can_redo:false}};}
function receipt(s,extra={}) {return {id:'checkpoint-op',kind:'checkpoint',status:'succeeded',phase:'complete',cancellable:false,cancelRequested:false,sessionId:s.id,session:s,receiptStatus:'persisted',diagnostics:[],...extra};}

function open(h) { h.click('media-update-project'); h.change('media-update-sound','sound-start'); h.element('media-update-name').value='updated';h.element('media-update-license').value='My recording, owned rights';h.element('media-update-file').files=[{name:'prepared.wav',size:4,arrayBuffer:async()=>new Uint8Array([1,2,3,4]).buffer}];h.element('media-update-ack').checked=true; }
function mediaSubmit(h) {h.element('media-update-form').emit('submit');}
function mediaReceipt(s,extra={}) {return {...receipt(s),id:'media-op',kind:'media-update',...extra};}

function wavFile(name='击打.wav',frames=64) {
 const data=new ArrayBuffer(44+frames*2),bytes=new Uint8Array(data),v=new DataView(data);
 for(const [offset,text] of [[0,'RIFF'],[8,'WAVE'],[12,'fmt '],[36,'data']])bytes.set(new TextEncoder().encode(text),offset);
 v.setUint32(4,data.byteLength-8,true);v.setUint32(16,16,true);v.setUint16(20,1,true);v.setUint16(22,1,true);v.setUint32(24,48000,true);v.setUint32(28,96000,true);v.setUint16(32,2,true);v.setUint16(34,16,true);v.setUint32(40,frames*2,true);
 return {name,size:data.byteLength,arrayBuffer:async()=>data};
}
function attachSession() {const s=graphSession();s.draft.constant_tempo=constantTempoFacts(128);return s;}
function attachOpen(h,file=wavFile()) {
 const sync=h.element('stinger-attach-sync');sync.replaceChildren(new Option('立即','immediate'),new Option('拍','next_beat'),new Option('小节','next_bar'));
 h.click('stinger-attach-project');h.element('stinger-attach-file').files=[file];h.element('stinger-attach-name').value='attached';h.element('stinger-attach-id').value='ffffffffffffffff';sync.value='next_bar';h.element('stinger-attach-rights').checked=true;h.element('stinger-attach-ack').checked=true;
}
function attachSubmit(h) {h.element('stinger-attach-form').emit('submit');}
function attachReceipt(s,extra={}) {return {...receipt(s),id:'attach-op',kind:'stinger-attach',...extra};}
function routeAttach(h,next) {h.fetchWith(url=>url.endsWith('/stinger-attach')?ok({operationId:'attach-op'}):url==='/api/operations/attach-op'?ok(attachReceipt(next)):url==='/api/sessions/session'?ok(next):rejected());}
test('first attachment uploads exact canonical WAV and escaped header once, opens clean copy without playback',async()=>{
 const h=await harness(),s=attachSession(),file=wavFile(),next=copy(s);h.app.setSession(s);routeAttach(h,next);attachOpen(h,file);attachSubmit(h);attachSubmit(h);await flush();
 assert.equal(h.posts().length,1);const post=h.posts()[0];assert.equal(post.url,'/api/sessions/session/stinger-attach');const m=JSON.parse(decodeURIComponent(post.options.headers['X-Bugu-Stinger-Attach']));
 assert.equal(m.schema,'bugu.sme.constant-tempo-stinger-attach-upload/v1');assert.equal(m.filename,'击打.wav');assert.equal(m.inputBytes,file.size);assert.equal(m.license,'user-declared');assert.equal(m.acknowledged,true);assert.equal(m.instanceId,'launch');assert.equal(m.stingerId,'ffffffffffffffff');assert.equal(m.sync,'next_bar');assert.equal(m.expectedRevision,s.revision);assert.equal(m.expectedPlanSha256,s.draft.plan_sha256);assert.equal(m.expectedDraftSha256,s.draft.draft_sha256);assert.match(m.inputSha256,/^[a-f0-9]{64}$/);
 assert.deepEqual(new Uint8Array(await post.options.body.arrayBuffer()),new Uint8Array(await file.arrayBuffer()));assert.equal(h.app.getSession().projectId,'copy');assert.equal(h.app.isAudioCurrent(),false);assert.match(h.element('notice-text').textContent,/Stinger.*原项目.*未自动播放/);
});
test('gate requires explicit capability and clean ordinary constant BPM; old edit/build pins cannot enable it',async()=>{
 for(const invalid of ['capability','no-tempo','cue','overlay','sidechain','dirty','source','history','unsaved','marker','hash']) {
  const h=await harness({capabilities:invalid==='capability'?{constantTempoStingerAttachV1:false,constantTempoStingerEditV1:true,constantTempoStingerBuildV1:true}:{}}),s=attachSession();
  if(invalid==='no-tempo')delete s.draft.constant_tempo;if(invalid==='cue')s.draft.cue_timing={states:[]};if(invalid==='overlay')s.draft.stinger_overlay={definition:'{}'};if(invalid==='sidechain')s.draft.fixed_sidechain={definition:'{}'};if(invalid==='dirty')s.draft.dirty=true;if(invalid==='source')s.draft.source_dirty=true;if(invalid==='history')s.draft.history_dirty=true;if(invalid==='unsaved')s.saved=false;if(invalid==='marker')s.draft.constant_tempo_stinger_edit={schema:'bugu.sme.constant-tempo-stinger-edit/v1'};if(invalid==='hash')s.draft.plan_sha256='bad';
  h.app.setSession(s);assert.equal(h.element('stinger-attach-project').disabled,true,invalid);h.click('stinger-attach-project');assert.notEqual(h.element('stinger-attach-dialog').open,true,invalid);assert.equal(h.posts().length,0);
 }
});
test('file, name, stable ID and quantization changes revoke both consent checkboxes',async()=>{
 for(const field of ['file','name','id','sync']) {const h=await harness();h.app.setSession(attachSession());attachOpen(h);h.element('stinger-attach-'+field).emit(field==='file'||field==='sync'?'change':'input');assert.equal(h.element('stinger-attach-rights').checked,false);assert.equal(h.element('stinger-attach-ack').checked,false);attachSubmit(h);await flush();assert.equal(h.posts().length,0);}
});
test('reject missing consent, malformed/oversize WAV, invalid IDs and filename before upload',async()=>{
 for(const invalid of ['rights','ack','missing','large','format','zero','uppercase','short','long-name']) {const h=await harness();h.app.setSession(attachSession());attachOpen(h);if(invalid==='rights'||invalid==='ack')h.element('stinger-attach-'+invalid).checked=false;if(invalid==='missing')h.element('stinger-attach-file').files=[];if(invalid==='large')h.element('stinger-attach-file').files=[wavFile('large.wav',48001)];if(invalid==='format')h.element('stinger-attach-file').files=[{name:'bad.wav',size:46,arrayBuffer:async()=>new ArrayBuffer(46)}];if(invalid==='zero')h.element('stinger-attach-id').value='0000000000000000';if(invalid==='uppercase')h.element('stinger-attach-id').value='FFFFFFFFFFFFFFFF';if(invalid==='short')h.element('stinger-attach-id').value='ff';if(invalid==='long-name')h.element('stinger-attach-file').files=[wavFile('啊'.repeat(100)+'.wav')];attachSubmit(h);await flush();assert.equal(h.posts().length,0,invalid);assert.equal(h.element('stinger-attach-error').hidden,false,invalid);}
});
test('cancel, Escape, Back and changed project during file read invalidate async upload',async()=>{
 for(const action of ['cancel','escape','back','pagehide','session','selection','consent']) {const h=await harness(),delay=deferred(),file=wavFile();h.app.setSession(attachSession());attachOpen(h,{...file,arrayBuffer:()=>delay.promise});attachSubmit(h);await settle();if(action==='cancel')h.click('stinger-attach-cancel');if(action==='escape')h.element('stinger-attach-dialog').emit('cancel');if(action==='back')h.emitWindow('popstate');if(action==='pagehide')h.emitWindow('pagehide');if(action==='consent'){h.element('stinger-attach-ack').checked=false;h.element('stinger-attach-ack').emit('change');}if(action==='session')h.app.setSession({...attachSession(),id:'new-session'});if(action==='selection')h.element('stinger-attach-file').emit('change');delay.resolve(await file.arrayBuffer());await flush();assert.equal(h.posts().length,0,action);}
});
test('late successful attachment does not overwrite newer project',async()=>{
 const h=await harness(),s=attachSession(),next=copy(s),delay=deferred();h.app.setSession(s);h.fetchWith(url=>url.endsWith('/stinger-attach')?ok({operationId:'attach-op'}):delay.promise);attachOpen(h);attachSubmit(h);await flush();h.app.setSession({...s,id:'new-session'});delay.resolve(ok(attachReceipt(next)));await flush();assert.equal(h.app.getSession().id,'new-session');assert.match(h.element('notice-text').textContent,/未切换项目/);
});
test('unknown receipt or mismatched operation identity retains pending and never applies publication',async()=>{
 for(const extra of [{receiptStatus:'unknown'},{publication:{status:'unknown'}},{kind:'checkpoint'},{id:'other-op'},{admission:{poisoned:true}}]) {const h=await harness(),s=attachSession(),next=copy(s);h.app.setSession(s);h.fetchWith(url=>url.endsWith('/stinger-attach')?ok({operationId:'attach-op'}):ok(attachReceipt(next,extra)));attachOpen(h);attachSubmit(h);await waitForUi(()=>h.app.getPending()?.uncertain===true,'attachment receipt rejection after upload hashing');assert.equal(h.app.getSession().projectId,s.projectId);assert.equal(h.app.getPending()?.uncertain,true);assert.equal(h.element('cancel-operation').hidden,true);}
});
test('refresh restores same WAV/request ID, rejects wrong file and refuses a different server',async()=>{
 const h=await harness(),s=attachSession(),file=wavFile();h.app.setSession(s);h.fetchWith(()=>{throw new TypeError('connection lost');});attachOpen(h,file);attachSubmit(h);await flush();const original=h.app.getPending();assert.ok(original);const saved=h.values.get('bugu.editor.pending');
 const restored=await harness({stored:[['bugu.editor.pending',saved]]});await flush();assert.equal(restored.posts().length,0);assert.equal(restored.element('stinger-attach-retry').hidden,false);restored.element('stinger-attach-retry-file').files=[wavFile('wrong.wav')];restored.element('stinger-attach-retry-file').emit('change');await flush();assert.equal(restored.posts().length,0);
 restored.fetchWith(()=>{throw new TypeError('still lost');});restored.element('stinger-attach-retry-file').files=[file];restored.element('stinger-attach-retry-file').emit('change');await flush();assert.equal(restored.posts().length,1);const retried=JSON.parse(decodeURIComponent(restored.posts()[0].options.headers['X-Bugu-Stinger-Attach']));assert.equal(retried.requestId,original.requestId);assert.equal(retried.inputSha256,original.body.manifest.inputSha256);
 restored.recoveryWith(async()=>ok({scope:'current-server',instanceId:'other-launch',sessions:[],warnings:[],active:null}));await restored.app.refreshRecovery();await restored.app.submitPending();assert.equal(restored.posts().length,1);
});

test('server instance_mismatch denial retains original request for inspection and never assumes it failed',async()=>{
 const h=await harness();h.app.setSession(attachSession());h.fetchWith(()=>({ok:false,status:409,json:async()=>({error:{code:'instance_mismatch',message:'Different server instance.'}})}));attachOpen(h);attachSubmit(h);await flush();assert.equal(h.posts().length,1);assert.equal(h.app.getPending()?.kind,'stinger-attach');assert.equal(h.app.getPending()?.uncertain,true);assert.match(h.element('notice-text').textContent,/尚未确认/);
});

test('attachment dialog discloses versioned editing limits before confirmation',()=>{
 assert.match(html, /aria-describedby="stinger-attach-description stinger-attach-limits"/);
 const text=html.match(/<p id="stinger-attach-limits"[^>]*>([^<]+)<\/p>/)?.[1];
 assert.ok(text);assert.match(text,/旧版工具仍仅开放增益和 Stinger 参数编辑/);assert.match(text,/具备独立 Stinger 编排能力时/);assert.match(text,/试听、保存/);assert.match(text,/两者均不开放继续编辑副本、音源更新、Cue、侧链或 Live/);assert.match(text,/回到原普通项目修改并保存，再重新添加 Stinger/);assert.match(text,/原项目保持不变/);
});
