import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
// Production app plus production route component DOM/network intent; not layout or native audio evidence.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { webcrypto } from 'node:crypto';
import {writeRouteNotebook} from '../web/route_audition.ts';
import { sameConstantTempo } from '../constant_tempo.ts';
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
const appSource=strip(await readFile(new URL('../web/app.ts',import.meta.url),'utf8')).replace('void initialize();',`globalThis.app={initialize,setSession,render,destroyRoute:()=>routeAudition.destroy(),resetRoute:()=>routeAudition.reset(),routeSelection:()=>routeAudition.selection(),routeFingerprint:()=>routeAudition.fingerprint(),sendCommand,loadAudio,isAudioCurrent,submitPending,cancelOperation,getPending:()=>pending,getSession:()=>session,busy:value=>{loading=value;render();},forgetRecovery:()=>{recovery=null;recoveryUnavailable=true;}};`);
const ok=value=>({ok:true,json:async()=>value});
const rejected=(status=503)=>({ok:false,status,json:async()=>({error:{code:'unavailable',message:'Unavailable.'}})});
const settle=()=>new Promise(resolve=>setTimeout(resolve,0));
function deferred() { let resolve; const promise=new Promise(done=>{resolve=done;}); return {promise,resolve}; }
const sourceHash='b'.repeat(64), policyHash='c'.repeat(64);
function graphSession(overrides={}) {
 return {id:'session',projectId:'project',projectName:'Graph',revision:2,actionCount:1,generation:0,locked:false,saved:true,artifact:null,validation:{status:'not_run'},
 draft:{schema:'bugu.sme.web-draft/v3',dirty:false,source_dirty:false,history_dirty:false,saved_revision:2,generation:0,authority_sha256:'9'.repeat(64),plan_sha256:'8'.repeat(64),document_revision:2,draft_sha256:sourceHash,base_project_sha256:'a'.repeat(64),policy_sha256:policyHash,script_sha256:'d'.repeat(64),provenance_sha256:'e'.repeat(64),route_binding_sha256:'f'.repeat(64),can_undo:true,can_redo:true,
 states:['start','middle','end'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,gain_db:-10}]})),
 edges:[{id:'first',from:'start',to:'middle'},{id:'last',from:'middle',to:'end'},{id:'shortcut',from:'start',to:'end'}],initial_state:'start',route:{state_ids:['start','middle','end'],edge_ids:['first','last']}},...overrides};
}
async function harness({capabilities={},stored=[],restoreSession=null}={}) {
 const elements=new Map();
 for(const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g))elements.set(match[2],new Element(match[1]));
 const find=id=>{ for(const root of elements.values()){if(root.id===id)return root; const found=root.querySelectorAll('button,select,option,input,p,div,ol,li,label,span,section,h2,h3,strong,form').find(x=>x.id===id);if(found)return found;} return elements.get(id); };
 const requests=[],values=new Map(stored),windowEvents=new Element(),urls=[],revoked=[],blobs=[],downloads=[]; let id=0;
 let recoveryRead=async()=>ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}),fetchOther=async()=>rejected();
 const bootstrap={projects:[],recipes:[],capabilities:{explicitGraphV3:true,graphBuildV3:true,graphRouteBuildV3:true,maxActions:15,maxGenerations:8,...capabilities},limits:{}};
 class LocalURL extends URL { static createObjectURL(blob){blobs.push(blob);const url=`blob:verified-${urls.length}`;urls.push(url);return url;} static revokeObjectURL(url){revoked.push(url);} }
 const context=vm.createContext({isAuthoredTiming,sameConstantTempo,mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:webcrypto.subtle},setTimeout,
 document:{getElementById:find,createElement:tag=>{const e=new Element(tag);e.click=()=>{if(tag==='a')downloads.push({href:e.href,download:e.download});else e.emit('click');};return e;},createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener:(...args)=>windowEvents.addEventListener(...args),setTimeout},history:{state:null,replaceState(){}},sessionStorage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value),removeItem:key=>values.delete(key)},
 fetch:async(url,options)=>{requests.push({url,options});if(url==='/api/bootstrap')return ok(bootstrap);if(url==='/api/recovery')return recoveryRead();if(restoreSession&&url===`/api/sessions/${restoreSession.id}`)return ok(restoreSession);return fetchOther(url,options);}});
 const routeSource=strip(await readFile(new URL('../web/route_audition.ts',import.meta.url),'utf8'));
 vm.runInContext(routeSource,context); vm.runInContext(appSource,context); await context.app.initialize();
 return {app:context.app,element:find,requests,values,bootstrap,urls,revoked,blobs,downloads,emitWindow:(...args)=>windowEvents.emit(...args),fetchWith:value=>{fetchOther=value;},recoveryWith:value=>{recoveryRead=value;},posts:()=>requests.filter(x=>x.options?.method==='POST'),click:id=>find(id).emit('click'),change(id,value){find(id).value=value;find(id).emit('change');}};
}
function custom(h) { h.change('route-audition-mode','custom'); }
function append(h,id) { const edge=h.element('route-audition-next').options.find(x=>x.textContent?.endsWith(` · ${id}`));assert.ok(edge,`No outgoing edge to ${id}`);h.change('route-audition-next',edge.value);h.element('route-audition-form').emit('submit'); }
const texts=e=>[e.textContent??'',...e.children.map(texts)].join(' ');

test('production route panel defaults without a route field; custom path posts exact current bindings once',async()=>{
 for(const mode of ['default','custom']){
  const h=await harness(),s=graphSession(),before=JSON.stringify(s);h.app.setSession(s);
  assert.equal(h.element('route-audition').hidden,false);assert.equal(h.element('route-audition-mode').value,'default');
  if(mode==='custom'){custom(h);append(h,'end');}
  assert.equal(h.posts().length,0,'route choices never mutate source or start an operation');
  h.click('build');h.click('build');await settle();assert.equal(h.posts().length,1);
  assert.equal(h.posts()[0].url,'/api/sessions/session/build');
  const expected={expectedRevision:2,requestId:'request-1'};
  if(mode==='custom')expected.route={stateIds:['start','end'],expectedSourceSha256:sourceHash,expectedPolicySha256:policyHash};
  assert.deepEqual(JSON.parse(h.posts()[0].options.body),expected);assert.equal(JSON.stringify(s),before);
 }
});

test('custom route starts at authored initial state, filters outgoing choices, supports remove/reset/default',async()=>{
 const h=await harness();h.app.setSession(graphSession());custom(h);
 assert.match(texts(h.element('route-audition-path')),/start/);
 assert.deepEqual(h.element('route-audition-next').options.map(x=>x.value).filter(Boolean).sort(),['first','shortcut']);
 append(h,'middle');assert.deepEqual(h.element('route-audition-next').options.map(x=>x.value).filter(Boolean),['last']);
 append(h,'end');assert.equal(h.element('route-audition-append').disabled,true);
 h.click('route-audition-remove');assert.doesNotMatch(texts(h.element('route-audition-path')),/end/);
 h.click('route-audition-reset');assert.doesNotMatch(texts(h.element('route-audition-path')),/middle|end/);
 assert.equal(h.element('route-audition-remove').disabled,true);
 h.click('route-audition-default');assert.equal(h.element('route-audition-mode').value,'default');assert.equal(h.posts().length,0);
});

test('session and policy changes discard custom selection and detached control callbacks',async()=>{
 for(const change of ['session','policy']){
  const h=await harness();h.app.setSession(graphSession());custom(h);append(h,'end');
  const retained=h.element('route-audition-form'),next=graphSession();
  if(change==='session')next.id='other';if(change==='revision')next.revision++;if(change==='source')next.draft.draft_sha256='d'.repeat(64);if(change==='policy')next.draft.policy_sha256='d'.repeat(64);
  h.app.setSession(next);retained.emit('submit');assert.equal(h.element('route-audition-mode').value,'default',change);
  h.click('build');await settle();assert.equal(h.posts().length,1);assert.equal(JSON.parse(h.posts()[0].options.body).route,undefined,change);
 }
});

test('busy, locked and unsaved builds cannot submit a custom route',async()=>{
 for(const reason of ['busy','locked','unsaved']){
  const h=await harness();h.app.setSession(graphSession());custom(h);append(h,'end');
  if(reason==='busy')h.app.busy(true);else h.app.setSession(graphSession({[reason==='locked'?'locked':'saved']:reason==='locked'}));
  assert.equal(h.element('build').disabled,true,reason);h.click('build');await settle();assert.equal(h.posts().length,0,reason);
 }
});

test('custom route cannot start after an asynchronous recovery refresh changes its binding',async()=>{
 for(const change of ['session','revision','source','policy']){
  const h=await harness();h.app.setSession(graphSession());custom(h);append(h,'end');
  const recovery=deferred();h.recoveryWith(()=>recovery.promise);h.app.forgetRecovery();h.click('build');
  const next=graphSession();if(change==='session')next.id='other';if(change==='revision')next.revision++;if(change==='source')next.draft.draft_sha256='d'.repeat(64);if(change==='policy')next.draft.policy_sha256='d'.repeat(64);h.app.setSession(next);
  recovery.resolve(ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));await settle();await settle();assert.equal(h.posts().length,0,change);
 }
});

test('new route capability is independent: old capability values and composed/legacy drafts expose no custom build',async()=>{
 for(const graphRouteBuildV3 of [undefined,false,'true',1]){
  const h=await harness({capabilities:{graphRouteBuildV3}});h.app.setSession(graphSession());
  assert.ok(h.element('route-audition').hidden||h.element('route-audition-mode').disabled);
  h.click('build');await settle();assert.equal(h.posts().length,1);assert.equal(JSON.parse(h.posts()[0].options.body).route,undefined);
 }
 for(const mode of ['v1','v2','stinger','sidechain']){
  const h=await harness();h.app.setSession(graphSession());custom(h);append(h,'end');const s=graphSession();
  if(mode==='v1'||mode==='v2')s.draft={...s.draft,schema:`bugu.sme.web-draft/${mode}`,scenes:[]};
  if(mode==='stinger')s.draft.stinger_overlay={definition:'{}'};
  if(mode==='sidechain')s.draft.fixed_sidechain={definition:'{}'};
  h.app.setSession(s);assert.equal(h.element('route-audition').hidden,true,mode);h.click('build');await settle();
  for(const post of h.posts())assert.equal(JSON.parse(post.options.body).route,undefined,mode);
 }
});

test('uncertain custom builds preserve exact route payload and only retry in matching server instance',async()=>{
 for(const instance of ['launch','old-launch']){
  const original={kind:'build',serverInstanceId:instance,requestId:'original',path:'/api/sessions/session/build',body:{expectedRevision:2,requestId:'original',route:{stateIds:['start','end'],expectedSourceSha256:sourceHash,expectedPolicySha256:policyHash}},operationId:null,phase:'preparing',cancellable:false,cancelRequested:false,uncertain:true};
  const h=await harness({stored:[['bugu.editor.pending',JSON.stringify(original)]]});await h.app.submitPending();
  assert.equal(h.posts().length,instance==='launch'?1:0);if(h.posts().length)assert.deepEqual(JSON.parse(h.posts()[0].options.body),original.body);
 }
});

test('pending custom build freezes controls, duplicate build and cancel requests',async()=>{
 const h=await harness(),poll=deferred(),cancel=deferred();h.app.setSession(graphSession());custom(h);append(h,'end');
 h.fetchWith((url)=>url==='/api/sessions/session/build'?ok({operationId:'build-route'}):url==='/api/operations/build-route'?poll.promise:url==='/api/operations/build-route/cancel'?cancel.promise:rejected());
 h.click('build');await settle();assert.equal(h.element('build').disabled,true);assert.equal(h.element('route-audition-mode').disabled,true);
 h.click('build');h.click('cancel-operation');h.click('cancel-operation');await settle();assert.equal(h.posts().length,2);assert.equal(h.posts()[1].url,'/api/operations/build-route/cancel');
 cancel.resolve(ok({}));await settle();assert.equal(h.app.getPending().cancelRequested,true);poll.resolve(rejected());await settle();
 assert.deepEqual(JSON.parse(h.values.get('bugu.editor.pending')).body.route.stateIds,['start','end']);
});

const wav=Uint8Array.from([82,73,70,70,4,0,0,0,87,65,86,69]);
const wavHash=Buffer.from(await webcrypto.subtle.digest('SHA-256',wav)).toString('hex');
function artifact(mode='default') {
 const custom=mode==='custom';
 return {id:`artifact-${mode}`,revision:2,bytes:wav.length,sha256:wavHash,
 routeAudition:{schema:'bugu.sme.route-audition/v1',mode,stateIds:custom?['start','end']:['start','middle','end'],edgeIds:custom?['shortcut']:['first','last'],sourceSha256:sourceHash,policySha256:policyHash,scriptSha256:'d'.repeat(64),provenanceSha256:'e'.repeat(64),routeBindingSha256:'f'.repeat(64),planSha256:'a'.repeat(64),stopAtFrame:96000}};
}
const wavResponse=()=>({ok:true,status:200,headers:{get:name=>name==='Content-Length'?String(wav.length):null},body:{},arrayBuffer:async()=>wav.buffer.slice(0)});

test('verified route receipt plus WAV plays only while route selection matches',async()=>{
 const h=await harness(),a=artifact('custom');h.app.setSession(graphSession({artifact:a}));custom(h);append(h,'end');h.fetchWith(async()=>wavResponse());
 await h.app.loadAudio(a);assert.equal(h.app.isAudioCurrent(),true);assert.equal(h.urls.length,1);assert.equal(h.element('stop-audio').disabled,false);
 assert.match(texts(h.element('route-audition-path')),/start/);assert.match(texts(h.element('route-audition-path')),/end/);
 h.click('route-audition-default');assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.element('stop-audio').disabled,true);assert.ok(h.revoked.length>0);
 h.element('audio-player').emit('play');assert.equal(h.element('audio-player').paused,true);
});

test('late WAV response never attaches after route changes while session revision stays the same',async()=>{
 const h=await harness(),a=artifact('custom'),response=deferred();h.app.setSession(graphSession({artifact:a}));custom(h);append(h,'end');h.fetchWith(()=>response.promise);
 const load=h.app.loadAudio(a);await settle();assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,1);
 h.click('route-audition-default');response.resolve(wavResponse());await load;assert.equal(h.urls.length,0);assert.equal(h.app.isAudioCurrent(),false);
});

test('receipt source/policy/path/mode mismatch and missing custom proof fail closed before fetch',async()=>{
 for(const mismatch of ['source','policy','path','edges','mode','schema','missing']){
  const h=await harness(),a=artifact('custom');
  if(mismatch==='source')a.routeAudition.sourceSha256='0'.repeat(64);if(mismatch==='policy')a.routeAudition.policySha256='0'.repeat(64);if(mismatch==='path')a.routeAudition.stateIds=['start','middle'];if(mismatch==='edges')a.routeAudition.edgeIds=['first'];if(mismatch==='mode')a.routeAudition.mode='default';if(mismatch==='schema')a.routeAudition.schema='unknown';if(mismatch==='missing')delete a.routeAudition;
  h.app.setSession(graphSession({artifact:a}));custom(h);append(h,'end');h.fetchWith(async()=>wavResponse());await h.app.loadAudio(a);
  assert.equal(h.app.isAudioCurrent(),false,mismatch);assert.equal(h.urls.length,0,mismatch);assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0,mismatch);
 }
});

test('reload defaults selection and pageshow never fetches a previously custom artifact implicitly',async()=>{
 const a=artifact('custom'),s=graphSession({artifact:a});
 const h=await harness({stored:[['bugu.editor.session',s.id]],restoreSession:s});
 assert.equal(h.element('route-audition-mode').value,'default');assert.equal(h.app.isAudioCurrent(),false);
 assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0);
 h.emitWindow('pageshow',{persisted:true});await settle();assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0);assert.equal(h.posts().length,0);
});

test('default verified artifact reloads on pageshow; selecting custom stops it without source mutation',async()=>{
 const h=await harness(),a=artifact(),s=graphSession({artifact:a});h.app.setSession(s);const before=JSON.stringify(s);h.fetchWith(async()=>wavResponse());await h.app.loadAudio(a);assert.equal(h.app.isAudioCurrent(),true);
 h.emitWindow('pagehide');assert.equal(h.app.isAudioCurrent(),false);h.emitWindow('pageshow',{persisted:true});
 // SHA-256 verification completes asynchronously; two event-loop ticks are not a completion guarantee.
 const reloadDeadline=Date.now()+5000;while(!h.app.isAudioCurrent()&&Date.now()<reloadDeadline)await settle();assert.equal(h.app.isAudioCurrent(),true);
 custom(h);append(h,'end');assert.equal(h.app.isAudioCurrent(),false);assert.equal(JSON.stringify(s),before);assert.equal(h.posts().length,0);
});

test('zero-hop and repeated state/edge occurrences are preserved up to eight hops',async()=>{
 for(const hops of [0,8]){
  const h=await harness(),s=graphSession();s.draft.edges.push({id:'return',from:'middle',to:'start'});h.app.setSession(s);custom(h);
  const states=['start'];for(let i=0;i<hops;i++){const id=i%2?'start':'middle';append(h,id);states.push(id);}
  if(hops===8){assert.equal(h.element('route-audition-append').disabled,true);h.change('route-audition-next','first');h.element('route-audition-form').emit('submit');assert.match(texts(h.element('route-audition-summary')),/8 \/ 8/);}
  h.click('build');await settle();assert.equal(h.posts().length,1);assert.deepEqual(JSON.parse(h.posts()[0].options.body).route.stateIds,states);
 }
});

test('invalid next-edge tampering and disconnected/ambiguous path never fall back to default',async()=>{
 const h=await harness();h.app.setSession(graphSession());custom(h);
 h.change('route-audition-next','last');h.element('route-audition-form').emit('submit');assert.match(texts(h.element('route-audition-status')),/真实出边/);assert.equal(h.posts().length,0);
 const s=graphSession();s.draft.edges.push({id:'ambiguous-shortcut',from:'start',to:'end'});h.app.setSession(s);custom(h);append(h,'end');
 assert.equal(h.element('build').disabled,true);h.click('build');await settle();assert.equal(h.posts().length,0);
});

test('route rendering exposes real directed edges, repeated coverage and terminal Cue qualification',async()=>{
 const h=await harness(),s=graphSession();s.draft.cue_timing={schema:'bugu.sme.cue-timing/v1',states:[{state:'start',segment:'segment-start',cue:'out-start',tick:3840,frame:96000},{state:'end',segment:'segment-end',cue:'out-end',tick:2880,frame:72000}]};h.app.setSession(s);custom(h);append(h,'end');
 const path=texts(h.element('route-audition-path'));assert.match(path,/shortcut/);assert.match(path,/Cue out-start/);assert.doesNotMatch(path,/Cue out-end/);assert.match(path,/不使用终点的出口 Cue/);
 assert.match(texts(h.element('route-audition-summary')), /不是全图覆盖承诺/);
 assert.equal(h.posts().length,0);
});

test('malformed receipt digests and out-of-bound Stop request frames never qualify playback',async()=>{
 for(const [field,value] of [['scriptSha256','bad'],['provenanceSha256',null],['routeBindingSha256','F'.repeat(64)],['planSha256',''],['stopAtFrame',51199],['stopAtFrame',1048576],['stopAtFrame',96000.5]]){
  const h=await harness(),a=artifact('custom');a.routeAudition[field]=value;h.app.setSession(graphSession({artifact:a}));custom(h);append(h,'end');h.fetchWith(async()=>wavResponse());await h.app.loadAudio(a);assert.equal(h.app.isAudioCurrent(),false,field);assert.equal(h.urls.length,0,field);
 }
});

test('default receipt must match source script/provenance/route binding, not merely its state list',async()=>{
 for(const field of ['scriptSha256','provenanceSha256','routeBindingSha256']){
  const h=await harness(),a=artifact();a.routeAudition[field]='0'.repeat(64);h.app.setSession(graphSession({artifact:a}));h.fetchWith(async()=>wavResponse());await h.app.loadAudio(a);assert.equal(h.app.isAudioCurrent(),false,field);assert.equal(h.urls.length,0,field);
 }
});

test('successful custom build loads only matching current authority; cancelled/failed/stale completion never loads WAV',async()=>{
 for(const outcome of ['succeeded','cancelled','failed','stale-source','stale-revision']){
  const h=await harness(),a=artifact('custom'),poll=deferred();h.app.setSession(graphSession());custom(h);append(h,'end');
  const authority=graphSession({artifact:a});if(outcome==='stale-source')authority.draft.draft_sha256='0'.repeat(64);if(outcome==='stale-revision')authority.revision++;
  h.fetchWith(async url=>url==='/api/sessions/session/build'?ok({operationId:'result-route'}):url==='/api/operations/result-route'?poll.promise:url==='/api/sessions/session'?ok(authority):url.startsWith('/api/artifacts/')?wavResponse():rejected());
  h.click('build');await settle();
  poll.resolve(ok({id:'result-route',kind:'build',phase:'complete',status:outcome.startsWith('stale')?'succeeded':outcome,cancellable:false,cancelRequested:false,sessionId:'session',artifact:a,diagnostics:[]}));
  for(let i=0;i<5;i++)await settle();
  assert.equal(h.app.getPending(),null,outcome);assert.equal(h.app.isAudioCurrent(),outcome==='succeeded',outcome);
  assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,outcome==='succeeded'?1:0,outcome);
 }
});

test('destroyed production route component rejects retained form, mode and button callbacks',async()=>{
 const h=await harness();h.app.setSession(graphSession());custom(h);append(h,'middle');
 const form=h.element('route-audition-form'),mode=h.element('route-audition-mode'),reset=h.element('route-audition-reset'),remove=h.element('route-audition-remove'),restore=h.element('route-audition-default');
 h.change('route-audition-next','last');const before=JSON.stringify(h.app.routeSelection());h.app.destroyRoute();assert.equal(h.element('route-audition').children.length,0);
 form.emit('submit');mode.value='default';mode.emit('change');reset.emit('click');remove.emit('click');restore.emit('click');h.app.render();
 assert.equal(JSON.stringify(h.app.routeSelection()),before);assert.equal(h.element('route-audition').children.length,0);assert.equal(h.posts().length,0);
});

test('changing away and back to identical route while WAV is pending cannot resurrect old request',async()=>{
 const h=await harness(),a=artifact('custom'),response=deferred();h.app.setSession(graphSession({artifact:a}));custom(h);append(h,'end');h.fetchWith(()=>response.promise);
 const loading=h.app.loadAudio(a);await settle();h.click('route-audition-default');custom(h);append(h,'end');response.resolve(wavResponse());await loading;
 assert.equal(h.urls.length,0);assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.element('audio-player').src||'','');
});

test('dirty-leave confirmation freezes route controls and newer session invalidates close/open ownership',async()=>{
 for(const action of ['close-project','open-project']){
  const h=await harness(),s=graphSession({saved:false});s.draft.dirty=true;h.app.setSession(s);custom(h);append(h,'end');
  if(action==='open-project'){h.element('project-select').append(new Option('Other project','project-other'));h.change('project-select','project-other');}
  const before=JSON.stringify(h.app.routeSelection());h.click(action);assert.equal(h.element('confirm-dialog').open,true,action);
  for(const id of ['route-audition-mode','route-audition-next','route-audition-append','route-audition-remove','route-audition-reset','route-audition-default'])assert.equal(h.element(id).disabled,true,`${action}: ${id}`);
  h.click('route-audition-default');h.click('route-audition-reset');h.change('route-audition-mode','default');assert.equal(JSON.stringify(h.app.routeSelection()),before);
  const newer=graphSession({id:'newer-session'});h.app.setSession(newer);const dialog=h.element('confirm-dialog');dialog.returnValue='confirm';dialog.close();await settle();await settle();
  assert.equal(h.app.getSession().id,'newer-session',action);assert.equal(h.posts().length,0,action);assert.equal(h.element('route-audition-mode').disabled,false);
 }
});

test('late successful build receipt cannot restore an older owner session or play its WAV',async()=>{
 const h=await harness(),a=artifact('custom'),poll=deferred();h.app.setSession(graphSession());custom(h);append(h,'end');
 h.fetchWith(async url=>url==='/api/sessions/session/build'?ok({operationId:'older-build'}):url==='/api/operations/older-build'?poll.promise:url==='/api/sessions/session'?ok(graphSession({artifact:a})):url.startsWith('/api/artifacts/')?wavResponse():rejected());
 h.click('build');await settle();h.app.setSession(graphSession({id:'newer-session'}));
 poll.resolve(ok({id:'older-build',kind:'build',phase:'complete',status:'succeeded',cancellable:false,cancelRequested:false,sessionId:'session',artifact:a,diagnostics:[]}));
 for(let i=0;i<5;i++)await settle();assert.equal(h.app.getPending(),null);assert.equal(h.app.getSession().id,'newer-session');assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0);assert.equal(h.app.isAudioCurrent(),false);
});

test('newer session opened while build authority refresh is pending is not overwritten',async()=>{
 const h=await harness(),a=artifact('custom'),authority=deferred();h.app.setSession(graphSession());custom(h);append(h,'end');
 h.fetchWith(async url=>url==='/api/sessions/session/build'?ok({operationId:'authority-race'}):url==='/api/operations/authority-race'?ok({id:'authority-race',kind:'build',phase:'complete',status:'succeeded',cancellable:false,cancelRequested:false,sessionId:'session',artifact:a,diagnostics:[]}):url==='/api/sessions/session'?authority.promise:url.startsWith('/api/artifacts/')?wavResponse():rejected());
 h.click('build');await settle();assert.ok(h.requests.some(x=>x.url==='/api/sessions/session'));
 h.app.setSession(graphSession({id:'newer-session'}));authority.resolve(ok(graphSession({artifact:a})));for(let i=0;i<5;i++)await settle();
 assert.equal(h.app.getPending(),null);assert.equal(h.app.getSession().id,'newer-session');assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0);assert.equal(h.app.isAudioCurrent(),false);
});

test('matching argument receipt cannot override mismatched authoritative artifact metadata under the same artifact id',async()=>{
 for(const field of ['sourceSha256','policySha256','mode','stateIds']){
  const h=await harness(),a=artifact('custom'),current=structuredClone(a);current.routeAudition[field]=field==='mode'?'default':field==='stateIds'?['start','middle','end']:'0'.repeat(64);
  h.app.setSession(graphSession({artifact:current}));custom(h);append(h,'end');h.fetchWith(async()=>wavResponse());await h.app.loadAudio(a);
  assert.equal(h.app.isAudioCurrent(),false,field);assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,0,field);assert.equal(h.urls.length,0,field);
 }
});
test('confirmed initial-state edit discards custom route rather than rebasing it',async()=>{
 const h=await harness(),s=graphSession();h.app.setSession(s);custom(h);append(h,'end');const old=h.element('route-audition-form');
 const next=structuredClone(s);next.revision++;next.draft.initial_state='middle';next.draft.draft_sha256='9'.repeat(64);next.draft.edges.push({id:'back',from:'end',to:'start'});next.draft.route={state_ids:['middle','end','start'],edge_ids:['last','back']};h.app.setSession(next);old.emit('submit');
 assert.equal(h.element('route-audition-mode').value,'default');assert.deepEqual(Array.from(h.app.routeSelection().stateIds),['middle','end','start']);assert.equal(h.posts().length,0);
 custom(h);assert.deepEqual(Array.from(h.app.routeSelection().stateIds),['middle']);
});
test('initial-state Apply cannot outlive navigation while recovery admission is pending',async()=>{
 const h=await harness(),s=graphSession();s.draft.initial_state_edit={schema:'bugu.sme.initial-state-edit/v1'};s.draft.edges.push({id:'back',from:'end',to:'start'});h.app.setSession(s);
 h.change('initial-state-target','middle');h.app.forgetRecovery();const gate=deferred();h.recoveryWith(()=>gate.promise);
 const form=h.element('graph-structure').children.find(c=>c.dataset.command==='set-initial-state');form.emit('submit');await settle();h.emitWindow('popstate');gate.resolve(ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));await settle();assert.equal(h.posts().length,0);
});

test('constant-tempo route departure labels use the admitted native bar frames',async()=>{
 const {constantTempoFacts}=await import('../constant_tempo.ts');
 for(const bpm of [120,125,128,144,150]){const h=await harness(),s=graphSession();s.draft.constant_tempo=constantTempoFacts(bpm);h.app.setSession(s);const text=texts(h.element('route-audition-path'));assert.match(text,new RegExp(`固定出口 ${s.draft.constant_tempo.bar_frames} 帧`));if(bpm!==120)assert.doesNotMatch(text,/固定出口 96000 帧/);}
});

test('gain, layout, membership, paired sound swap and history-only edits retain a custom route, never its audio authority',async()=>{
 for(const change of ['gain','layout','membership','swap','undo-same-source','plan-only']){
  const h=await harness(),a=artifact('custom'),s=graphSession({artifact:a});h.app.setSession(s);custom(h);append(h,'end');
  h.fetchWith(async()=>wavResponse());await h.app.loadAudio(a);assert.equal(h.app.isAudioCurrent(),true);
  const oldFingerprint=h.app.routeFingerprint(),oldForm=h.element('route-audition-form'),oldMode=h.element('route-audition-mode'),next=structuredClone(s);
  if(change!=='plan-only'){next.revision++;next.draft.document_revision++;}
  next.draft.plan_sha256='7'.repeat(64);next.draft.history_dirty=true;next.draft.dirty=true;next.actionCount++;next.saved=false;next.artifact=null;
  if(!['undo-same-source','plan-only'].includes(change)){next.draft.draft_sha256='6'.repeat(64);next.draft.source_dirty=true;}
  if(change==='gain')next.draft.states[0].layers[0].gain_db=-12;
  if(change==='layout')next.draft.author_layout={schema:'bugu.sme.canvas-layout/v1',positions:[{state:'start',x:123,y:456}]};
  if(change==='membership')next.draft.states[0].layers.push({...next.draft.states[0].layers[0],id:'extra',sound_id:'unused'});
  if(change==='swap')[next.draft.states[0].layers[0].sound_id,next.draft.states[1].layers[0].sound_id]=[next.draft.states[1].layers[0].sound_id,next.draft.states[0].layers[0].sound_id];
  h.app.setSession(next);oldMode.value='default';oldMode.emit('change');oldForm.emit('submit');
  assert.equal(h.element('route-audition-mode').value,'custom',change);assert.deepEqual(Array.from(h.app.routeSelection().stateIds),['start','end'],change);
  assert.equal(h.app.routeSelection().sourceSha256,next.draft.draft_sha256);assert.notEqual(h.app.routeFingerprint(),oldFingerprint);
  assert.match(texts(h.element('route-audition-status')),/编辑前的试听不会沿用/);assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.element('audio-player').src||'','');assert.equal(h.revoked.length,1);assert.equal(h.posts().length,0);
  await h.app.loadAudio(a);assert.equal(h.requests.filter(x=>x.url.startsWith('/api/artifacts/')).length,1,'old artifact cannot be refetched');
 }
});

test('working-copy boundary, timing profile, full topology identity and ordering changes reset custom routes',async()=>{
 const changes={
  project:s=>s.projectId='copy',base:s=>s.draft.base_project_sha256='1'.repeat(64),authority:s=>s.draft.authority_sha256='1'.repeat(64),savedRevision:s=>s.draft.saved_revision++,generation:s=>s.generation++,draftGeneration:s=>s.draft.generation++,
  policy:s=>s.draft.policy_sha256='1'.repeat(64),stateSegment:s=>s.draft.states[1].segment_id='replacement',stateOrder:s=>s.draft.states.reverse(),edgeOrder:s=>s.draft.edges.reverse(),edgeId:s=>s.draft.edges[2].id='replacement',offRouteEdge:s=>s.draft.edges[1].to='start',removedEdge:s=>s.draft.edges.pop(),addedEdge:s=>s.draft.edges.push({id:'back',from:'end',to:'start'}),
  tempo:s=>s.draft.constant_tempo={bpm:128},cueProfile:s=>s.draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',states:[]},regressedRevision:s=>s.revision--,regressedDocument:s=>s.draft.document_revision--,
  missingAuthority:s=>delete s.draft.authority_sha256,
 };
 for(const [label,change] of Object.entries(changes)){
  const h=await harness(),s=graphSession();h.app.setSession(s);custom(h);append(h,'end');const old=h.element('route-audition-form');const next=structuredClone(s);change(next);h.app.setSession(next);old.emit('submit');
  assert.equal(h.element('route-audition-mode').value,'default',label);assert.equal(h.posts().length,0,label);
  h.app.setSession(s);assert.equal(h.element('route-audition-mode').value,'default',label+' undo to old topology must not resurrect discarded choice');
 }
});

test('zero-hop and eight-hop repeated routes survive non-topology edits without deduplication',async()=>{
 for(const hops of [0,8]){
  const h=await harness(),s=graphSession();s.draft.edges.push({id:'back',from:'middle',to:'start'});h.app.setSession(s);custom(h);const states=['start'];
  for(let i=0;i<hops;i++){states.push(i%2?'start':'middle');append(h,states.at(-1));}
  const next=structuredClone(s);next.revision++;next.draft.document_revision++;next.draft.plan_sha256='7'.repeat(64);next.draft.draft_sha256='6'.repeat(64);h.app.setSession(next);
  assert.equal(h.app.routeSelection().mode,'custom');assert.deepEqual(Array.from(h.app.routeSelection().stateIds),states);assert.equal(h.app.routeSelection().edgeIds.length,hops);assert.equal(h.posts().length,0);
 }
});

test('Cue timing edit retains selected route and refreshes departure labels; changing cue identity resets',async()=>{
 const h=await harness(),s=graphSession();s.draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',sample_rate:48000,ppq:960,bpm:120,frames_per_tick:25,min_tick:2880,max_tick:4608,states:[{state:'start',segment:'segment-start',cue:'out',tick:3840,frame:96000}]};
 h.app.setSession(s);custom(h);append(h,'end');const next=structuredClone(s);next.revision++;next.draft.document_revision++;next.draft.draft_sha256='6'.repeat(64);next.draft.cue_timing.states[0].tick=2880;next.draft.cue_timing.states[0].frame=72000;h.app.setSession(next);
 assert.equal(h.app.routeSelection().mode,'custom');assert.match(texts(h.element('route-audition-path')),/2880 tick \/ 72000 帧/);
 const replaced=structuredClone(next);replaced.draft.cue_timing.states[0].cue='other';h.app.setSession(replaced);assert.equal(h.app.routeSelection().mode,'default');
});

test('retained route cannot adopt late WAV bytes after edit or same-source undo',async()=>{
 for(const sameSource of [false,true]){
  const h=await harness(),a=artifact('custom'),s=graphSession({artifact:a}),response=deferred();h.app.setSession(s);custom(h);append(h,'end');h.fetchWith(()=>response.promise);
  const loading=h.app.loadAudio(a);await settle();const next=structuredClone(s);next.revision++;next.draft.document_revision++;next.draft.plan_sha256='7'.repeat(64);next.artifact=null;if(!sameSource)next.draft.draft_sha256='6'.repeat(64);h.app.setSession(next);
  response.resolve(wavResponse());await loading;assert.equal(h.app.routeSelection().mode,'custom');assert.equal(h.urls.length,0);assert.equal(h.app.isAudioCurrent(),false);
 }
});

test('in-place snapshot topology mutation still resets and capability loss does not resurrect route',async()=>{
 for(const cause of ['mutation','capability']){
  const h=await harness(),s=graphSession();h.app.setSession(s);custom(h);append(h,'end');
  if(cause==='mutation'){s.draft.edges[2].id='new';h.app.setSession(s);}
  else{h.bootstrap.capabilities.graphRouteBuildV3=false;h.app.render();h.bootstrap.capabilities.graphRouteBuildV3=true;h.app.render();}
  assert.equal(h.app.routeSelection().mode,'default',cause);assert.equal(h.posts().length,0);
 }
});

test('successful gain command keeps route and next draft audition sends only fresh bindings, once',async()=>{
 const h=await harness({capabilities:{draftAuditionV3:true}}),s=graphSession();s.draft.layer_gain_edit={schema:'bugu.sme.layer-gain-edit/v1',min_db:-60,max_db:0,step_db:1};h.app.setSession(s);custom(h);append(h,'end');
 const next=structuredClone(s);next.revision++;next.actionCount++;next.draft.document_revision++;next.draft.draft_sha256='6'.repeat(64);next.draft.plan_sha256='7'.repeat(64);next.draft.states[0].layers[0].gain_db=-12;next.draft.dirty=true;next.draft.source_dirty=true;next.draft.history_dirty=true;next.saved=false;
 h.fetchWith(async url=>url==='/api/sessions/session/commands'?ok({operationId:'gain'}):url==='/api/operations/gain'?ok({id:'gain',kind:'command',phase:'complete',status:'succeeded',sessionId:'session',diagnostics:[],session:next}):url==='/api/sessions/session'?ok(next):rejected());
 await h.app.sendCommand({type:'set-layer-gain',stateId:'start',segmentId:'segment-start',layerId:'layer-start',expectedGainDb:-10,gainDb:-12,expectedSourceSha256:sourceHash,expectedPolicySha256:policyHash});
 for(let i=0;i<8&&h.app.getPending();i++)await settle();assert.equal(h.app.getPending(),null);assert.equal(h.app.routeSelection().mode,'custom');
 h.click('draft-audition');h.click('draft-audition');await settle();const posts=h.posts().filter(x=>x.url.endsWith('/draft-audition'));assert.equal(posts.length,1);
 const body=JSON.parse(posts[0].options.body);assert.equal(body.expectedRevision,next.revision);assert.equal(body.expectedDraftSha256,next.draft.draft_sha256);assert.equal(body.expectedPlanSha256,next.draft.plan_sha256);assert.deepEqual(body.route,{stateIds:['start','end'],expectedSourceSha256:next.draft.draft_sha256,expectedPolicySha256:policyHash});
});

test('artifact, lock, validation and identical snapshot refreshes preserve selection and fingerprint',async()=>{
 const h=await harness(),s=graphSession();h.app.setSession(s);custom(h);append(h,'end');const fingerprint=h.app.routeFingerprint();
 for(const change of [s=>{},s=>s.locked=true,s=>s.validation={status:'passed'},s=>s.artifact=artifact('custom')]){
  const next=structuredClone(s);change(next);h.app.setSession(next);assert.equal(h.app.routeSelection().mode,'custom');assert.equal(h.app.routeFingerprint(),fingerprint);
 }
 h.fetchWith(async()=>wavResponse());await h.app.loadAudio(artifact('custom'));assert.equal(h.app.isAudioCurrent(),true);
});

test('in-place backward revisions discard choice using previously captured scalar identities',async()=>{
 for(const field of ['revision','document_revision']){
  const h=await harness(),s=graphSession();h.app.setSession(s);custom(h);append(h,'end');
  if(field==='revision')s.revision--;else s.draft.document_revision--;
  h.app.setSession(s);assert.equal(h.app.routeSelection().mode,'default',field);
 }
});

test('project close discards a retained custom route without saving it in browser storage',async()=>{
 for(const action of ['close-project']){
  const h=await harness(),s=graphSession();h.app.setSession(s);custom(h);append(h,'end');const next=structuredClone(s);next.revision++;next.draft.document_revision++;h.app.setSession(next);assert.equal(h.app.routeSelection().mode,'custom');
  h.click(action);await settle();
  assert.ok(!h.app.routeSelection()||h.app.routeSelection().mode==='default');
  h.app.setSession(s);assert.equal(h.app.routeSelection().mode,'default');assert.equal(h.values.has('bugu.editor.route'),false);assert.equal(h.posts().length,0);
 }
});

function bookmark(h,name='') { h.element('route-bookmark-name').value=name;h.element('route-bookmark-form').emit('submit'); }
const bookmarkNames=h=>h.element('route-bookmark-list').children.map(row=>row.children[0].textContent);

test('bookmarks recall exact branches without commands, source mutation or storage; save/remove keep selection identity',async()=>{
 const h=await harness(),s=graphSession();h.app.setSession(s);const before=JSON.stringify(s),storage=[...h.values];custom(h);append(h,'end');const fingerprint=h.app.routeFingerprint();
 bookmark(h,'  分支 🎵  ');assert.deepEqual(bookmarkNames(h),['分支 🎵']);assert.equal(h.app.routeFingerprint(),fingerprint);
 h.click('route-audition-reset');append(h,'middle');append(h,'end');bookmark(h,'Long branch');
 h.click('route-bookmark-use-0');assert.deepEqual(Array.from(h.app.routeSelection().stateIds),['start','end']);assert.deepEqual(Array.from(h.app.routeSelection().edgeIds),['shortcut']);
 h.click('route-bookmark-use-1');assert.deepEqual(Array.from(h.app.routeSelection().stateIds),['start','middle','end']);
 const selected=h.app.routeFingerprint();h.click('route-bookmark-delete-1');assert.equal(h.app.routeFingerprint(),selected);assert.deepEqual(Array.from(h.app.routeSelection().stateIds),['start','middle','end']);
 assert.deepEqual(bookmarkNames(h),['分支 🎵']);assert.deepEqual([...h.values],storage);assert.equal(JSON.stringify(s),before);assert.equal(h.posts().length,0);
 h.click('route-bookmark-use-0');h.click('build');await settle();assert.deepEqual(JSON.parse(h.posts()[0].options.body).route,{stateIds:['start','end'],expectedSourceSha256:sourceHash,expectedPolicySha256:policyHash});
});

test('bookmark capacity, duplicate paths/names and optional names are bounded without implicit replacement',async()=>{
 const h=await harness(),s=graphSession();s.draft.edges.push({id:'back',from:'middle',to:'start'});h.app.setSession(s);custom(h);
 const oldSave=h.element('route-bookmark-form');bookmark(h);oldSave.emit('submit');assert.deepEqual(bookmarkNames(h),['路线 1']);
 bookmark(h,'Renamed duplicate');assert.deepEqual(bookmarkNames(h),['路线 1']);assert.equal(h.element('route-bookmark-save').disabled,true);
 append(h,'middle');bookmark(h,'路线 1');assert.deepEqual(bookmarkNames(h),['路线 1']);assert.match(texts(h.element('route-bookmark-status')),/同名/);
 for(const label of ['x'.repeat(49),'bad\u0000name','bad\u0085name','bad\ud800name']){bookmark(h,label);assert.deepEqual(bookmarkNames(h),['路线 1']);assert.match(texts(h.element('route-bookmark-status')),/48 字符/);}
 bookmark(h);append(h,'start');bookmark(h,'<img src=x onerror=alert(1)>');append(h,'middle');bookmark(h);assert.equal(bookmarkNames(h).length,4);assert.equal(bookmarkNames(h)[2],'<img src=x onerror=alert(1)>');assert.equal(h.element('route-bookmark-list').children[2].children[0].children.length,0);
 append(h,'start');const names=bookmarkNames(h);bookmark(h,'Fifth');assert.deepEqual(bookmarkNames(h),names);assert.equal(h.element('route-bookmark-save').disabled,true);assert.match(texts(h.element('route-bookmark-status')),/最多收藏 4 条/);
 h.click('route-bookmark-delete-1');bookmark(h);assert.equal(bookmarkNames(h).length,4);assert.equal(bookmarkNames(h).at(-1),'路线 2');assert.equal(h.posts().length,0);
});

test('zero-hop and eight-hop repeated bookmarks use copies and preserve exact ordered occurrences',async()=>{
 const h=await harness(),s=graphSession();s.draft.edges.push({id:'back',from:'middle',to:'start'});h.app.setSession(s);custom(h);bookmark(h,'Only start');
 const states=['start'];for(let i=0;i<8;i++){states.push(i%2?'start':'middle');append(h,states.at(-1));}bookmark(h,'Cycles');
 h.click('route-bookmark-use-0');assert.deepEqual(Array.from(h.app.routeSelection().stateIds),['start']);assert.equal(h.app.routeSelection().edgeIds.length,0);
 append(h,'end');h.click('route-bookmark-use-1');assert.deepEqual(Array.from(h.app.routeSelection().stateIds),states);assert.equal(h.app.routeSelection().edgeIds.length,8);assert.equal(h.element('route-audition-append').disabled,true);
 h.click('route-bookmark-use-0');assert.deepEqual(Array.from(h.app.routeSelection().stateIds),['start']);assert.equal(h.posts().length,0);
});

test('bookmark shelf mutations keep current audio and pending WAV fetch; recall even same path invalidates both',async()=>{
 for(const pendingAudio of [false,true])for(const operation of ['save','delete','recall']){
  const h=await harness(),a=artifact('custom'),response=deferred();h.app.setSession(graphSession({artifact:a}));custom(h);append(h,'end');if(operation!=='save')bookmark(h,'Direct');
  h.fetchWith(()=>pendingAudio?response.promise:Promise.resolve(wavResponse()));const load=h.app.loadAudio(a);if(pendingAudio)await settle();else await load;
  const fingerprint=h.app.routeFingerprint();if(operation==='save')bookmark(h,'Direct');else h.click(`route-bookmark-${operation==='delete'?'delete':'use'}-0`);
  if(operation==='recall'){assert.notEqual(h.app.routeFingerprint(),fingerprint);assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.element('audio-player').src||'','');}else assert.equal(h.app.routeFingerprint(),fingerprint);
  if(pendingAudio){response.resolve(wavResponse());await load;}
  assert.equal(h.app.isAudioCurrent(),operation!=='recall',`${operation}, pending=${pendingAudio}`);assert.equal(h.urls.length,operation==='recall'&&pendingAudio?0:1);assert.equal(h.revoked.length,operation==='recall'&&!pendingAudio?1:0);
 }
});

test('all detached bookmark and route controls expire after any shelf mutation without advancing audio epoch',async()=>{
 const h=await harness();h.app.setSession(graphSession());custom(h);bookmark(h,'Zero');append(h,'end');
 const old={save:h.element('route-bookmark-form'),name:h.element('route-bookmark-name'),use:h.element('route-bookmark-use-0'),remove:h.element('route-bookmark-delete-0'),mode:h.element('route-audition-mode'),form:h.element('route-audition-form'),reset:h.element('route-audition-reset')};
 const selected=h.app.routeFingerprint();bookmark(h,'Direct');assert.equal(h.app.routeFingerprint(),selected);
 old.name.value='Ghost';old.mode.value='default';for(const [key,control] of Object.entries(old))if(!['name','mode'].includes(key))control.emit(['save','form'].includes(key)?'submit':'click');old.mode.emit('change');
 assert.equal(h.app.routeFingerprint(),selected);assert.deepEqual(bookmarkNames(h),['Zero','Direct']);assert.deepEqual(Array.from(h.app.routeSelection().stateIds),['start','end']);
 const removed=h.element('route-bookmark-delete-0');removed.emit('click');removed.emit('click');assert.deepEqual(bookmarkNames(h),['Direct']);
 const use=h.element('route-bookmark-use-0');use.emit('click');const current=h.app.routeFingerprint();use.emit('click');assert.equal(h.app.routeFingerprint(),current);assert.equal(h.posts().length,0);
});

test('bookmarks survive supported tuning in Custom and Default modes and recall only current draft hashes',async()=>{
 for(const mode of ['custom','default'])for(const edit of ['gain','layout','membership','swap','cue','history']){
  const h=await harness({capabilities:{draftAuditionV3:true}}),s=graphSession();if(edit==='cue')s.draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',sample_rate:48000,ppq:960,bpm:120,frames_per_tick:25,min_tick:2880,max_tick:4608,states:[{state:'start',segment:'segment-start',cue:'out',tick:3840,frame:96000}]};
  h.app.setSession(s);custom(h);append(h,'end');bookmark(h,'Direct');if(mode==='default')h.click('route-audition-default');const next=structuredClone(s);next.revision++;next.draft.document_revision++;next.draft.plan_sha256='7'.repeat(64);next.artifact=null;next.actionCount++;next.saved=false;next.draft.dirty=true;next.draft.history_dirty=true;if(edit!=='history'){next.draft.draft_sha256='6'.repeat(64);next.draft.source_dirty=true;}
  if(edit==='gain')next.draft.states[0].layers[0].gain_db=-12;
  if(edit==='layout')next.draft.author_layout={schema:'bugu.sme.canvas-layout/v1',positions:[{state:'start',x:123,y:456}]};
  if(edit==='membership')next.draft.states[0].layers.push({...next.draft.states[0].layers[0],id:'extra',sound_id:'unused'});
  if(edit==='swap')[next.draft.states[0].layers[0].sound_id,next.draft.states[1].layers[0].sound_id]=[next.draft.states[1].layers[0].sound_id,next.draft.states[0].layers[0].sound_id];
  if(edit==='cue'){next.draft.cue_timing.states[0].tick=2880;next.draft.cue_timing.states[0].frame=72000;}
  h.app.setSession(next);assert.deepEqual(bookmarkNames(h),['Direct'],`${mode}/${edit}`);assert.equal(h.app.routeSelection().mode,mode);h.click('route-bookmark-use-0');
  assert.deepEqual(Array.from(h.app.routeSelection().stateIds),['start','end']);assert.equal(h.app.routeSelection().sourceSha256,next.draft.draft_sha256);if(edit==='cue')assert.match(texts(h.element('route-audition-path')),/2880 tick/);
  h.click('draft-audition');await settle();const body=JSON.parse(h.posts()[0].options.body);assert.equal(body.expectedRevision,next.revision);assert.equal(body.expectedPlanSha256,next.draft.plan_sha256);assert.equal(body.route.expectedSourceSha256,next.draft.draft_sha256);assert.deepEqual(body.route.stateIds,['start','end']);
 }
});

test('complete bookmark shelf clears at ordered working-copy boundaries and never resurrects',async()=>{
 const changes={session:s=>s.id='new',project:s=>s.projectId='new',initial:s=>s.draft.initial_state='middle',base:s=>s.draft.base_project_sha256='1'.repeat(64),authority:s=>s.draft.authority_sha256='1'.repeat(64),savedRevision:s=>s.draft.saved_revision++,generation:s=>s.generation++,draftGeneration:s=>s.draft.generation++,policy:s=>s.draft.policy_sha256='1'.repeat(64),stateSegment:s=>s.draft.states[1].segment_id='new',stateOrder:s=>s.draft.states.reverse(),edgeOrder:s=>s.draft.edges.reverse(),edgeId:s=>s.draft.edges[2].id='new',offRouteEdge:s=>s.draft.edges[1].to='start',removedEdge:s=>s.draft.edges.pop(),addedEdge:s=>s.draft.edges.push({id:'back',from:'end',to:'start'}),tempo:s=>s.draft.constant_tempo={bpm:128},cue:s=>s.draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',states:[]},regressedRevision:s=>s.revision--,regressedDocument:s=>s.draft.document_revision--,missingAuthority:s=>delete s.draft.authority_sha256};
 for(const [label,change] of Object.entries(changes)){
  const h=await harness(),s=graphSession();h.app.setSession(s);custom(h);bookmark(h,'Zero');append(h,'end');bookmark(h,'Direct');h.click('route-audition-default');const old=h.element('route-bookmark-use-0');const next=structuredClone(s);change(next);h.app.setSession(next);old.emit('click');assert.deepEqual(bookmarkNames(h),[],label);h.app.setSession(s);assert.deepEqual(bookmarkNames(h),[],label);assert.equal(h.app.routeSelection().mode,'default',label);assert.equal(h.posts().length,0);
 }
});

test('bookmark controls follow busy/lock/leave modal and capability/reset/destroy lifecycle',async()=>{
 for(const reason of ['busy','locked','dialog']){
  const h=await harness(),s=graphSession();h.app.setSession(s);custom(h);bookmark(h,'Zero');append(h,'end');const fingerprint=h.app.routeFingerprint();
  if(reason==='busy')h.app.busy(true);if(reason==='locked')h.app.setSession({...s,locked:true});if(reason==='dialog'){const dirty=structuredClone(s);dirty.saved=false;dirty.draft.dirty=true;h.app.setSession(dirty);h.click('close-project');}
  const blocked=h.app.routeFingerprint();for(const id of ['route-bookmark-name','route-bookmark-save','route-bookmark-use-0','route-bookmark-delete-0'])assert.equal(h.element(id).disabled,true,`${reason}/${id}`);
  bookmark(h,'Should not save');h.click('route-bookmark-use-0');h.click('route-bookmark-delete-0');assert.equal(h.app.routeFingerprint(),blocked);assert.deepEqual(bookmarkNames(h),['Zero']);assert.equal(h.posts().length,0);
 }
 for(const boundary of ['capability','close','recovery','destroy','in-place','backward']){
  const h=await harness(),s=graphSession();h.app.setSession(s);custom(h);bookmark(h,'Zero');const old=h.element('route-bookmark-use-0');
  if(boundary==='capability'){h.bootstrap.capabilities.graphRouteBuildV3=false;h.app.render();h.bootstrap.capabilities.graphRouteBuildV3=true;h.app.render();}
  if(boundary==='close'){h.click('close-project');await settle();h.app.setSession(s);}
  if(boundary==='recovery')h.app.resetRoute();
  if(boundary==='destroy')h.app.destroyRoute();
  if(boundary==='in-place'){s.draft.edges[1].to='start';h.app.setSession(s);}
  if(boundary==='backward'){s.revision--;h.app.setSession(s);}
  old.emit('click');if(boundary!=='destroy')assert.deepEqual(bookmarkNames(h),[],boundary);else assert.equal(h.element('route-audition').children.length,0);assert.equal(h.posts().length,0);
 }
});

test('document edit during delayed admission retains shelf but cannot submit the old build click',async()=>{
 const h=await harness();h.app.setSession(graphSession());custom(h);bookmark(h,'Zero');append(h,'end');bookmark(h,'Direct');h.app.forgetRecovery();const gate=deferred();h.recoveryWith(()=>gate.promise);h.click('build');
 // Pending admission may disable controls; a document edit/reset is still an owner boundary.
 const next=graphSession();next.revision++;next.draft.document_revision++;h.app.setSession(next);h.click('route-bookmark-use-0');gate.resolve(ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));await settle();await settle();assert.equal(h.posts().length,0);
});

test('deferred admission freezes bookmark recall at the same revision and submits only the captured route',async()=>{
 const h=await harness();h.app.setSession(graphSession());custom(h);bookmark(h,'Zero');append(h,'end');bookmark(h,'Direct');
 const fingerprint=h.app.routeFingerprint();h.app.forgetRecovery();const gate=deferred();h.recoveryWith(()=>gate.promise);h.click('build');
 assert.equal(h.element('route-bookmark-use-0').disabled,true);h.click('route-bookmark-use-0');h.click('route-bookmark-use-1');assert.equal(h.app.routeFingerprint(),fingerprint);
 gate.resolve(ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null}));await settle();await settle();assert.equal(h.posts().length,1);assert.deepEqual(JSON.parse(h.posts()[0].options.body).route.stateIds,['start','end']);
});


const notebookText=(s=graphSession(),names=['Imported zero','Imported direct'])=>writeRouteNotebook(s.draft,[{name:names[0],stateIds:['start'],edgeIds:[]},{name:names[1],stateIds:['start','end'],edgeIds:['shortcut']}]);
const chooseNotebook=(h,text,options={})=>{const input=h.element('route-notebook-file');input.files=[{size:Buffer.byteLength(text),text:async()=>text,...options}];input.emit('change');};

test('notebook download round trip across new saved owner is explicit, append-only and uses current hashes on recall',async()=>{
 const h=await harness({capabilities:{draftAuditionV3:true}}),s=graphSession();h.app.setSession(s);custom(h);bookmark(h,'Zero');append(h,'end');bookmark(h,'Direct');
 const fingerprint=h.app.routeFingerprint();h.click('route-notebook-export');assert.equal(h.downloads.length,1);assert.equal(h.downloads[0].download,'bugu-route-notebook.json');const text=await h.blobs[0].text();await settle();assert.deepEqual(h.revoked,[h.downloads[0].href]);assert.equal(h.app.routeFingerprint(),fingerprint);assert.equal(h.posts().length,0);
 const next=graphSession();Object.assign(next,{id:'reopened',projectId:'saved-copy',revision:1,generation:0,actionCount:0});Object.assign(next.draft,{saved_revision:1,document_revision:1,authority_sha256:'1'.repeat(64),base_project_sha256:'2'.repeat(64),draft_sha256:'3'.repeat(64),plan_sha256:'4'.repeat(64)});h.app.setSession(next);
 const before=JSON.stringify(next),newFingerprint=h.app.routeFingerprint();chooseNotebook(h,text);await settle();assert.deepEqual(bookmarkNames(h),[]);assert.equal(h.element('route-notebook-preview').children.length,2);assert.match(texts(h.element('route-notebook-source')),/与当前源码不同/);assert.equal(h.posts().length,0);
 const confirm=h.element('route-notebook-import');h.click('route-notebook-import');confirm.emit('click');assert.deepEqual(bookmarkNames(h),['Zero','Direct']);assert.equal(h.app.routeFingerprint(),newFingerprint);assert.equal(JSON.stringify(next),before);assert.equal(h.posts().length,0);
 h.click('route-bookmark-use-1');assert.notEqual(h.app.routeFingerprint(),newFingerprint);h.click('draft-audition');await settle();const body=JSON.parse(h.posts()[0].options.body);assert.equal(body.expectedRevision,1);assert.equal(body.expectedDraftSha256,next.draft.draft_sha256);assert.equal(body.expectedPlanSha256,next.draft.plan_sha256);assert.deepEqual(body.route.stateIds,['start','end']);assert.equal(body.route.expectedSourceSha256,next.draft.draft_sha256);
});

test('notebook import, cancel and exact repeat preserve current audio; recalled imported route invalidates audio',async()=>{
 for(const action of ['import','cancel','recall']){
  const h=await harness(),s=graphSession({artifact:artifact('custom')});h.app.setSession(s);custom(h);append(h,'end');h.fetchWith(()=>Promise.resolve(wavResponse()));await h.app.loadAudio(s.artifact);const fingerprint=h.app.routeFingerprint();
  chooseNotebook(h,notebookText());await settle();assert.equal(h.app.isAudioCurrent(),true);h.click(action==='cancel'?'route-notebook-cancel':'route-notebook-import');
  if(action==='cancel')assert.deepEqual(bookmarkNames(h),[]);else{assert.deepEqual(bookmarkNames(h),['Imported zero','Imported direct']);chooseNotebook(h,notebookText());await settle();assert.equal(h.element('route-notebook-import').disabled,true);assert.match(texts(h.element('route-notebook-status')),/无需重复导入/);h.click('route-notebook-import');}
  assert.equal(h.app.routeFingerprint(),fingerprint);assert.equal(h.app.isAudioCurrent(),true);
  if(action==='recall'){h.click('route-bookmark-use-0');assert.equal(h.app.isAudioCurrent(),false);assert.equal(h.element('audio-player').src||'','');}
  assert.equal(h.posts().length,0);
 }
});

test('preview confirmation rejects stale owner/edit/route/shelf/busy/locked/modal/capability/reset/destroy',async()=>{
 for(const reason of ['owner','edit','route','shelf','busy','locked','dialog','capability','reset','destroy']){
  const h=await harness(),s=graphSession();h.app.setSession(s);chooseNotebook(h,notebookText());await settle();const confirm=h.element('route-notebook-import'),file=h.element('route-notebook-file');
  if(reason==='owner')h.app.setSession({...s,id:'new'});
  if(reason==='edit'){const next=structuredClone(s);next.revision++;next.draft.document_revision++;h.app.setSession(next);}
  if(reason==='route')custom(h);
  if(reason==='shelf'){custom(h);bookmark(h,'Local');}
  if(reason==='busy'){h.app.busy(true);h.app.busy(false);}
  if(reason==='locked'){h.app.setSession({...s,locked:true});h.app.setSession(s);}
  if(reason==='dialog'){const next=structuredClone(s);next.saved=false;next.draft.dirty=true;h.app.setSession(next);h.click('close-project');}
  if(reason==='capability'){h.bootstrap.capabilities.graphRouteBuildV3=false;h.app.render();h.bootstrap.capabilities.graphRouteBuildV3=true;h.app.render();}
  if(reason==='reset')h.app.resetRoute();if(reason==='destroy')h.app.destroyRoute();
  confirm.emit('click');file.files=[{size:1,text:async()=>notebookText()}];file.emit('change');await settle();
  if(reason!=='destroy')assert.deepEqual(bookmarkNames(h),reason==='shelf'?['Local']:[],reason);assert.equal(h.posts().length,0,reason);
 }
});

test('delayed local file reads cannot resurrect after cancel, newer file, owner, disabled interval, route or destroy',async()=>{
 for(const reason of ['cancel','newer','owner','busy','route','reset','destroy']){
  const h=await harness();h.app.setSession(graphSession());const gate=deferred();chooseNotebook(h,notebookText(),{text:()=>gate.promise});
  if(reason==='cancel')h.click('route-notebook-cancel');if(reason==='newer'){chooseNotebook(h,notebookText(graphSession(),['New zero','New direct']));await settle();}
  if(reason==='owner')h.app.setSession(graphSession({id:'other'}));if(reason==='busy'){h.app.busy(true);h.app.busy(false);}if(reason==='route')custom(h);if(reason==='reset')h.app.resetRoute();if(reason==='destroy')h.app.destroyRoute();
  gate.resolve(notebookText());await settle();
  if(reason==='destroy')assert.equal(h.element('route-audition').children.length,0);else{assert.equal(h.element('route-notebook-preview').children.length,reason==='newer'?2:0,reason);if(reason==='newer')assert.match(texts(h.element('route-notebook-preview')),/New direct/);else assert.equal(h.element('route-notebook-import').disabled,true);}
  if(reason!=='destroy')assert.deepEqual(bookmarkNames(h),[]);assert.equal(h.posts().length,0);
 }
});

test('notebook file errors and conflicts are atomic; oversized file never starts a read',async()=>{
 const h=await harness();h.app.setSession(graphSession());custom(h);bookmark(h,'Local');const fingerprint=h.app.routeFingerprint();let reads=0;
 chooseNotebook(h,notebookText(),{size:32769,text:async()=>{reads++;return notebookText();}});await settle();assert.equal(reads,0);assert.match(texts(h.element('route-notebook-status')),/32 KiB/);
 for(const text of ['{','null',notebookText()]){chooseNotebook(h,text);await settle();assert.deepEqual(bookmarkNames(h),['Local']);assert.equal(h.element('route-notebook-import').disabled,true);assert.equal(h.app.routeFingerprint(),fingerprint);}
 chooseNotebook(h,notebookText(),{text:async()=>{throw Error('local read failed');}});await settle();assert.equal(h.element('route-notebook-import').disabled,true);assert.equal(h.posts().length,0);
});

test('untrusted notebook names render only as text, empty/no capability export and import remain blocked',async()=>{
 const h=await harness();h.app.setSession(graphSession());assert.equal(h.element('route-notebook-export').disabled,true);h.click('route-notebook-export');assert.equal(h.downloads.length,0);
 const name='<img src=x onerror=alert(1)>';chooseNotebook(h,notebookText(graphSession(),[name,'Other']));await settle();assert.equal(h.element('route-notebook-preview').children[0].children[0].textContent,name);h.click('route-notebook-import');assert.equal(h.element('route-bookmark-list').children[0].children[0].textContent,name);
 h.bootstrap.capabilities.graphRouteBuildV3=false;h.app.render();assert.equal(h.element('route-notebook-file').disabled,true);assert.equal(h.element('route-notebook-export').disabled,true);assert.equal(h.posts().length,0);
});
