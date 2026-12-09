import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
import {sameConstantTempo} from '../constant_tempo.ts';
import {isFixedMeter,sameFixedMeter} from '../fixed_meter.ts';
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
const appSource=strip(await readFile(new URL('../web/app.ts',import.meta.url),'utf8')).replace('void initialize();',`globalThis.app={initialize,setSession,render,live:()=>live,graphLive:()=>graphLive,destroyRoute:()=>routeAudition.destroy(),routeSelection:()=>routeAudition.selection(),loadAudio,isAudioCurrent,submitPending,cancelOperation,getPending:()=>pending,getSession:()=>session,finishOperation,refreshRecovery,startOperation,sendCommand,prepBusy:value=>{setPreparationBusy(value);render();},busy:value=>{loading=value;render();},forgetRecovery:()=>{recovery=null;recoveryUnavailable=true;}};`);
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
 const context=vm.createContext({isAuthoredTiming,GraphEdgeLivePlayer:FakeGraphPlayer,sameConstantTempo,isFixedMeter,sameFixedMeter,setPreparationBusy:value=>{preparationBusy=value;},mountWavPreparation:options=>{preparationContext=options.context;return {update(){},busy:()=>preparationBusy,isOpen:()=>false};},mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),AudioContext,canResubmitPending,performance,setInterval,clearInterval,TextDecoder,Event,console,URLSearchParams,URL:LocalURL,Blob,AbortController,TextEncoder,crypto:{randomUUID:()=>`request-${++id}`,subtle:webcrypto.subtle},setTimeout,
 document:{getElementById:find,createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener:(...args)=>windowEvents.addEventListener(...args),setTimeout},history:{state:null,replaceState(){}},sessionStorage:{getItem:key=>values.get(key)??null,setItem:(key,value)=>values.set(key,value),removeItem:key=>values.delete(key)},
 fetch:async(url,options)=>{requests.push({url,options});if(url==='/api/bootstrap')return ok(bootstrap);if(url==='/api/recovery')return recoveryRead();if(restoreSession&&url===`/api/sessions/${restoreSession.id}`)return ok(restoreSession);return fetchOther(url,options);}});
 const routeSource=strip(await readFile(new URL('../web/route_audition.ts',import.meta.url),'utf8'));
 vm.runInContext(strip(await readFile(new URL('../web/live.ts',import.meta.url),'utf8')),context);vm.runInContext(routeSource,context); vm.runInContext(appSource,context); await context.app.initialize();
 return {preparationContext:()=>preparationContext(),app:context.app,element:find,requests,values,bootstrap,urls,revoked,emitWindow:(...args)=>windowEvents.emit(...args),fetchWith:value=>{fetchOther=value;},recoveryWith:value=>{recoveryRead=value;},posts:()=>requests.filter(x=>x.options?.method==='POST'),click:id=>find(id).emit('click'),change(id,value){find(id).value=value;find(id).emit('change');}};
}


// UI-only graph player double; real protocol/lifecycle is tested separately.
class FakeGraphPlayer {
 constructor(status,changed){this.status=status;this.changed=changed;this.active=false;this.canStop=false;this.canRecheck=false;this.canTransition=false;this.identity=null;this.plays=[];this.commands=0;this.stops=0;this.rechecks=0;}
 play(url,token,revision,binding){this.plays.push({url,token,revision,binding});this.identity={schema:'bugu.sme.browser-graph-edge-live-owner/v1',sessionId:'session',revision,...binding,operationId:'graph-operation',streamIssued:true,commandRequestId:null};this.active=true;this.canStop=true;this.changed(this.identity);return new Promise(resolve=>{this.done=resolve;});}
 stop(){if(!this.active)return;this.stops++;this.canTransition=false;this.canStop=false;this.canRecheck=true;this.changed(this.identity);}
 restore(identity){this.identity=identity;this.active=true;this.canStop=true;this.canRecheck=true;this.changed(identity);return true;}
 async recheck(){this.rechecks++;}
 nativeStart(){this.canTransition=true;this.changed(this.identity);}
 async transition(){if(!this.canTransition)return;this.commands++;this.canTransition=false;this.changed(this.identity);}
 close(){this.active=false;this.canStop=false;this.identity=null;this.changed(null);this.done?.();}
}
function savedGraph(){const s=graphSession();s.artifact={id:'saved',revision:2,bytes:12,sha256:'e'.repeat(64),mediaType:'audio/wav',url:'/api/artifacts/saved',routeAudition:{schema:'bugu.sme.route-audition/v1',mode:'default',stateIds:['start','middle','end'],edgeIds:['first','last'],routeBindingSha256:'f'.repeat(64)}};return s;}
const flush=async()=>{for(let i=0;i<6;i++)await settle();};
test('new graph capability is independent of V1 and selects only initial outgoing edges',async()=>{
 const h=await harness({capabilities:{graphEdgeLiveV1:true,initialLive:true}});h.app.setSession(savedGraph());
 assert.equal(h.element('live-play').disabled,true);assert.equal(h.element('graph-live-play').disabled,false);
 assert.deepEqual(h.element('graph-live-edge').options.map(x=>x.value),['first','shortcut']);
 assert.match(h.element('graph-live-availability').textContent,/每次 Play 只能手动切换一次/);assert.match(h.element('graph-live-availability').textContent,/executed.*settled/);
});
for(const variant of ['capability','dirty','no-build','draft-audio','constant','meter','cue','stinger','sidechain','duplicate-sound','fractional-gain','too-many-states'])test(`graph Live UI denies ${variant}`,async()=>{
 const h=await harness({capabilities:{graphEdgeLiveV1:variant!=='capability'}}),s=savedGraph();h.app.setSession(s);
 if(variant==='dirty')s.draft.dirty=true;if(variant==='no-build')s.artifact=null;if(variant==='draft-audio')s.artifact.draftAudition={schema:'bugu.sme.draft-audition/v1'};
 if(variant==='constant')s.draft.constant_tempo={bpm:120};if(variant==='meter')s.draft.fixed_meter={};if(variant==='cue')s.draft.cue_timing={states:[]};if(variant==='stinger')s.draft.stinger_overlay={};if(variant==='sidechain')s.draft.fixed_sidechain={};
 if(variant==='duplicate-sound')s.draft.states[1].layers[0].sound_id=s.draft.states[0].layers[0].sound_id;
 if(variant==='fractional-gain')s.draft.states[0].layers[0].gain_db=-1.5;if(variant==='too-many-states')while(s.draft.states.length<9)s.draft.states.push({...s.draft.states[0],id:'extra'+s.draft.states.length});
 h.app.render();assert.equal(h.element('graph-live-play').disabled,true);h.click('graph-live-play');assert.equal(h.app.graphLive(),null);
});
test('one-edge Play freezes choice, waits Start, shares global lock, and Stop does not prematurely unlock',async()=>{
 const h=await harness({capabilities:{graphEdgeLiveV1:true,initialLive:true}});h.app.setSession(savedGraph());h.change('graph-live-edge','shortcut');h.click('graph-live-play');const player=h.app.graphLive();assert.equal(player.plays.length,1);assert.equal(player.plays[0].binding.edgeId,'shortcut');
 assert.equal(h.element('graph-live-edge').disabled,true);assert.equal(h.element('graph-live-play').disabled,true);assert.equal(h.element('graph-live-transition').disabled,true);assert.equal(h.element('live-play').disabled,true);
 h.click('graph-live-transition');assert.equal(player.commands,0);player.nativeStart();h.click('graph-live-transition');h.click('graph-live-transition');assert.equal(player.commands,1);
 h.click('graph-live-stop');assert.equal(player.active,true);assert.equal(h.element('graph-live-play').disabled,true);assert.equal(h.element('graph-live-recheck').disabled,false);player.close();await flush();assert.equal(h.element('graph-live-play').disabled,false);
});
for(const drift of ['revision','artifact','session','instance','pagehide'])test(`graph owner stops on ${drift} without selecting or replaying old audio`,async()=>{
 const h=await harness({capabilities:{graphEdgeLiveV1:true}});const s=savedGraph();h.app.setSession(s);h.click('graph-live-play');const player=h.app.graphLive();
 if(drift==='revision')h.app.setSession({...s,revision:3});if(drift==='artifact')h.app.setSession({...s,artifact:{...s.artifact,id:'new'}});if(drift==='session')h.app.setSession({...s,id:'other'});
 if(drift==='instance'){h.recoveryWith(()=>ok({scope:'current-server',instanceId:'other',sessions:[],warnings:[],active:null}));await h.app.refreshRecovery();}
 if(drift==='pagehide')h.emitWindow('pagehide');assert.ok(player.stops>0);assert.equal(player.plays.length,1);assert.equal(h.element('graph-live-play').disabled,true);player.close();await flush();
});
test('saved graph Live identity restores only observation/Stop, never playback or transition',async()=>{
 const identity={schema:'bugu.sme.browser-graph-edge-live-owner/v1',sessionId:'session',revision:2,artifactId:'saved',instanceId:'launch',requestId:'play',operationId:'old',streamIssued:true,edgeId:'first',commandRequestId:'cmd'};
 const h=await harness({capabilities:{graphEdgeLiveV1:true},stored:[['bugu.editor.graph-edge-live',JSON.stringify(identity)]]});const p=h.app.graphLive();assert.equal(p.plays.length,0);assert.equal(p.commands,0);h.click('graph-live-recheck');await flush();assert.equal(p.rechecks,1);assert.equal(p.plays.length,0);p.close();await flush();
});

for(const mode of ['default','custom','missing','invalid-schema'])test(`graph Live ${mode} build route marker respects saved-default boundary`,async()=>{
 const h=await harness({capabilities:{graphEdgeLiveV1:true}}),s=savedGraph();
 s.artifact.routeAudition={schema:'bugu.sme.route-audition/v1',mode,stateIds:['start','middle','end'],edgeIds:['first','last'],routeBindingSha256:'f'.repeat(64)};
 if(mode==='missing')delete s.artifact.routeAudition;
 if(mode==='invalid-schema')s.artifact.routeAudition.schema='invalid';
 h.app.setSession(s);
 assert.equal(h.element('graph-live-play').disabled,mode!=='default');
 h.click('graph-live-play');
 if(mode!=='default'){assert.equal(h.app.graphLive(),null);return;}
 const player=h.app.graphLive();assert.equal(player.plays.length,1);assert.equal(player.plays[0].binding.artifactId,'saved');assert.equal(player.plays[0].binding.edgeId,'first');player.close();await flush();
});
