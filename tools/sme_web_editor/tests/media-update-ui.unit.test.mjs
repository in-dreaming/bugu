import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
import {waitForUi,digestForUiTest,controlledDigestGate} from './ui-async-test-support.mjs';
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
const appSource=strip(await readFile(new URL('../web/app.ts',import.meta.url),'utf8')).replace('void initialize();',`globalThis.app={capturePreparedHandoff,getPrepared:()=>mediaPreparedFile,initialize,setSession,render,destroyRoute:()=>routeAudition.destroy(),routeSelection:()=>routeAudition.selection(),loadAudio,isAudioCurrent,submitPending,cancelOperation,getPending:()=>pending,mediaIdle:()=>!mediaPreparing&&!polling&&!submitting,getSession:()=>session,finishOperation,refreshRecovery,startOperation,sendCommand,prepBusy:value=>{setPreparationBusy(value);render();},busy:value=>{loading=value;render();},forgetRecovery:()=>{recovery=null;recoveryUnavailable=true;}};`);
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
async function harness({capabilities={},stored=[],restoreSession=null,digest=digestForUiTest}={}) {
 preparationBusy=false;
 const elements=new Map();
 for(const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g))elements.set(match[2],new Element(match[1]));
 const find=id=>{ for(const root of elements.values()){if(root.id===id)return root; const found=root.querySelectorAll('button,select,option,input,p,div,ol,li,label,span,section,h2,h3,strong,form').find(x=>x.id===id);if(found)return found;} return elements.get(id); };
 const requests=[],values=new Map(stored),windowEvents=new Element(),urls=[],revoked=[]; let id=0,preparationContext;
 let recoveryRead=async()=>ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}),fetchOther=async()=>rejected();
 const bootstrap={projects:[],recipes:[],capabilities:{mediaUpdateV3:true,graphCheckpointV3:true,wavPreparationV1:true,draftAuditionV3:true,portableProjectExportV3:true,explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,maxActions:15,maxGenerations:8,...capabilities},limits:{}};
 class LocalURL extends URL { static createObjectURL(){const url=`blob:verified-${urls.length}`;urls.push(url);return url;} static revokeObjectURL(url){revoked.push(url);} }
 const context=vm.createContext({isAuthoredTiming,sameConstantTempo,setPreparationBusy:value=>{preparationBusy=value;},mountWavPreparation:options=>{preparationContext=options.context;return {update(){},busy:()=>preparationBusy,isOpen:()=>false};},mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:{digest}},setTimeout,
 document:{getElementById:find,createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener:(...args)=>windowEvents.addEventListener(...args),setTimeout},history:{state:null,replaceState(){}},sessionStorage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value),removeItem:key=>values.delete(key)},
 fetch:async(url,options)=>{requests.push({url,options});if(url==='/api/bootstrap')return ok(bootstrap);if(url==='/api/recovery')return recoveryRead();if(restoreSession&&url===`/api/sessions/${restoreSession.id}`)return ok(restoreSession);return fetchOther(url,options);}});
 const routeSource=strip(await readFile(new URL('../web/route_audition.ts',import.meta.url),'utf8'));
 vm.runInContext(routeSource,context); vm.runInContext(appSource,context); await context.app.initialize();
 return {preparationContext:()=>preparationContext(),app:context.app,element:find,requests,values,bootstrap,urls,revoked,emitWindow:(...args)=>windowEvents.emit(...args),fetchWith:value=>{fetchOther=value;},recoveryWith:value=>{recoveryRead=value;},posts:()=>requests.filter(x=>x.options?.method==='POST'),click:id=>find(id).emit('click'),change(id,value){find(id).value=value;find(id).emit('change');}};
}
// The UI's upload and retry handlers are async; eight zero-delay timers
// cannot establish completion of real WebCrypto or terminal-poll handling.
const mediaFinished=async(h,label)=>waitForUi(()=>h.app.mediaIdle(),label);

function checkpointOpen(h,name='continued') { h.click('checkpoint-project');h.element('checkpoint-name').value=name;h.element('checkpoint-ack').checked=true; }
function submit(h) { h.element('checkpoint-form').emit('submit'); }
function copy(s) {return {...s,projectId:'copy',projectName:'continued',revision:s.revision+1,actionCount:0,generation:0,saved:true,artifact:null,draft:{...s.draft,dirty:false,source_dirty:false,history_dirty:false,generation:0,document_revision:1,saved_revision:1,can_undo:false,can_redo:false}};}
function receipt(s,extra={}) {return {id:'checkpoint-op',kind:'checkpoint',status:'succeeded',phase:'complete',cancellable:false,cancelRequested:false,sessionId:s.id,session:s,receiptStatus:'persisted',diagnostics:[],...extra};}

function open(h) { h.click('media-update-project'); h.change('media-update-sound','sound-start'); h.element('media-update-name').value='updated';h.element('media-update-license').value='My recording, owned rights';h.element('media-update-file').files=[{name:'prepared.wav',size:4,arrayBuffer:async()=>new Uint8Array([1,2,3,4]).buffer}];h.element('media-update-ack').checked=true; }
function mediaSubmit(h) {h.element('media-update-form').emit('submit');}
function mediaReceipt(s,extra={}) {return {...receipt(s),id:'media-op',kind:'media-update',...extra};}
test('ordinary and Cue update uploads bounded bytes, stable target and exact declaration; opens clean copy',async()=>{
 for(const cue of [false,true]) {
 const h=await harness(),s=graphSession(); if(cue)s.draft.cue_timing={states:[]};s.draft.states[0].layers[0].path='media/start.wav';h.app.setSession(s);const next=copy(s);
 h.fetchWith(url=>url.endsWith('/update-media')?ok({operationId:'media-op'}):url==='/api/operations/media-op'?ok(mediaReceipt(next)):url==='/api/sessions/session'?ok(next):rejected());open(h);assert.match(h.element('media-update-target').textContent,/layer-start.*media\/start.wav/);mediaSubmit(h);mediaSubmit(h);await mediaFinished(h,'media submission retired');assert.equal(h.posts().length,1);
 const request=h.posts()[0], bytes=new Uint8Array(await request.options.body.arrayBuffer());assert.equal(new TextDecoder().decode(bytes.slice(0,8)),'BUGUMED1');const length=new DataView(bytes.buffer).getUint32(8,true);const manifest=JSON.parse(new TextDecoder().decode(bytes.slice(12,12+length)));assert.equal(manifest.soundId,'sound-start');assert.equal(manifest.license,'My recording, owned rights');assert.equal(manifest.expectedRevision,2);assert.equal(manifest.bytes,4);assert.equal(manifest.acknowledged,true);assert.equal(decodeURIComponent(request.options.headers['X-Bugu-Media-Manifest']),JSON.stringify(manifest));assert.deepEqual([...bytes.slice(12+length)],[1,2,3,4]);assert.equal(h.app.getSession().projectId,'copy');assert.equal(h.app.isAudioCurrent(),false);assert.match(h.element('notice-text').textContent,/音源更新副本/); }
});
test('selection, declaration, filename, name and session changes revoke acknowledgement; rejected input never posts',async()=>{
 for(const field of ['media-update-name','media-update-license','media-update-file','media-update-sound']) {const h=await harness();h.app.setSession(graphSession());open(h);h.element(field).emit(field==='media-update-file'||field==='media-update-sound'?'change':'input');assert.equal(h.element('media-update-ack').checked,false);mediaSubmit(h);await mediaFinished(h,'rejected selection retired');assert.equal(h.posts().length,0);}
 for(const invalid of ['missing','large','wrong-extension','unassigned','no-license','session']) {const h=await harness();h.app.setSession(graphSession());open(h);if(invalid==='missing')h.element('media-update-file').files=[];if(invalid==='large')h.element('media-update-file').files=[{name:'large.wav',size:1048577}];if(invalid==='wrong-extension')h.element('media-update-file').files=[{name:'bad.mp3',size:12}];if(invalid==='unassigned')h.element('media-update-sound').value='unassigned';if(invalid==='no-license')h.element('media-update-license').value='';if(invalid==='session')h.app.setSession(graphSession({revision:3}));mediaSubmit(h);await mediaFinished(h,'rejected selection retired');assert.equal(h.posts().length,0);}
});
test('cancel or reselection during file reading prevents admission; late publication cannot replace newer session',async()=>{
 for(const stage of ['cancel','selection','session','poll','refresh']) {
 const h=await harness(),s=graphSession(),delay=deferred();let entered=false;const next=copy(s);h.app.setSession(s);open(h);
 if(['cancel','selection','session'].includes(stage))h.element('media-update-file').files=[{name:'pending.wav',size:4,arrayBuffer:()=>{entered=true;return delay.promise;}}];
 else h.fetchWith(url=>url.endsWith('/update-media')?ok({operationId:'media-op'}):url==='/api/operations/media-op'?(stage==='poll'?(entered=true,delay.promise):ok(mediaReceipt(next))):(entered=true,delay.promise));
 mediaSubmit(h);await waitForUi(()=>entered,`media ${stage} async cut point entered`);if(stage==='cancel')h.click('media-update-cancel');else if(stage==='selection')h.element('media-update-file').emit('change');else h.app.setSession(graphSession({id:'new-session'}));
 delay.resolve(['cancel','selection','session'].includes(stage)?new Uint8Array(4).buffer:ok(stage==='poll'?mediaReceipt(next):next));await mediaFinished(h,`late ${stage} retired`);if(['cancel','selection','session'].includes(stage))assert.equal(h.posts().length,0);else assert.equal(h.app.getSession().id,'new-session'); }
});
test('unknown upload retains original identity and bytes for explicit retry; publication cannot be cancelled',async()=>{
 const h=await harness();h.app.setSession(graphSession());open(h);h.fetchWith(async()=>{throw new TypeError('network');});mediaSubmit(h);await mediaFinished(h,'unknown upload retained');const original=h.app.getPending();assert.equal(original.uncertain,true);assert.equal(h.posts().length,1);h.app.getPending().cancellable=true;await h.app.cancelOperation();assert.equal(h.posts().length,1);await h.app.submitPending();await mediaFinished(h,'retry retired');assert.equal(h.posts().length,2);assert.equal(h.app.getPending().requestId,original.requestId);assert.equal(h.posts()[0].options.body,h.posts()[1].options.body);
});
test('native format rejection is reported, malformed or failed authority read keeps uncertain operation',async()=>{
 for(const stage of ['native','mismatch','refresh']) {const h=await harness(),s=graphSession();h.app.setSession(s);open(h);h.fetchWith(url=>url.endsWith('/update-media')?ok({operationId:'media-op'}):url==='/api/operations/media-op'?ok(mediaReceipt(copy(s),stage==='native'?{status:'failed',diagnostics:[{code:'invalid_wav',message:'Native WAV format rejected'}]}:stage==='mismatch'?{kind:'checkpoint'}:{})):rejected());mediaSubmit(h);
 // Wait for the upload hash and terminal poll, not an assumed count of event-loop ticks.
 await mediaFinished(h,`media ${stage} terminal handling finished`);
 assert.equal(h.app.getSession().projectId,'project');if(stage==='native')assert.match(h.element('notice-text').textContent,/Native WAV format rejected/);else assert.equal(h.app.getPending()?.uncertain,true);}
});
test('capability, unsupported composition and preparation custody block updates',async()=>{
 for(const capabilities of [{mediaUpdateV3:false},{mediaUpdateV3:undefined}]) {const h=await harness({capabilities});h.app.setSession(graphSession());h.click('media-update-project');assert.equal(h.element('media-update-dialog').open,undefined);}
 for(const property of ['stinger_overlay','fixed_sidechain']) {const h=await harness(),s=graphSession();s.draft[property]={definition:'{}'};h.app.setSession(s);assert.equal(h.element('media-update-project').disabled,true);}
 const h=await harness();h.app.setSession(graphSession());h.app.prepBusy(true);h.click('media-update-project');assert.equal(h.element('media-update-dialog').open,undefined);
});
test('reload retains unknown request; exact WAV restores same identity and a wrong file never posts',async()=>{
 const first=await harness(),s=graphSession();first.app.setSession(s);open(first);first.fetchWith(async()=>{throw new TypeError('network');});mediaSubmit(first);await mediaFinished(first,'unknown upload retained before reload');const saved=JSON.stringify(first.app.getPending());
 for(const correct of [false,true]) {
 const h=await harness({stored:[['bugu.editor.pending',saved],['bugu.editor.session','session']],restoreSession:s});assert.equal(h.posts().length,0);await h.app.submitPending();assert.equal(h.posts().length,0);assert.ok(h.app.getPending());
 h.fetchWith(async()=>{throw new TypeError('network');});h.element('media-update-retry-file').files=[{name:'prepared.wav',size:4,arrayBuffer:async()=>new Uint8Array(correct?[1,2,3,4]:[4,3,2,1]).buffer}];h.element('media-update-retry-file').emit('change');await mediaFinished(h,'reload WAV check retired');assert.equal(h.posts().length,correct?1:0);assert.equal(h.app.getPending().requestId,JSON.parse(saved).requestId);
 }
});

test('unconfirmed receipt, publication or process custody retains original request without switching authority',{timeout:45000},async()=>{
 for(const [mode,extra] of Object.entries({receipt:{receiptStatus:'failed'},custody:{phase:'custody-unknown'},publication:{publication:{status:'unknown'}},poisoned:{admission:{poisoned:true,activeOperationId:null}},active:{admission:{poisoned:false,activeOperationId:'media-op'}}})) {
  const h=await harness(),s=graphSession(),terminal=deferred();let queried=false;
  h.app.setSession(s);open(h);
  h.fetchWith(url=>url.endsWith('/update-media')?ok({operationId:'media-op'}):url==='/api/operations/media-op'?(queried=true,terminal.promise):rejected());
  mediaSubmit(h);
  try {
   await waitForUi(()=>queried,`${mode}: terminal poll entered after both hashes and POST`);
   const original=h.app.getPending();assert.ok(original,mode);assert.equal(original.operationId,'media-op',mode);
   assert.equal(h.posts().length,1,mode);assert.equal(h.app.getSession().projectId,'project',mode);
   terminal.resolve(ok(mediaReceipt(copy(s),extra)));await mediaFinished(h,`${mode}: uncertain terminal retired`);
   assert.equal(h.app.getSession().projectId,'project',mode);assert.equal(h.app.getPending()?.uncertain,true,mode);
   assert.equal(h.app.getPending(),original,mode);assert.equal(h.app.getPending().requestId,h.posts()[0].options.headers['X-Bugu-Request-Id'],mode);
   assert.equal(JSON.parse(h.values.get('bugu.editor.pending')).uncertain,true,mode);
   assert.equal(h.posts().length,1,mode);
   assert.equal(h.requests.some(r=>r.url==='/api/sessions/session'),false,mode);
  } finally { terminal.resolve(ok(mediaReceipt(copy(s),extra))); }
 }
});
test('media submission does not retire while the real archive digest is withheld',{timeout:15000},async()=>{
 const gate=controlledDigestGate(2),h=await harness({digest:gate.digest}),s=graphSession();h.app.setSession(s);open(h);
 h.fetchWith(url=>url.endsWith('/update-media')?ok({operationId:'media-op'}):ok(mediaReceipt(copy(s),{phase:'custody-unknown'})));
 mediaSubmit(h);
 try {
  await waitForUi(gate.entered,'real second digest withheld');
  for(let i=0;i<8;i++)await settle(); // Explicitly witness the old barrier while verification is pending.
  assert.equal(gate.completed(),false);assert.equal(h.app.mediaIdle(),false);assert.equal(h.posts().length,0);
  assert.equal(h.app.getPending(),null);assert.equal(h.app.getSession().projectId,'project');
 } finally { gate.release();await mediaFinished(h,'real digest and terminal handling retired'); }
 assert.equal(gate.completed(),true);assert.equal(gate.calls(),2);assert.equal(h.app.getPending()?.uncertain,true);
 assert.equal(h.app.getSession().projectId,'project');assert.equal(h.posts().length,1);
});

test('verified precheck rejection releases busy state; corrected explicit selection creates a new request and opens copy',async()=>{
 const h=await harness(),s=graphSession(),next=copy(s);
 const message='原生预检未通过，未创建项目。原项目仍可使用；检查输入后可用新请求重试。';
 let attempt=0;
 h.app.setSession(s);
 h.fetchWith(url=>{
  if(url.endsWith('/update-media'))return ok({operationId:++attempt===1?'rejected-precheck':'corrected-media'});
  if(url==='/api/operations/rejected-precheck')return ok(mediaReceipt(s,{id:'rejected-precheck',status:'failed',phase:'failed',diagnostics:[{code:'media_update_precheck_rejected',message}]}));
  if(url==='/api/operations/corrected-media')return ok(mediaReceipt(next,{id:'corrected-media'}));
  if(url==='/api/sessions/session')return ok(attempt===1?s:next);
  return rejected();
 });
 open(h);mediaSubmit(h);await mediaFinished(h,'verified precheck rejection retired');
 assert.equal(h.posts().length,1,'known rejection must not automatically retry');
 assert.equal(h.app.getPending(),null);assert.equal(h.element('media-update-project').disabled,false);assert.equal(h.element('media-update-dialog').open,false);assert.equal(h.element('media-update-ack').checked,false);
 assert.equal(h.app.getSession().projectId,'project');assert.equal(h.app.getSession().revision,s.revision);assert.equal(h.element('notice-text').textContent,`更新音源并创建副本未完成。${message}`);
 const first=JSON.parse(decodeURIComponent(h.posts()[0].options.headers['X-Bugu-Media-Manifest']));
 h.click('media-update-project');
 assert.equal(h.element('media-update-sound').value,'');assert.equal(h.element('media-update-file').value,'');assert.equal(h.element('media-update-license').value,'');assert.equal(h.element('media-update-ack').checked,false);assert.match(h.element('media-update-name').value,/^media-/);
 h.change('media-update-sound','sound-start');h.element('media-update-name').value='corrected-copy';h.element('media-update-name').emit('input');h.element('media-update-license').value='Corrected recording, owned rights';h.element('media-update-license').emit('input');
 h.element('media-update-file').files=[{name:'canonical.wav',size:4,arrayBuffer:async()=>new Uint8Array([5,6,7,8]).buffer}];h.element('media-update-file').emit('change');
 mediaSubmit(h);await mediaFinished(h,'unacknowledged selection retired');assert.equal(h.posts().length,1,'new selection needs renewed explicit acknowledgement');
 h.element('media-update-ack').checked=true;mediaSubmit(h);mediaSubmit(h);await mediaFinished(h,'corrected submission retired');
 assert.equal(h.posts().length,2);const second=JSON.parse(decodeURIComponent(h.posts()[1].options.headers['X-Bugu-Media-Manifest']));
 assert.notEqual(second.requestId,first.requestId);assert.notEqual(second.sha256,first.sha256);assert.equal(second.filename,'canonical.wav');assert.equal(second.name,'corrected-copy');assert.equal(second.expectedRevision,first.expectedRevision);assert.equal(second.soundId,first.soundId);assert.equal(second.acknowledged,true);
 assert.equal(h.app.getPending(),null);assert.equal(h.app.getSession().projectId,'copy');assert.equal(h.element('media-update-project').disabled,false);assert.equal(h.app.isAudioCurrent(),false);
});


test('prepared media handoff preserves deliberate target/name and still submits exact bytes through canonical uploader', async () => {
 const h=await harness();h.app.setSession(graphSession());h.click('media-update-project');
 h.change('media-update-sound','sound-middle');h.element('media-update-name').value='prepared-copy';h.element('media-update-ack').checked=true;
 const file=new File([new Uint8Array(768044)],'prepared.wav',{type:'audio/wav'});
 await h.app.capturePreparedHandoff('media', {profile:'mono48k-eight-second/v1',frames:384000})(file,()=>true);
 assert.equal(h.element('media-update-sound').value,'sound-middle');assert.equal(h.element('media-update-name').value,'prepared-copy');
 assert.equal(h.element('media-update-ack').checked,false);assert.equal(h.element('media-update-license').value,'');assert.equal(h.app.getPrepared(),file);assert.equal(h.posts().length,0);
 assert.match(h.element('media-update-file-status').textContent,/非无损/);
 h.element('media-update-license').value='I own this derived recording.';h.element('media-update-ack').checked=true;
 h.fetchWith(()=>ok({operationId:'media-op'}));mediaSubmit(h);await mediaFinished(h,'prepared submission retired');
 const post=h.posts()[0];assert.ok(post);const data=new Uint8Array(await post.options.body.arrayBuffer());const n=new DataView(data.buffer).getUint32(8,true);
 const manifest=JSON.parse(new TextDecoder().decode(data.slice(12,12+n)));assert.equal(manifest.soundId,'sound-middle');assert.equal(manifest.filename,'prepared.wav');assert.equal(manifest.name,'prepared-copy');
 assert.deepEqual(data.slice(12+n),new Uint8Array(768044));
});
for(const field of ['file','license'])test(`prepared media never overwrites existing ${field}`,async()=>{
 const h=await harness();h.app.setSession(graphSession());h.click('media-update-project');
 if(field==='file')h.element('media-update-file').files=[new File(['old'],'old.wav')];else h.element('media-update-license').value='Existing declaration';
 assert.throws(()=>h.app.capturePreparedHandoff('media', {profile:'mono48k-eight-second/v1',frames:384000}),/已有文件或声明/);assert.equal(h.app.getPrepared(),null);assert.equal(h.posts().length,0);
});
for(const invalidation of ['target','close','session','instance','pagehide','popstate'])test(`prepared media late transfer rejects ${invalidation}`,async()=>{
 const h=await harness();h.app.setSession(graphSession());h.click('media-update-project');h.change('media-update-sound','sound-start');
 const receive=h.app.capturePreparedHandoff('media', {profile:'mono48k-eight-second/v1',frames:384000});
 if(invalidation==='target')h.change('media-update-sound','sound-end');
 if(invalidation==='close')h.click('media-update-cancel');
 if(invalidation==='session')h.app.setSession(graphSession({id:'other'}));
 if(invalidation==='instance')h.app.forgetRecovery();
 if(['pagehide','popstate'].includes(invalidation))h.emitWindow(invalidation);
 await assert.rejects(receive(new File(['derived'],'prepared.wav'),()=>true));assert.equal(h.app.getPrepared(),null);assert.equal(h.posts().length,0);
});
test('manual selection replaces only explicitly selected in-memory prepared file',async()=>{
 const h=await harness();h.app.setSession(graphSession());h.click('media-update-project');
 await h.app.capturePreparedHandoff('media', {profile:'mono48k-eight-second/v1',frames:384000})(new File(['derived'],'prepared.wav'),()=>true);
 h.element('media-update-file').files=[new File(['manual'],'manual.wav')];h.element('media-update-file').emit('change');
 assert.equal(h.app.getPrepared(),null);assert.equal(h.element('media-update-file').required,true);assert.equal(h.element('media-update-ack').checked,false);
});

test('global prepared media opens fresh form despite stale fields in a closed old form',async()=>{
 const h=await harness();h.app.setSession(graphSession());h.click('media-update-project');h.element('media-update-license').value='Old';h.element('media-update-file').files=[new File(['old'],'old.wav')];h.click('media-update-cancel');
 const file=new File(['derived'],'prepared.wav');await h.app.capturePreparedHandoff('media', {profile:'mono48k-eight-second/v1',frames:384000})(file,()=>true);
 assert.equal(h.element('media-update-dialog').open,true);assert.equal(h.element('media-update-sound').value,'');assert.equal(h.element('media-update-license').value,'');assert.equal(h.app.getPrepared(),file);assert.equal(h.posts().length,0);
});

test('constant-tempo preparation never enters an ordinary media destination even for 120 BPM',async()=>{
 const h=await harness();
 for(const [bpm,frames] of [[120,384000],[125,368640],[128,360000],[144,320000],[150,307200]])assert.throws(()=>h.app.capturePreparedHandoff('media',{profile:'mono48k-four-bar-constant-tempo/v1',bpm,frames}),/类型或 BPM 不符/);
 assert.equal(h.app.getPrepared(),null);assert.equal(h.posts().length,0);
});


test('legacy preparation cannot bypass a constant-tempo V3 media destination',async()=>{
 const h=await harness(), current=graphSession();
 current.draft.constant_tempo={schema:'bugu.sme.constant-tempo/v1',bpm:120,loop_frames:384000};
 h.app.setSession(current);
 assert.throws(()=>h.app.capturePreparedHandoff('media',{profile:'mono48k-eight-second/v1',frames:384000}),/类型或 BPM 不符/);
 assert.equal(h.app.getPrepared(),null);assert.equal(h.posts().length,0);
});

for (const bpm of [120,125,128,144,150]) test(`qualified ${bpm} BPM media form accepts only matching prepared intent`, async()=>{
 const h=await harness(), s=graphSession();s.draft.constant_tempo=constantTempoFacts(bpm);
 s.draft.constant_tempo_media_update={schema:'bugu.sme.constant-tempo-media-update/v1'};h.app.setSession(s);
 assert.equal(h.element('media-update-project').disabled,false);assert.equal(h.element('media-update-project').hidden,false);
 assert.match(h.element('media-update-format').textContent,new RegExp(`${s.draft.constant_tempo.loop_frames} 帧`));
 assert.match(h.element('media-update-format').textContent,new RegExp(`${bpm} BPM`));
 h.click('media-update-project');h.change('media-update-sound','sound-start');h.element('media-update-name').value='tempo-copy';h.element('media-update-ack').checked=true;
 const target={profile:'mono48k-four-bar-constant-tempo/v1',bpm,frames:s.draft.constant_tempo.loop_frames};
 for(const bad of [{profile:'mono48k-eight-second/v1',frames:384000},{...target,bpm:bpm===128?150:128},{...target,frames:target.frames+1}])assert.throws(()=>h.app.capturePreparedHandoff('media',bad),/类型或 BPM 不符/);
 const file=new File([new Uint8Array(44+2*target.frames)],'prepared.wav',{type:'audio/wav'});
 await h.app.capturePreparedHandoff('media',target)(file,()=>true);
 assert.equal(h.app.getPrepared(),file);assert.equal(h.element('media-update-name').value,'tempo-copy');assert.equal(h.element('media-update-sound').value,'sound-start');assert.equal(h.element('media-update-license').value,'');assert.equal(h.element('media-update-ack').checked,false);assert.equal(h.posts().length,0);
 h.element('media-update-license').value='New explicit declaration';h.element('media-update-ack').checked=true;h.fetchWith(()=>ok({operationId:'tempo-media'}));mediaSubmit(h);await mediaFinished(h,'prepared media POST after both hashes and terminal retirement');
 assert.equal(h.posts().length,1);const m=JSON.parse(decodeURIComponent(h.posts()[0].options.headers['X-Bugu-Media-Manifest']));assert.equal(m.bytes,file.size);assert.equal(m.expectedDraftSha256,s.draft.draft_sha256);
});
test('old and malformed tempo media capability cannot be inferred from editing or checkpoint',async()=>{
 for(const marker of [undefined,null,{},true,{schema:'other'},{schema:'bugu.sme.constant-tempo-media-update/v1',enabled:true}]){
 const h=await harness(),s=graphSession();s.draft.constant_tempo=constantTempoFacts(128);s.draft.constant_tempo_edit={schema:'bugu.sme.constant-tempo-edit/v1'};s.draft.constant_tempo_checkpoint={schema:'bugu.sme.constant-tempo-checkpoint/v1'};s.draft.constant_tempo_media_update=marker;h.app.setSession(s);
 assert.equal(h.element('media-update-project').disabled,true);h.click('media-update-project');assert.equal(h.element('media-update-dialog').open,undefined);assert.equal(h.posts().length,0);}
});
for(const invalidation of ['target','close','session','instance','pagehide','popstate'])test(`tempo prepared replacement late transfer rejects ${invalidation}`,async()=>{
 const h=await harness(),s=graphSession();s.draft.constant_tempo=constantTempoFacts(150);s.draft.constant_tempo_media_update={schema:'bugu.sme.constant-tempo-media-update/v1'};h.app.setSession(s);h.click('media-update-project');h.change('media-update-sound','sound-start');
 const receive=h.app.capturePreparedHandoff('media',{profile:'mono48k-four-bar-constant-tempo/v1',bpm:150,frames:307200});
 if(invalidation==='target')h.change('media-update-sound','sound-end');if(invalidation==='close')h.click('media-update-cancel');if(invalidation==='session')h.app.setSession(graphSession({id:'other'}));if(invalidation==='instance')h.app.forgetRecovery();if(['pagehide','popstate'].includes(invalidation))h.emitWindow(invalidation);
 await assert.rejects(receive(new File(['derived'],'prepared.wav'),()=>true));assert.equal(h.app.getPrepared(),null);assert.equal(h.posts().length,0);
});
