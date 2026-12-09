import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
import {isFixedMeter,fixedMeterFacts} from '../fixed_meter.ts';
import {sameConstantTempo,constantTempoFacts} from '../constant_tempo.ts';
import { LivePlayer } from '../web/live.ts';
// Production UI state and network intent only; no browser/layout/native evidence.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { canResubmitPending } from '../web/recovery.ts';
class Element {
  constructor(tag='div'){this.tag=tag;this.children=[];this.hidden=false;this.value='';this.dataset={};this.events=new Map();this.classList={add(){},remove(){},toggle(){}};this.style={setProperty(){}};}
  focus(){this.focused=true;}
  get options(){return this.children;}
  append(...children){this.children.push(...children);}
  replaceChildren(...children){this.children=children;}
  addEventListener(event,fn){this.events.set(event,fn);}
  querySelectorAll(selector){return this.children.flatMap(child=>[...(selector.split(',').includes(child.tag)?[child]:[]),...child.querySelectorAll(selector)]);}
  dispatchEvent(event){this.events.get(event.type)?.(event);return true;}
  setAttribute(){} removeAttribute(){} setCustomValidity(message){this.validationMessage=message;} reportValidity(){} pause(){} load(){} getAttribute(){return null;}
}
const routeSource = stripTypeScriptTypes(await readFile(new URL('../web/route_audition.ts', import.meta.url), 'utf8'), { mode: 'strip' }).replace(/^import .*;\s*$/gm, '').replace(/^export /gm, '');
const source=routeSource + '\n' + stripTypeScriptTypes(await readFile(new URL('../web/app.ts',import.meta.url),'utf8'),{mode:'strip'}).replace(/^import .*;\s*$/gm,'').replace('void initialize();','globalThis.app = { initialize, setSession, sendCommand, forgetRecovery:()=>{recovery=null;recoveryUnavailable=true;}, selectLayer, submitPending, getPending: () => pending, artifactMatchesSelection, draftAuditionProblem, runtimeExportProblem, portableExportProblem };');
async function harness({fixedMeterEditV1=false,fixedMeterBuildV1=false,constantTempoStingerEditV1=false,constantTempoStingerBuildV1=false,constantTempoStingerDraftAuditionV1=false,constantTempoStingerRuntimeExportV1=false,constantTempoStingerPortableV1=false,sourceAuditionV1=false,mediaCatalogV3=false,fixedSidechainBuildV1=false,stingerOverlayEditV1=false,stingerOverlayBuildV1=false,initialLive=false,graphBuildV3=false,explicitGraphV3=true,exitCueTimingV3=false,sourceWaveform=false,stored=null,active=null}={}){
  const elements=new Map(), requests=[], values=new Map(stored?[['bugu.editor.pending',JSON.stringify(stored)]]:[]);
  const windowEvents=new Map();
  const canvas={model:null,callbacks:null,destroyed:false};
  const waveform={model:null},catalog={model:null,stops:0};
  const context=vm.createContext({isAuthoredTiming,isFixedMeter,sameConstantTempo,mountMediaCatalog:(_container,model)=>{catalog.model=model;return {update(next){catalog.model=next;},destroy(){},stopPlayback(){catalog.stops++;}};}, mountSourceWaveform:(_container,model)=>{waveform.model=model;return {update(next){waveform.model=next;},destroy(){}};},mountGraphCanvas:(_container,model,callbacks)=>{canvas.model=model;canvas.callbacks=callbacks;return {update(next){canvas.model=next;},destroy(){canvas.destroyed=true;}};},LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL,AbortController,TextEncoder,crypto:{randomUUID:()=> 'fresh-request'},setTimeout,
    document:{getElementById(id){if(!elements.has(id))elements.set(id,new Element());return elements.get(id);},createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},
    Option:class extends Element{},window:{location:{hash:'#token=test',pathname:'/',search:''},addEventListener(name,fn){const list=windowEvents.get(name)||[];list.push(fn);windowEvents.set(name,list);},setTimeout},history:{state:null,replaceState(){}},
    sessionStorage:{getItem:k=>values.get(k)||null,setItem:(k,v)=>values.set(k,v),removeItem:k=>values.delete(k)},
    fetch:async(url,options)=>{requests.push({url,options});
      if(url==='/api/bootstrap')return {ok:true,json:async()=>({projects:[],recipes:[],capabilities:{fixedMeterEditV1,fixedMeterBuildV1,constantTempoStingerEditV1,constantTempoStingerBuildV1,constantTempoStingerDraftAuditionV1,constantTempoStingerRuntimeExportV1,constantTempoStingerPortableV1,sourceAuditionV1,mediaCatalogV3,fixedSidechainBuildV1,stingerOverlayEditV1,stingerOverlayBuildV1,initialLive,explicitGraphV3,graphBuildV3,exitCueTimingV3,sourceWaveform,maxActions:15,maxGenerations:8},limits:{}})};
      if(url==='/api/recovery')return {ok:true,json:async()=>({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active})};
      return {ok:false,status:503,json:async()=>({error:{code:'unavailable',message:'unavailable'}})};
    }});
  vm.runInContext(source,context);await context.app.initialize();return {context,app:context.app,elements,requests,values,canvas,waveform,catalog,windowEvents,document:context.document};
}
function graphSession(n=3,overrides={}){
  return {id:'session',projectName:'Graph',revision:2,actionCount:1,generation:0,locked:false,saved:false,artifact:null,validation:{status:'not_run'},
    draft:{schema:'bugu.sme.web-draft/v3',dirty:true,document_revision:2,draft_sha256:'b'.repeat(64),base_project_sha256:'a'.repeat(64),policy_sha256:'c'.repeat(64),can_undo:true,can_redo:true,
      states:Array.from({length:n},(_,i)=>({id:`作者状态-${i}`,name:`State ${i}`,segment_id:`segment-${i}`,layers:[{id:`layer-${i}`,name:`Layer ${i}`,sound_id:`sound-${i}`,sound_name:'Sound',gain_db:-10}]})),
      edges:[{id:'edge-Ω',from:'作者状态-0',to:'作者状态-1'},{id:'branch',from:'作者状态-1',to:`作者状态-${n-1}`}],initial_state:'作者状态-0',route:{state_ids:['作者状态-0','作者状态-1',`作者状态-${n-1}`],edge_ids:['edge-Ω','branch']}},...overrides};
}
const posts=h=>h.requests.filter(r=>r.options.method==='POST');
const texts=e=>[e.textContent||'',...e.children.flatMap(texts)].join(' ');
const submit=form=>form.events.get('submit')({preventDefault(){}});
const settle=()=>new Promise(resolve=>setTimeout(resolve,0));
test('V3 dynamically renders 2–8 authored states, edges, initial and actual route without fixed scene UI',async()=>{
  for(const count of [2,3,5,8]){
    const h=await harness();const s=graphSession(count);h.app.setSession(s);
    assert.equal(h.elements.get('graph-states').children.length,count);assert.equal(h.elements.get('graph-edges').children.length,2);
    assert.equal(h.elements.get('graph-route').children.length,3);assert.match(texts(h.elements.get('graph-route')),/edge-Ω/);assert.match(h.elements.get('graph-initial').textContent,/作者状态-0/);
    for(const id of ['scene-grid','timeline-section','track-workflow','selection-panel','gain-form','variable-tracks','fixed-profile-tags'])assert.equal(h.elements.get(id).hidden,true,id);
    const form=h.elements.get('graph-edges').children[0];assert.equal(form.children.find(c=>c.tag==='select').options.length,count);
    assert.equal(posts(h).length,0);
  }
});
test('retarget rejects identical endpoints then sends exact current source/policy bindings once',async()=>{
  const h=await harness();const s=graphSession();h.app.setSession(s);const before=JSON.stringify(s.draft),form=h.elements.get('graph-edges').children[0];
  submit(form);assert.equal(posts(h).length,0);assert.match(texts(form),/不同于当前值/);
  form.children.filter(c=>c.tag==='select')[1].value='作者状态-2';submit(form);submit(form);await settle();
  assert.equal(posts(h).length,1);const body=JSON.parse(posts(h)[0].options.body);assert.equal(body.expectedRevision,2);
  assert.deepEqual(body.action,{type:'retarget',edgeId:'edge-Ω',expectedFrom:'作者状态-0',expectedTo:'作者状态-1',newFrom:'作者状态-0',newTo:'作者状态-2',expectedSourceSha256:'b'.repeat(64),expectedPolicySha256:'c'.repeat(64)});
  assert.equal(JSON.stringify(s.draft),before);
});
test('V3 blocks hidden track handlers and direct track command dispatch',async()=>{
  const h=await harness();h.app.setSession(graphSession());h.app.selectLayer('segment-0','layer-0');
  for(const id of ['swap','exchange','remove-track'])await h.elements.get(id).events.get('click')();
  for(const id of ['gain-form','add-track-form'])submit(h.elements.get(id));
  for(const type of ['gain','swap','exchange','add-track','remove-track'])await h.app.sendCommand({type});
  assert.equal(posts(h).length,0);
});
test('graph edits reject invalid state and stale revision form, and disable when busy/at limits/capability absent',async()=>{
  const h=await harness();h.app.setSession(graphSession());const stale=h.elements.get('graph-edges').children[0];stale.children.filter(c=>c.tag==='select')[1].value='not-authored';submit(stale);assert.equal(posts(h).length,0);
  stale.children.filter(c=>c.tag==='select')[1].value='作者状态-2';const next=graphSession(3,{revision:3});next.draft.draft_sha256='d'.repeat(64);h.app.setSession(next);submit(stale);assert.equal(posts(h).length,0);
  for(const [opts,overrides] of [[{}, {locked:true}],[{}, {actionCount:15}],[{}, {generation:8}],[{explicitGraphV3:false},{}]]){
    const blocked=await harness(opts);blocked.app.setSession(graphSession(3,overrides));const form=blocked.elements.get('graph-edges').children[0];
    assert.equal(form.children.find(c=>c.tag==='button').disabled,true);form.children.filter(c=>c.tag==='select')[1].value='作者状态-2';submit(form);await settle();assert.equal(posts(blocked).length,0);
  }
});
test('V3 build requires explicit graph capability and saved current version',async()=>{
  for(const [enabled,saved,allowed] of [[false,true,false],[true,false,false],[true,true,true]]){
    const h=await harness({graphBuildV3:enabled});h.app.setSession(graphSession(3,{saved}));assert.equal(h.elements.get('build').disabled,!allowed);
    h.elements.get('build').events.get('click')();await settle();assert.equal(posts(h).length,allowed?1:0);
  }
});
test('V3 undo and redo use normal operation admission',async()=>{
  for(const type of ['undo','redo']){const h=await harness();h.app.setSession(graphSession());h.elements.get(type).events.get('click')();await settle();assert.deepEqual(JSON.parse(posts(h)[0].options.body).action,{type});}
});
test('V3 pending exact retry remains same-instance only, without reconstructing action',async()=>{
  for(const instance of ['launch','old-launch']){
    const original={kind:'command',serverInstanceId:instance,requestId:'original',path:'/api/sessions/session/commands',body:{expectedRevision:2,requestId:'original',action:{type:'retarget',edgeId:'edge-Ω',newTo:'作者状态-2',expectedPolicySha256:'frozen-policy'}},operationId:null,phase:'preparing',cancellable:false,cancelRequested:false,uncertain:true};
    const h=await harness({stored:original});await h.app.submitPending();assert.equal(posts(h).length,instance==='launch'?1:0);if(posts(h).length)assert.deepEqual(JSON.parse(posts(h)[0].options.body),original.body);
  }
});
test('revision-only updates rebuild graph form bindings even when source bytes are unchanged',async()=>{
  const h=await harness();h.app.setSession(graphSession());const oldForm=h.elements.get('graph-edges').children[0];
  h.app.setSession(graphSession(3,{revision:3}));const fresh=h.elements.get('graph-edges').children[0];assert.notEqual(fresh,oldForm);
  oldForm.children.filter(c=>c.tag==='select')[1].value='作者状态-2';submit(oldForm);assert.equal(posts(h).length,0);
  fresh.children.filter(c=>c.tag==='select')[1].value='作者状态-2';submit(fresh);await settle();assert.equal(JSON.parse(posts(h)[0].options.body).expectedRevision,3);
});
test('active recovery remains poll-only and never synthesizes or retries a graph command body',async()=>{
  const h=await harness({active:{id:'active-graph',kind:'command',phase:'edit'}});
  const resume=h.elements.get('recovery-panel').children.find(c=>c.textContent?.startsWith('重新查看'));
  await resume.events.get('click')();await settle();
  assert.equal(posts(h).length,0);assert.ok(h.requests.some(r=>r.url==='/api/operations/active-graph'));
  assert.equal(h.app.getPending().operationId,'active-graph');assert.deepEqual(JSON.parse(JSON.stringify(h.app.getPending().body)),{});
});
test('switching back to V1 restores original track controls and timeline, clearing V3 inventory',async()=>{
  const h=await harness();h.app.setSession(graphSession());
  const legacy=graphSession(3,{id:'legacy'});legacy.draft={schema:'bugu.sme.web-draft/v1',dirty:false,document_revision:1,base_project_sha256:'a'.repeat(64),draft_sha256:'e'.repeat(64),scenes:[{id:'scene',name:'Scene',layers:[]}]};
  h.app.setSession(legacy);
  for(const id of ['scene-grid','timeline-section','track-workflow','selection-panel','fixed-profile-tags'])assert.equal(h.elements.get(id).hidden,false,id);
  assert.equal(h.elements.get('graph-panel').hidden,true);assert.equal(h.elements.get('graph-states').children.length,0);
});

const structuralForm=(h,type)=>h.elements.get('graph-structure').children.find(form=>form.dataset.command===type);
const field=(form,id)=>form.children.find(control=>control.id===id);
const boundHashes={expectedSourceSha256:'b'.repeat(64),expectedPolicySha256:'c'.repeat(64)};
function structuralSession(){
  const s=graphSession();s.draft.states[0].layers.push({...s.draft.states[0].layers[0],id:'layer-extra'});
  s.draft.edges.push({id:'shortcut',from:'作者状态-0',to:'作者状态-2'});return s;
}
function prepareStructural(h,type){
  const form=structuralForm(h,type);
  const values={
    'split-state':{'split-state-id':'作者状态-0','split-layer-id':'layer-extra','split-new-state-id':'NewState','split-new-edge-id':'new-edge'},
    'merge-state':{'merge-state-id':'作者状态-2'},
    'add-edge':{'add-edge-id':'new-edge','add-edge-from':'作者状态-2','add-edge-to':'作者状态-0'},
    'remove-edge':{'remove-edge-id':'shortcut'},
  }[type];
  for(const [id,value] of Object.entries(values))field(form,id).value=value;
  return form;
}
test('all four structural forms send exact bounded native commands once without optimistic mutation',async()=>{
  const expected={
    'split-state':{type:'split-state',stateId:'作者状态-0',layerId:'layer-extra',newStateId:'NewState',newEdgeId:'new-edge'},
    'merge-state':{type:'merge-state',stateId:'作者状态-2',expectedPredecessorId:'作者状态-1',expectedEdgeId:'branch'},
    'add-edge':{type:'add-edge',edgeId:'new-edge',fromId:'作者状态-2',toId:'作者状态-0'},
    'remove-edge':{type:'remove-edge',edgeId:'shortcut',expectedFrom:'作者状态-0',expectedTo:'作者状态-2'},
  };
  for(const type of Object.keys(expected)){
    const h=await harness(),s=structuralSession();if(type==='merge-state')s.draft.edges.pop();h.app.setSession(s);
    const before=JSON.stringify(s.draft),form=prepareStructural(h,type);submit(form);submit(form);await settle();
    assert.equal(posts(h).length,1,type);const body=JSON.parse(posts(h)[0].options.body);
    assert.deepEqual(body,{expectedRevision:2,action:{...expected[type],...boundHashes},requestId:'fresh-request'});
    assert.equal(posts(h)[0].url,'/api/sessions/session/commands');assert.equal(JSON.stringify(s.draft),before);
  }
});
test('structural forms reject stale identity, busy, action/generation limits and absent V3 capability',async()=>{
  for(const type of ['split-state','merge-state','add-edge','remove-edge']){
    for(const [opts,overrides] of [[{}, {locked:true}],[{}, {actionCount:15}],[{}, {generation:8}],[{explicitGraphV3:false},{}]]){
      const h=await harness(opts);const s=structuralSession();Object.assign(s,overrides);h.app.setSession(s);
      const form=prepareStructural(h,type);assert.equal(form.children.find(c=>c.tag==='button').disabled,true);submit(form);await settle();assert.equal(posts(h).length,0);
    }
    for(const change of ['revision','session','source','policy']){
      const h=await harness();h.app.setSession(structuralSession());const stale=prepareStructural(h,type),next=structuralSession();
      if(change==='revision')next.revision=3;else if(change==='session')next.id='other';else if(change==='source')next.draft.draft_sha256='d'.repeat(64);else next.draft.policy_sha256='d'.repeat(64);
      h.app.setSession(next);submit(stale);await settle();assert.equal(posts(h).length,0,`${type} ${change}`);
    }
  }
});
test('legacy V1 and V2 cannot dispatch any structural commands or retained V3 forms',async()=>{
  for(const schema of ['bugu.sme.web-draft/v1','bugu.sme.web-draft/v2']){
    const h=await harness();h.app.setSession(structuralSession());const retained=['split-state','merge-state','add-edge','remove-edge'].map(type=>prepareStructural(h,type));
    const s=graphSession(3,{id:'legacy'});s.draft={schema,dirty:false,document_revision:1,base_project_sha256:'a'.repeat(64),draft_sha256:'e'.repeat(64),scenes:[]};h.app.setSession(s);
    assert.equal(h.elements.get('graph-structure').children.length,0);
    for(const form of retained)submit(form);
    for(const type of ['split-state','merge-state','add-edge','remove-edge'])await h.app.sendCommand({type});assert.equal(posts(h).length,0);
  }
});
test('structural validation blocks invalid IDs, donors, merge shapes and disconnected removals',async()=>{
  const cases=[
    ['split-state',s=>{}, {'split-new-state-id':'非ASCII'},/32/],
    ['split-state',s=>{}, {'split-new-state-id':'A'.repeat(33)},/32/],
    ['split-state',s=>{}, {'split-new-edge-id':'界'.repeat(42)},/123/],
    ['split-state',s=>{}, {'split-new-edge-id':'NewState-segment'},/唯一/],
    ['split-state',s=>{}, {'split-new-edge-id':'layer-extra'},/唯一/],
    ['split-state',s=>{s.draft.states[0].layers.pop();},{},/至少两轨/],
    ['split-state',s=>{}, {'split-layer-id':'not-found'},/现有音轨/],
    ['merge-state',s=>{}, {},/恰有一条入边/],
    ['merge-state',s=>{}, {'merge-state-id':'作者状态-0'},/非初始/],
    ['merge-state',s=>{}, {'merge-state-id':'作者状态-1'},/无出边/],
    ['merge-state',s=>{s.draft.edges.pop();s.draft.states[1].layers=Array.from({length:4},(_,i)=>({id:`x${i}`}));},{},/超过 4/],
    ['add-edge',s=>{}, {'add-edge-to':'作者状态-2'},/自环/],
    ['add-edge',s=>{}, {'add-edge-from':'作者状态-0','add-edge-to':'作者状态-1'},/重复/],
    ['add-edge',s=>{}, {'add-edge-id':'edge-Ω'},/唯一/],
    ['add-edge',s=>{}, {'add-edge-id':'a'.repeat(124)},/123/],
    ['add-edge',s=>{}, {'add-edge-from':'missing'},/当前图/],
    ['remove-edge',s=>{}, {'remove-edge-id':'edge-Ω'},/无法从初始状态到达/],
    ['remove-edge',s=>{}, {'remove-edge-id':'missing'},/当前图/],
    ['add-edge',s=>{s.draft.states.push(...Array.from({length:4},(_,i)=>({id:`extra${i}`,layers:Array.from({length:4},(_,j)=>({id:`extra${i}-${j}`}))})));},{},/有界编辑范围/],
  ];
  for(const [type,mutate,values,message] of cases){
    const h=await harness(),s=structuralSession();mutate(s);h.app.setSession(s);const form=prepareStructural(h,type);
    for(const [id,value] of Object.entries(values))field(form,id).value=value;
    submit(form);await settle();assert.equal(posts(h).length,0,`${type} ${JSON.stringify(values)}`);assert.match(texts(form),message);
  }
});
test('structural count bounds disable commands at state and edge limits',async()=>{
  for(const [type,mutate] of [
    ['merge-state',s=>{s.draft.states.pop();s.draft.edges=s.draft.edges.slice(0,1);}],
    ['split-state',s=>{s.draft.states.push(...Array.from({length:5},(_,i)=>({id:`extra${i}`,layers:[{id:`extra-layer${i}`}]})));}],
    ['split-state',s=>{s.draft.edges.push(...Array.from({length:5},(_,i)=>({id:`extra-edge${i}`,from:'作者状态-0',to:'作者状态-2'})));}],
    ['add-edge',s=>{s.draft.edges.push(...Array.from({length:5},(_,i)=>({id:`extra-edge${i}`,from:'作者状态-0',to:'作者状态-2'})));}],
    ['remove-edge',s=>{s.draft.edges=s.draft.edges.slice(0,1);}],
  ]){
    const h=await harness(),s=structuralSession();mutate(s);h.app.setSession(s);const form=prepareStructural(h,type);
    assert.equal(form.children.find(c=>c.tag==='button').disabled,true,type);submit(form);await settle();assert.equal(posts(h).length,0);
  }
});
test('UI does not invent canonical hidden IDs for existing authored states',async()=>{
  const h=await harness();h.app.setSession(structuralSession());const form=prepareStructural(h,'add-edge');
  field(form,'add-edge-id').value='作者状态-0-selector';submit(form);await settle();
  assert.equal(posts(h).length,1);assert.deepEqual(JSON.parse(posts(h)[0].options.body).action,{type:'add-edge',edgeId:'作者状态-0-selector',fromId:'作者状态-2',toId:'作者状态-0',...boundHashes});
});
test('policy-only updates rebuild structural forms and reject old policy bindings',async()=>{
  const h=await harness();h.app.setSession(structuralSession());const stale=prepareStructural(h,'add-edge');
  const next=structuralSession();next.draft.policy_sha256='d'.repeat(64);h.app.setSession(next);
  const fresh=prepareStructural(h,'add-edge');assert.notEqual(fresh,stale);submit(stale);assert.equal(posts(h).length,0);
  submit(fresh);await settle();assert.equal(posts(h).length,1);assert.equal(JSON.parse(posts(h)[0].options.body).action.expectedPolicySha256,'d'.repeat(64));
});

test('canvas model receives authoritative positions and move sends exact bound native command',async()=>{
 const h=await harness();const s=graphSession();s.draft.author_layout={schema:'bugu.sme.canvas-layout/v1',positions:[{state:'作者状态-0',x:40,y:80}]};h.app.setSession(s);
 assert.equal(h.canvas.model.positions['作者状态-0'].x,40);assert.equal(h.canvas.model.disabled,false);
 await h.canvas.callbacks.moveNode('作者状态-0',120,200);
 const request=posts(h).at(-1);assert.ok(request);const body=JSON.parse(request.options.body);
 assert.deepEqual(body.action,{type:'set-node-position',stateId:'作者状态-0',x:120,y:200,expectedSourceSha256:'b'.repeat(64),expectedPolicySha256:'c'.repeat(64)});
 assert.equal(body.expectedRevision,2);assert.equal(s.draft.author_layout.positions[0].x,40,'No optimistic source mutation');
});
test('canvas unavailable capability and operation bounds remain disabled',async()=>{
 const h=await harness({explicitGraphV3:false});h.app.setSession(graphSession());assert.equal(h.canvas.model.disabled,true);
 await h.canvas.callbacks.moveNode('作者状态-0',100,200);assert.equal(posts(h).length,0);
 const full=await harness();full.app.setSession(graphSession(3,{actionCount:15,maxActions:15}));assert.equal(full.canvas.model.disabled,true);
 await full.canvas.callbacks.moveNode('作者状态-0',100,200);assert.equal(posts(full).length,0);
});
test('closing or replacing a session clears stale live playback status',async()=>{
 const h=await harness();const legacy=graphSession(3,{id:'legacy'});legacy.draft={schema:'bugu.sme.web-draft/v1',dirty:false,document_revision:1,base_project_sha256:'a'.repeat(64),draft_sha256:'e'.repeat(64),scenes:[{id:'scene',name:'Scene',layers:[]}]};
 h.app.setSession(legacy);h.elements.get('live-status').textContent='实时初始状态已启动';h.app.setSession({...legacy,revision:3});assert.match(h.elements.get('live-status').textContent,/已停止/);
 h.elements.get('live-status').textContent='实时初始状态已启动';await h.elements.get('close-project').events.get('click')();assert.match(h.elements.get('live-status').textContent,/项目已关闭.*已停止/);assert.equal(h.elements.get('live-stop').disabled,true);assert.equal(h.elements.get('live-play').disabled,true);
});

test('combined V3 structural controls stay available while initial-only live is forbidden',async()=>{
 const h=await harness({initialLive:true,graphBuildV3:true});const s=structuralSession();s.saved=true;s.draft.dirty=false;s.artifact={id:'artifact',revision:s.revision};h.app.setSession(s);
 assert.equal(h.elements.get('live-play').disabled,true);assert.equal(h.elements.get('live-stop').disabled,true);
 for(const type of ['split-state','merge-state','add-edge','remove-edge']){const form=structuralForm(h,type);assert.ok(form,type);assert.equal(form.children.find(c=>c.tag==='button').disabled,false,type);}
 assert.equal(posts(h).length,0);
});

test('old V3 tool without author_layout remains graph-capable but layout writes are unavailable',async()=>{
 const h=await harness();h.app.setSession(graphSession());assert.equal(h.canvas.model.disabled,false);assert.equal(h.canvas.model.layoutEditable,false);
 await h.canvas.callbacks.moveNode('作者状态-0',100,200);assert.equal(posts(h).length,0);assert.match(h.elements.get('notice-text').textContent,/未提供位置编辑能力/);
});

function timedGraphSession(overrides = {}) {
  const s = graphSession(3, overrides);
  s.draft.cue_timing = { schema: 'bugu.sme.exit-cue-timing/v1', sample_rate: 48000, ppq: 960, bpm: 120, frames_per_tick: 25, min_tick: 2880, max_tick: 4608,
    states: s.draft.states.map(state => ({ state: state.id, segment: state.segment_id, cue: `${state.id}-exit`, tick: 3840, frame: 96000 })) };
  return s;
}
const cueCommand = { type: 'set-exit-cue', stateId: '作者状态-0', segmentId: 'segment-0', cueId: '作者状态-0-exit', expectedTick: 3840, tick: 3361, ...boundHashes };
const cueBinding = { sessionId: 'session', revision: 2 };
test('waveform Apply enters the existing immutable command admission exactly once', async () => {
  const h = await harness({ exitCueTimingV3: true, sourceWaveform: true }), s = timedGraphSession(), before = JSON.stringify(s); h.app.setSession(s);
  const model = h.waveform.model; assert.equal(model.exitCueEditable, true); assert.equal(model.disabled, false);
  const first = model.applyExitCue(cueCommand, cueBinding), duplicate = model.applyExitCue(cueCommand, cueBinding); await Promise.all([first, duplicate]);
  assert.equal(posts(h).length, 1); assert.deepEqual(JSON.parse(posts(h)[0].options.body), { expectedRevision: 2, action: cueCommand, requestId: 'fresh-request' });
  assert.equal(posts(h)[0].url, '/api/sessions/session/commands'); assert.equal(JSON.stringify(s), before);
  assert.equal(h.waveform.model.disabled, true); assert.equal(h.app.getPending().body.action.type, 'set-exit-cue');
});
test('Cue dispatch rejects stale bindings, missing capabilities, legacy drafts and operation limits', async () => {
  for (const [options, overrides] of [[{exitCueTimingV3:false},{}],[{explicitGraphV3:false},{}],[{sourceWaveform:false},{}],[{},{locked:true}],[{},{actionCount:15}],[{},{generation:8}]]) {
    const h = await harness({ exitCueTimingV3:true, sourceWaveform:true, ...options }); h.app.setSession(timedGraphSession(overrides));
    await h.waveform.model.applyExitCue(cueCommand, cueBinding); assert.equal(posts(h).length, 0, JSON.stringify([options,overrides]));
  }
  for (const change of ['session','revision','source','policy','tick','segment','cue','schema','missing','lower','upper','same']) {
    const h = await harness({exitCueTimingV3:true,sourceWaveform:true}), s = timedGraphSession(), command = {...cueCommand}, binding = {...cueBinding};
    if (change === 'session') binding.sessionId = 'old'; else if (change === 'revision') binding.revision = 1;
    else if (change === 'source') command.expectedSourceSha256 = 'a'.repeat(64); else if (change === 'policy') command.expectedPolicySha256 = 'a'.repeat(64);
    else if (change === 'tick') command.expectedTick++; else if (change === 'segment') command.segmentId = 'missing'; else if (change === 'cue') command.cueId = 'missing';
    else if (change === 'schema') s.draft.cue_timing.schema = 'other'; else if (change === 'missing') delete s.draft.cue_timing;
    else if (change === 'lower') command.tick = 2879; else if (change === 'upper') command.tick = 4609; else command.tick = command.expectedTick;
    h.app.setSession(s); await h.waveform.model.applyExitCue(command, binding); assert.equal(posts(h).length,0,change);
  }
  for (const schema of ['bugu.sme.web-draft/v1','bugu.sme.web-draft/v2']) {
    const h = await harness({exitCueTimingV3:true,sourceWaveform:true}), s = timedGraphSession(); s.draft = {...s.draft,schema,scenes:[]}; h.app.setSession(s);
    await h.waveform.model.applyExitCue(cueCommand,cueBinding); await h.app.sendCommand(cueCommand); assert.equal(posts(h).length,0);
  }
});
test('Cue uncertain operation retry preserves the exact command only in the same server instance', async () => {
  for (const instance of ['launch', 'old-launch']) {
    const original = {kind:'command',serverInstanceId:instance,requestId:'original-cue',path:'/api/sessions/session/commands',
      body:{expectedRevision:2,requestId:'original-cue',action:cueCommand},operationId:null,phase:'preparing',cancellable:false,cancelRequested:false,uncertain:true};
    const h = await harness({stored:original}); await h.app.submitPending();
    assert.equal(posts(h).length, instance === 'launch' ? 1 : 0); if (posts(h).length) assert.deepEqual(JSON.parse(posts(h)[0].options.body), original.body);
  }
});

function stingerSession(overrides={}){const s=graphSession(3,overrides);s.draft.stinger_overlay={definition:JSON.stringify({schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:'ffffffffffffffff',source_path:'media/stinger.wav',audio_sha256:'a'.repeat(64),frames:12000,sync:'next_bar'}),runtime_qualified:false,requires_explicit_overlay_bundle:true};return s;}
const stingerForm=h=>h.elements.get('graph-structure').children.find(e=>e.tag==='form'&&e.dataset.command==='set-stinger-overlay');
test('Stinger existing-source panel sends id/sync only, preserving exact definition and stale source bindings',async()=>{
 const h=await harness({stingerOverlayEditV1:true}),s=stingerSession();h.app.setSession(s);const panel=h.elements.get('graph-structure');assert.match(texts(panel),/media\/stinger.wav/);assert.match(texts(panel),/不支持上传/);const form=panel.children.find(e=>e.tag==='form'&&texts(e).includes('应用 Stinger 定义'));assert.ok(form);const id=form.children.find(e=>e.id==='stinger-id'),sync=form.children.find(e=>e.id==='stinger-sync');id.value='0020000000000001';sync.value='next_beat';submit(form);await settle();assert.equal(posts(h).length,1);assert.deepEqual(JSON.parse(posts(h)[0].options.body).action,{type:'set-stinger-overlay',expectedDefinition:s.draft.stinger_overlay.definition,stingerId:'0020000000000001',sync:'next_beat',...boundHashes});assert.equal(s.draft.stinger_overlay.runtime_qualified,false);
});
test('Stinger build capability is independent of old graph build and carries explicit request frame',async()=>{
 const h=await harness({stingerOverlayEditV1:true,stingerOverlayBuildV1:true,graphBuildV3:false}),s=stingerSession({saved:true});s.draft.dirty=false;h.app.setSession(s);assert.equal(h.elements.get('build').disabled,false);const trigger=h.elements.get('graph-structure').children.find(e=>e.id==='stinger-trigger-frame');trigger.value='33024';trigger.events.get('input')();h.elements.get('build').events.get('click')();await settle();assert.equal(posts(h).length,1);assert.deepEqual(JSON.parse(posts(h)[0].options.body),{expectedRevision:2,triggerAtFrame:33024,requestId:'fresh-request'});
});
test('Stinger source-only missing runtime pins unsaved and invalid trigger fail closed',async()=>{
 for(const [options,overrides] of [[{graphBuildV3:true},{saved:true}],[{stingerOverlayBuildV1:true},{saved:false}]]){const h=await harness(options),s=stingerSession(overrides);s.draft.dirty=!s.saved;h.app.setSession(s);assert.equal(h.elements.get('build').disabled,true);h.elements.get('build').events.get('click')();assert.equal(posts(h).length,0);}
 const h=await harness({stingerOverlayBuildV1:true}),s=stingerSession({saved:true});s.draft.dirty=false;h.app.setSession(s);const trigger=h.elements.get('graph-structure').children.find(e=>e.id==='stinger-trigger-frame');trigger.value='257';trigger.events.get('input')();h.elements.get('build').events.get('click')();assert.equal(posts(h).length,0);
 const blocked=await harness({stingerOverlayEditV1:false});const original=stingerSession();blocked.app.setSession(original);await blocked.app.sendCommand({type:'set-stinger-overlay',expectedDefinition:original.draft.stinger_overlay.definition,stingerId:'0000000000000001',sync:'immediate',...boundHashes});assert.equal(posts(blocked).length,0);
});

test('Stinger edit availability does not inherit remove-edge minimum-edge restriction',async()=>{
 const h=await harness({stingerOverlayEditV1:true}),s=stingerSession();s.draft.states=s.draft.states.slice(0,2);s.draft.edges=s.draft.edges.slice(0,1);s.draft.route={state_ids:s.draft.states.map(s=>s.id),edge_ids:[s.draft.edges[0].id]};h.app.setSession(s);const form=h.elements.get('graph-structure').children.find(e=>e.tag==='form'&&texts(e).includes('应用 Stinger 定义'));assert.equal(form.children.find(e=>e.tag==='button').disabled,false);
});

// Source-only additions; not executed for this sidechain checkpoint.
function sidechainSession(overrides={}){const s=stingerSession(overrides);s.draft.fixed_sidechain={definition:JSON.stringify({schema:'bugu.sme.fixed-sidechain-author/v1',profile:'v3_stinger_fixed_bus_sidechain_v1',music_gain_db:-12,sidechain_enabled:true}),source_only:true,runtime_qualified:false,requires_explicit_sidechain_bundle:true};return s;}
test('fixed sidechain existing-source form posts bound gain and enabled command once',async()=>{
 const h=await harness({stingerOverlayEditV1:true}),s=sidechainSession();h.app.setSession(s);
 const form=h.elements.get('graph-structure').children.find(e=>e.tag==='form'&&e.dataset.command==='set-fixed-sidechain');assert.ok(form);
 form.children.find(e=>e.id==='fixed-sidechain-music-gain').value='-6';form.children.find(e=>e.id==='fixed-sidechain-enabled').value='false';
 submit(form);submit(form);await settle();assert.equal(posts(h).length,1);
 assert.deepEqual(JSON.parse(posts(h)[0].options.body).action,{type:'set-fixed-sidechain',expectedDefinition:s.draft.fixed_sidechain.definition,musicGainDb:-6,sidechainEnabled:false,...boundHashes});
 assert.equal(s.draft.fixed_sidechain.runtime_qualified,false);
});
test('fixed sidechain including bypass blocks old Build and hides old trigger with all old pins',async()=>{
 for(const enabled of [true,false]){
  const h=await harness({stingerOverlayBuildV1:true,stingerOverlayEditV1:true,graphBuildV3:true}),s=sidechainSession({saved:true});s.draft.dirty=false;s.draft.fixed_sidechain.definition=s.draft.fixed_sidechain.definition.replace('"sidechain_enabled":true',`"sidechain_enabled":${enabled}`);h.app.setSession(s);
  assert.equal(h.elements.get('build').disabled,true);assert.match(h.elements.get('build').title,/侧链/);
  assert.equal(h.elements.get('graph-structure').children.some(e=>e.id==='stinger-trigger-frame'),false);
  h.elements.get('build').events.get('click')();assert.equal(posts(h).length,0);
 }
});
test('fixed sidechain UI rejects stale missing Cue invalid gain and legacy command dispatch',async()=>{
 for(const change of ['source','policy','definition','missing','overlay','cue','gain']){
  const h=await harness(),s=sidechainSession(),c={type:'set-fixed-sidechain',expectedDefinition:s.draft.fixed_sidechain.definition,musicGainDb:-6,sidechainEnabled:false,...boundHashes};
  if(change==='source')c.expectedSourceSha256='d'.repeat(64);else if(change==='policy')c.expectedPolicySha256='d'.repeat(64);else if(change==='definition')c.expectedDefinition='stale';else if(change==='missing')delete s.draft.fixed_sidechain;else if(change==='overlay')delete s.draft.stinger_overlay;else if(change==='cue')s.draft.cue_timing=timedGraphSession().draft.cue_timing;else c.musicGainDb=0.5;
  h.app.setSession(s);await h.app.sendCommand(c);assert.equal(posts(h).length,0,change);
 }
 for(const schema of ['bugu.sme.web-draft/v1','bugu.sme.web-draft/v2']){
  const h=await harness(),s=sidechainSession(),c={type:'set-fixed-sidechain',expectedDefinition:s.draft.fixed_sidechain.definition,musicGainDb:-6,sidechainEnabled:false,...boundHashes};s.draft={...s.draft,schema,scenes:[]};h.app.setSession(s);await h.app.sendCommand(c);assert.equal(posts(h).length,0,schema);
 }
});

// Explicit capability never delegates this composition to an old runtime.
test('fixed sidechain exposes a saved-only Build and trigger only with the dedicated capability',async()=>{
 for(const saved of [true,false]){
  const h=await harness({fixedSidechainBuildV1:true,stingerOverlayEditV1:true}),s=sidechainSession({saved});s.draft.dirty=!saved;h.app.setSession(s);
  assert.equal(h.elements.get('build').disabled,!saved);
  const trigger=h.elements.get('graph-structure').children.find(e=>e.id==='stinger-trigger-frame');
  assert.ok(trigger);assert.equal(trigger.disabled,false,'dedicated sidechain capability must enable the actual input');
  trigger.value='33024';trigger.events.get('input')();
  h.elements.get('build').events.get('click')();await settle();
  if(saved){assert.equal(posts(h).length,1);assert.equal(JSON.parse(posts(h)[0].options.body).triggerAtFrame,33024);}else assert.equal(posts(h).length,0);
 }
});

const gainCapability={schema:'bugu.sme.layer-gain-edit/v1',min_db:-60,max_db:0,step_db:1};
function gainSession(){const s=graphSession();s.draft.layer_gain_edit=gainCapability;return s;}
const gainForms=h=>h.elements.get('graph-states').querySelectorAll('form');
test('V3 per-track gain form sends one exact command, preserves confirmed model and never submits on input',async()=>{
 const h=await harness(),s=gainSession();h.app.setSession(s);const before=JSON.stringify(s.draft),forms=gainForms(h);assert.equal(forms.length,3);
 const form=forms[0],input=form.children.find(x=>x.tag==='input');assert.equal(input.value,'-10');assert.equal(input.min,'-60');assert.equal(input.max,'0');assert.equal(input.step,'1');
 submit(form);assert.match(texts(form),/请先修改/);assert.equal(posts(h).length,0);
 input.value='-12';assert.equal(posts(h).length,0);submit(form);submit(form);await settle();assert.equal(posts(h).length,1);assert.equal(JSON.stringify(s.draft),before);
 assert.deepEqual(JSON.parse(posts(h)[0].options.body).action,{type:'set-layer-gain',stateId:'作者状态-0',segmentId:'segment-0',layerId:'layer-0',expectedGainDb:-10,gainDb:-12,...boundHashes});
});
test('V3 gain forms reject invalid numeric text and protect stale/busy/bounded sessions',async()=>{
 for(const value of ['', '-61','1','-1.5','1e0',' 0','NaN','--1']){const h=await harness();h.app.setSession(gainSession());const form=gainForms(h)[0];form.children.find(x=>x.tag==='input').value=value;submit(form);await settle();assert.equal(posts(h).length,0,value);assert.match(texts(form),/整数/);}
 for(const change of ['revision','source','policy','session','capability','membership','gain']){const h=await harness();h.app.setSession(gainSession());const stale=gainForms(h)[0];stale.children.find(x=>x.tag==='input').value='-12';const next=gainSession();if(change==='revision')next.revision++;if(change==='source')next.draft.draft_sha256='d'.repeat(64);if(change==='policy')next.draft.policy_sha256='d'.repeat(64);if(change==='session')next.id='other';if(change==='capability')delete next.draft.layer_gain_edit;if(change==='membership')next.draft.states[0].segment_id='new';if(change==='gain')next.draft.states[0].layers[0].gain_db=-7;h.app.setSession(next);submit(stale);await settle();assert.equal(posts(h).length,0,change);}
 for(const overrides of [{locked:true},{actionCount:15},{generation:8}]){const h=await harness();h.app.setSession(Object.assign(gainSession(),overrides));const form=gainForms(h)[0];assert.equal(form.children.find(x=>x.tag==='button').disabled,true);form.children.find(x=>x.tag==='input').value='-12';submit(form);await settle();assert.equal(posts(h).length,0);}
});
test('old tools/compositions have no V3 gain form and legacy cannot dispatch retained action',async()=>{
 for(const mode of ['old','stinger','sidechain','bad-capability']){const h=await harness(),s=gainSession();if(mode==='old')delete s.draft.layer_gain_edit;if(mode==='stinger')s.draft.stinger_overlay={definition:'{}'};if(mode==='sidechain')s.draft.fixed_sidechain={definition:'{}'};if(mode==='bad-capability')s.draft.layer_gain_edit={...gainCapability,step_db:2};h.app.setSession(s);assert.equal(gainForms(h).length,0,mode);}
 for(const explicitGraphV3 of [false,true]){const h=await harness({explicitGraphV3});const s=gainSession();h.app.setSession(s);const action={type:'set-layer-gain',stateId:s.draft.states[0].id,segmentId:'segment-0',layerId:'layer-0',expectedGainDb:-10,gainDb:-12,...boundHashes};if(explicitGraphV3){s.draft={schema:'bugu.sme.web-draft/v1',scenes:[],dirty:false,document_revision:1,draft_sha256:'a'.repeat(64)};h.app.setSession(s);}await h.app.sendCommand(action);assert.equal(posts(h).length,0);}
});

const swapCapability={schema:'bugu.sme.layer-sound-swap/v1',different_states:true};
function swapSession(){const s=gainSession();s.draft.layer_sound_swap=swapCapability;return s;}
const swapForm=h=>h.elements.get('graph-structure').children.find(x=>x.dataset.command==='swap-layer-sounds');
function chooseSwap(form,a='layer-0',b='layer-1'){const selects=form.children.filter(x=>x.tag==='select');selects[0].value=a;selects[0].events.get('change')();selects[1].value=b;selects[1].events.get('change')();return selects;}
const swapAction={type:'swap-layer-sounds',stateAId:'作者状态-0',segmentAId:'segment-0',layerAId:'layer-0',expectedSoundAId:'sound-0',stateBId:'作者状态-1',segmentBId:'segment-1',layerBId:'layer-1',expectedSoundBId:'sound-1',...boundHashes};
test('V3 swap selects are explicit, source-labelled and submit one exact action without optimistic mutations',async()=>{
 const h=await harness(),s=swapSession();h.app.setSession(s);const form=swapForm(h),before=JSON.stringify(s.draft);
 assert.ok(form);assert.match(texts(form),/保留音轨位置、增益和媒体/);assert.match(texts(form),/sound-0/);
 assert.equal(form.children.find(x=>x.id==='graph-sound-swap-apply').disabled,true);submit(form);assert.equal(posts(h).length,0);
 chooseSwap(form);assert.equal(posts(h).length,0);assert.match(texts(form),/A：作者状态-0.*sound-0.*B：作者状态-1.*sound-1/);
 submit(form);submit(form);await settle();assert.equal(posts(h).length,1);assert.equal(JSON.stringify(s.draft),before);
 const body=JSON.parse(posts(h)[0].options.body);assert.deepEqual(body.action,swapAction);assert.equal(body.expectedRevision,2);
});
test('V3 swap Clear and navigation discard choices, same-state choices never submit',async()=>{
 const h=await harness();h.app.setSession(swapSession());const form=swapForm(h),selects=chooseSwap(form);
 const clear=form.children.find(x=>x.id==='graph-sound-swap-clear');assert.equal(clear.type,'button');clear.events.get('click')();assert.deepEqual(selects.map(x=>x.value),['','']);submit(form);assert.equal(posts(h).length,0);
 chooseSwap(form,'layer-0','layer-0');submit(form);assert.match(texts(form),/不同状态/);assert.equal(posts(h).length,0);
 chooseSwap(form);h.canvas.callbacks.selectEdge('edge-Ω');assert.deepEqual(selects.map(x=>x.value),['','']);
 chooseSwap(form);h.elements.get('project-select').events.get('change')();assert.deepEqual(selects.map(x=>x.value),['','']);assert.equal(posts(h).length,0);
});
test('V3 swap clears stale snapshots and blocks detached stale forms',async()=>{
 for(const change of ['revision','source','policy','session','capability','membership','sound']){
  const h=await harness();h.app.setSession(swapSession());const old=swapForm(h),oldSelects=chooseSwap(old),next=swapSession();
  if(change==='revision')next.revision++;if(change==='source')next.draft.draft_sha256='d'.repeat(64);if(change==='policy')next.draft.policy_sha256='d'.repeat(64);if(change==='session')next.id='other';if(change==='capability')delete next.draft.layer_sound_swap;if(change==='membership')next.draft.states[0].segment_id='new';if(change==='sound')next.draft.states[0].layers[0].sound_id='new';
  h.app.setSession(next);assert.deepEqual(oldSelects.map(x=>x.value),['',''],change);assert.deepEqual(swapForm(h).children.filter(x=>x.tag==='select').map(x=>x.value),['','']);submit(old);await settle();assert.equal(posts(h).length,0,change);
 }
});
test('V3 swap fails closed for old tools, composed profiles, busy and bounded sessions',async()=>{
 for(const mode of ['old','bad-capability','stinger','sidechain','busy','actions','generations','disabled']){
  const h=await harness({explicitGraphV3:mode!=='disabled'}),s=swapSession();
  if(mode==='old')delete s.draft.layer_sound_swap;if(mode==='bad-capability')s.draft.layer_sound_swap={...swapCapability,different_states:false};if(mode==='stinger')s.draft.stinger_overlay={definition:'{}'};if(mode==='sidechain')s.draft.fixed_sidechain={definition:'{}'};if(mode==='busy')s.locked=true;if(mode==='actions')s.actionCount=15;if(mode==='generations')s.generation=8;
  h.app.setSession(s);const form=swapForm(h);chooseSwap(form);assert.equal(form.children.find(x=>x.id==='graph-sound-swap-apply').disabled,true,mode);submit(form);await h.app.sendCommand(swapAction);assert.equal(posts(h).length,0,mode);
 }
 for(const schema of ['bugu.sme.web-draft/v1','bugu.sme.web-draft/v2']){const h=await harness(),s=swapSession();s.draft={...s.draft,schema,scenes:[]};h.app.setSession(s);await h.app.sendCommand(swapAction);assert.equal(posts(h).length,0);}
});
test('V3 gain and swap use shared operation lock and refreshed history bindings',async()=>{
 for(const first of ['gain','swap']){
  const h=await harness(),s=swapSession();h.app.setSession(s);const swap=swapForm(h),gain=gainForms(h)[0];chooseSwap(swap);gain.children.find(x=>x.tag==='input').value='-12';
  submit(first==='gain'?gain:swap);submit(first==='gain'?swap:gain);await settle();assert.equal(posts(h).length,1);assert.equal(JSON.parse(posts(h)[0].options.body).action.type,first==='gain'?'set-layer-gain':'swap-layer-sounds');
 }
 const h=await harness(),s=swapSession();s.draft.states[0].layers[0].gain_db=-12;s.revision=3;s.draft.draft_sha256='d'.repeat(64);h.app.setSession(s);chooseSwap(swapForm(h));submit(swapForm(h));await settle();assert.equal(JSON.parse(posts(h)[0].options.body).expectedRevision,3);assert.equal(s.draft.states[0].layers[0].gain_db,-12);
});

function membershipSession(counts=[2,1,1]) {
  const s=graphSession(counts.length); let next=0;
  s.draft.states.forEach((state,i)=>{state.layers=Array.from({length:counts[i]},()=>{const n=next++;return {id:`layer-${n}`,name:`Layer ${n}`,sound_id:`sound-${n}`,sound_name:`Sound ${n}`,gain_db:-10};});});
  s.draft.layer_membership_edit={schema:'bugu.sme.layer-membership-edit/v1',min_tracks:1,max_tracks:4,max_total_tracks:16,available_sound_ids:Array.from({length:16-next},(_,i)=>`sound-${next+i}`)};
  return s;
}
const membershipForms=h=>h.elements.get('graph-states').querySelectorAll('form').filter(e=>e.dataset.command==='add-layer');
const removeButtons=h=>h.elements.get('graph-states').querySelectorAll('button').filter(e=>e.dataset.command==='remove-layer');
function fillMembership(form,id='新轨-😀',sound='sound-4') {
  const input=form.children.find(e=>e.tag==='input'),select=form.children.find(e=>e.tag==='select'); input.value=id;input.dispatchEvent({type:'input'});select.value=sound;select.dispatchEvent({type:'change'});
}
test('membership renders exact retained pool, per-state forms, reversible labels and last-track protection',async()=>{
  const h=await harness();h.app.setSession(membershipSession());const forms=membershipForms(h);
  assert.equal(forms.length,3);assert.equal(forms[0].children.find(e=>e.tag==='select').options.length,13);
  assert.match(texts(forms[0]),/0 dB/);assert.match(texts(forms[0]),/不是试听路线选择/);
  assert.match(texts(h.elements.get('graph-states')),/原始媒体不删除/);assert.match(texts(h.elements.get('graph-states')),/最后一条音轨不能移除/);
  assert.deepEqual(removeButtons(h).map(e=>e.disabled),[false,false,true,true]);assert.equal(posts(h).length,0);
});
test('membership add submits once with exact state, segment, count, hashes and Unicode ID without optimistic mutation',async()=>{
  const h=await harness(),s=membershipSession();h.app.setSession(s);const before=JSON.stringify(s),form=membershipForms(h)[0];fillMembership(form);submit(form);submit(form);await settle();
  assert.equal(posts(h).length,1);assert.deepEqual(JSON.parse(posts(h)[0].options.body).action,{type:'add-layer',stateId:'作者状态-0',segmentId:'segment-0',layerId:'新轨-😀',soundId:'sound-4',expectedLayerCount:2,expectedSourceSha256:'b'.repeat(64),expectedPolicySha256:'c'.repeat(64)});assert.equal(JSON.stringify(s),before);
});
test('membership remove binds exact current sound and gain and never deletes source',async()=>{
  const h=await harness(),s=membershipSession();h.app.setSession(s);const before=JSON.stringify(s),button=removeButtons(h)[0];button.events.get('click')();button.events.get('click')();await settle();
  assert.equal(posts(h).length,1);assert.deepEqual(JSON.parse(posts(h)[0].options.body).action,{type:'remove-layer',stateId:'作者状态-0',segmentId:'segment-0',layerId:'layer-0',expectedSoundId:'sound-0',expectedGainDb:-10,expectedLayerCount:2,expectedSourceSha256:'b'.repeat(64),expectedPolicySha256:'c'.repeat(64)});assert.equal(JSON.stringify(s),before);
});
test('membership keeps historical C1 sound references usable while rejecting C1 in new track IDs',async()=>{
  for(const operation of ['add','remove']){
    const h=await harness(),s=membershipSession();
    s.draft.states[0].layers[0].sound_id='existing\u0080sound';
    s.draft.layer_membership_edit.available_sound_ids[0]='available\u0081sound';
    h.app.setSession(s);assert.equal(membershipForms(h).length,3);
    if(operation==='add'){
      const form=membershipForms(h)[0];fillMembership(form,'bad\u0080track','available\u0081sound');assert.equal(form.children.find(e=>e.tag==='button').disabled,true);
      fillMembership(form,'new-track','available\u0081sound');submit(form);
    }else removeButtons(h)[0].events.get('click')();
    await settle();assert.equal(posts(h).length,1);
    const action=JSON.parse(posts(h)[0].options.body).action;
    assert.equal(operation==='add'?action.soundId:action.expectedSoundId,operation==='add'?'available\u0081sound':'existing\u0080sound');
  }
});
test('membership ID rejects byte overflow, controls, unpaired surrogates, and visible global collisions',async()=>{
  const h=await harness();h.app.setSession(membershipSession());const form=membershipForms(h)[0];
  for(const id of ['', '界'.repeat(43), '\ud800','bad\u0080','bad\n','作者状态-0','segment-0','layer-0','sound-0','sound-4','branch']){fillMembership(form,id);submit(form);assert.equal(form.children.find(e=>e.tag==='button').disabled,true,id);}
  fillMembership(form,'界'.repeat(42));assert.equal(form.children.find(e=>e.tag==='button').disabled,false);assert.equal(posts(h).length,0);
});
test('membership full states, no spare pool, malformed capability and composed profiles fail closed',async()=>{
  const h=await harness();h.app.setSession(membershipSession([4,4,4,4]));assert.equal(membershipForms(h).length,4);assert.match(texts(membershipForms(h)[0]),/已满/);
  assert.equal(membershipForms(h)[0].children.find(e=>e.tag==='input').disabled,true);assert.equal(membershipForms(h)[0].children.find(e=>e.tag==='button').disabled,true);
  for(const change of [s=>delete s.draft.layer_membership_edit,s=>s.draft.layer_membership_edit.available_sound_ids.pop(),s=>s.draft.layer_membership_edit.available_sound_ids[0]='sound-0',s=>s.draft.layer_membership_edit.max_tracks=5,s=>s.draft.stinger_overlay={definition:'{}'},s=>s.draft.fixed_sidechain={definition:'{}'}]){
    const next=membershipSession();change(next);h.app.setSession(next);assert.equal(membershipForms(h).length,0);assert.equal(removeButtons(h).length,0);
  }
});
test('membership blocks capability absent, locked, action and generation limits',async()=>{
  for(const [options,override] of [[{explicitGraphV3:false},{}],[{},{locked:true}],[{},{actionCount:15}],[{},{generation:8}]]){
    const h=await harness(options),s=Object.assign(membershipSession(),override);h.app.setSession(s);const form=membershipForms(h)[0];fillMembership(form);submit(form);removeButtons(h)[0].events.get('click')();await settle();assert.equal(posts(h).length,0);
  }
});
test('membership detached forms reset across revision, session and capability changes',async()=>{
  for(const change of [s=>s.revision++,s=>s.id='other-session',s=>s.draft.layer_membership_edit.available_sound_ids.reverse()]){
    const h=await harness();h.app.setSession(membershipSession());const old=membershipForms(h)[0],remove=removeButtons(h)[0];fillMembership(old);
    const next=membershipSession();change(next);h.app.setSession(next);submit(old);remove.events.get('click')();await settle();
    assert.equal(posts(h).length,0);assert.equal(membershipForms(h)[0].children.find(e=>e.tag==='input').value,'');
  }
});
test('membership direct dispatch rejects stale count, sound, gain, hashes, missing targets and unavailable sounds',async()=>{
  const h=await harness(),s=membershipSession();h.app.setSession(s);
  const remove={type:'remove-layer',stateId:'作者状态-0',segmentId:'segment-0',layerId:'layer-0',expectedSoundId:'sound-0',expectedGainDb:-10,expectedLayerCount:2,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};
  for(const patch of [{expectedLayerCount:1},{expectedGainDb:0},{expectedSoundId:'sound-1'},{segmentId:'missing'},{layerId:'missing'},{expectedPolicySha256:'old'},{stateId:'作者状态-1',segmentId:'segment-1',layerId:'layer-2',expectedSoundId:'sound-2',expectedLayerCount:1}])await h.app.sendCommand({...remove,...patch});
  for(const patch of [{soundId:'sound-0'},{layerId:'sound-4'},{expectedLayerCount:1}])await h.app.sendCommand({...remove,type:'add-layer',layerId:'fresh',soundId:'sound-4',...patch});
  assert.equal(posts(h).length,0);
});
test('membership authoritative removal returns source to pool; re-add defaults to native gain and fresh snapshot bindings',async()=>{
  const h=await harness(),initial=membershipSession([4,4,4,4]);h.app.setSession(initial);
  const next=structuredClone(initial);next.revision++;next.draft.draft_sha256='d'.repeat(64);next.draft.states[0].layers.splice(0,1);next.draft.layer_membership_edit.available_sound_ids=['sound-0'];h.app.setSession(next);
  const form=membershipForms(h)[0];assert.equal(form.children.find(e=>e.tag==='select').options[1].value,'sound-0');fillMembership(form,'replacement','sound-0');submit(form);await settle();
  const action=JSON.parse(posts(h)[0].options.body).action;assert.equal(action.expectedLayerCount,3);assert.equal(action.expectedSourceSha256,'d'.repeat(64));assert.equal(action.soundId,'sound-0');assert.equal('gainDb' in action,false);assert.equal('busId' in action,false);assert.equal(next.draft.states[0].layers.length,3);
});
test('membership supports Cue V3 but rejects visible cue ID collisions and occupied sources',async()=>{
  const h=await harness({exitCueTimingV3:true}),s=membershipSession();s.draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',sample_rate:48000,ppq:960,bpm:120,frames_per_tick:25,min_tick:2880,max_tick:4608,states:s.draft.states.map(state=>({state:state.id,segment:state.segment_id,cue:`cue-${state.id}`,tick:3840,frame:96000}))};
  h.app.setSession(s);const form=membershipForms(h)[0];fillMembership(form,'cue-作者状态-0');assert.equal(form.children.find(e=>e.tag==='button').disabled,true);fillMembership(form,'fresh','sound-0');assert.equal(form.children.find(e=>e.tag==='button').disabled,true);fillMembership(form);submit(form);await settle();assert.equal(posts(h).length,1);
});
test('membership failure leaves authoritative source unchanged and uses shared operation error display',async()=>{
  const h=await harness(),s=membershipSession();h.app.setSession(s);const original=JSON.stringify(s);removeButtons(h)[0].events.get('click')();await settle();assert.equal(JSON.stringify(s),original);assert.match(texts(h.elements.get('notice-text')),/尚未确认/);
});

test('membership keyboard submit shares admission and focused controls return to current state heading after refresh',async()=>{
  const h=await harness();h.app.setSession(membershipSession());const form=membershipForms(h)[0];fillMembership(form);
  assert.equal(form.children.find(e=>e.tag==='button').type,'submit');
  h.document.activeElement=removeButtons(h)[0];const originalLookup=h.document.getElementById;
  h.document.getElementById=id=>id==='graph-membership-heading-0'?membershipForms(h)[0].children.find(e=>e.id===id):originalLookup(id);
  const next=membershipSession();next.revision++;h.app.setSession(next);
  assert.equal(membershipForms(h)[0].children.find(e=>e.tag==='h4').focused,true);
  assert.equal(membershipForms(h)[0].children.find(e=>e.tag==='input').value,'');assert.equal(posts(h).length,0);
});

test('media catalog panel receives exact current session and capability without posting or mutating it',async()=>{
  for(const enabled of [true,false]){const h=await harness({mediaCatalogV3:enabled});const s=graphSession(),before=JSON.stringify(s);h.app.setSession(s);assert.equal(h.catalog.model.session,s);assert.equal(h.catalog.model.token,'test');assert.equal(h.catalog.model.disabled,!enabled);assert.equal(JSON.stringify(s),before);assert.equal(posts(h).length,0);
  const next=graphSession(3,{revision:3,locked:true});h.app.setSession(next);assert.equal(h.catalog.model.session,next);assert.equal(h.catalog.model.disabled,true);}
});

test('source audition capability and playback handoff stay separate from V3 Live',async()=>{
  for(const enabled of [true,false]){
    const h=await harness({mediaCatalogV3:true,sourceAuditionV1:enabled,initialLive:true});h.app.setSession(graphSession());
    assert.equal(h.catalog.model.canAudition,enabled);assert.equal(h.catalog.model.disabled,false);
    assert.equal(h.elements.get('live-play').disabled,true,'V3 Live remains unavailable');
    let pauses=0;h.elements.get('audio-player').pause=()=>{pauses++;};
    h.catalog.model.onBeforePlayback();assert.equal(pauses,1,'source Play pauses rendered WAV synchronously');
    const stops=h.catalog.stops;h.elements.get('audio-player').events.get('play')();
    assert.equal(h.catalog.stops,stops+1,'rendered WAV Play releases source before playback admission');
    assert.equal(posts(h).length,0,'playback coordination creates no native operation');
  }
});
function initialStateSession(){const s=graphSession();s.draft.initial_state_edit={schema:'bugu.sme.initial-state-edit/v1'};s.draft.edges.push({id:'return',from:'作者状态-2',to:'作者状态-0'});return s;}
function initialForm(h){return h.elements.get('graph-structure').children.find(c=>c.dataset.command==='set-initial-state');}
test('initial state uses explicit selection and Apply, sends once, and leaves confirmed model untouched',async()=>{
 const h=await harness(),s=initialStateSession();h.app.setSession(s);const before=JSON.stringify(s.draft),form=initialForm(h),target=form.children.find(c=>c.tag==='select'),apply=form.children.find(c=>c.type==='submit');
 assert.equal(apply.disabled,true);target.value='作者状态-2';target.events.get('change')();assert.equal(posts(h).length,0);assert.equal(apply.disabled,false);
 submit(form);submit(form);await settle();assert.equal(posts(h).length,1);const body=JSON.parse(posts(h)[0].options.body);
 assert.deepEqual(body.action,{type:'set-initial-state',expectedInitialStateId:'作者状态-0',initialStateId:'作者状态-2',expectedSourceSha256:'b'.repeat(64),expectedPolicySha256:'c'.repeat(64)});assert.equal(body.expectedRevision,2);assert.equal(JSON.stringify(s.draft),before);
});
test('initial state rejects missing capability, composed, unreachable, no-op, stale and dismissed selections',async()=>{
 for(const extension of [null,'stinger_overlay','fixed_sidechain']){const h=await harness(),s=initialStateSession();if(extension)s.draft[extension]={definition:'{}'};else delete s.draft.initial_state_edit;h.app.setSession(s);assert.equal(initialForm(h),undefined);await h.app.sendCommand({type:'set-initial-state',expectedInitialStateId:s.draft.initial_state,initialStateId:'作者状态-2',expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256});assert.equal(posts(h).length,0);}
 const h=await harness(),s=initialStateSession();h.app.setSession(s);let form=initialForm(h),target=form.children.find(c=>c.tag==='select');submit(form);assert.equal(posts(h).length,0);
 target.value='作者状态-2';target.events.get('change')();form.children.find(c=>c.type==='button').events.get('click')();submit(form);assert.equal(posts(h).length,0);assert.equal(target.value,s.draft.initial_state);
 target.value='作者状态-2';target.events.get('change')();form.events.get('keydown')({key:'Escape',preventDefault(){}});submit(form);assert.equal(posts(h).length,0);
 target.value='作者状态-2';target.events.get('change')();h.app.setSession({...s,revision:3});submit(form);assert.equal(posts(h).length,0);
 const u=await harness(),unreachable=initialStateSession();unreachable.draft.edges.pop();u.app.setSession(unreachable);form=initialForm(u);target=form.children.find(c=>c.tag==='select');target.value='作者状态-2';target.events.get('change')();submit(form);assert.equal(posts(u).length,0);assert.match(texts(form),/必须能/);
});

test('initial state navigation cancels detached form, reopen is fresh, and limits disable admission',async()=>{
 for(const event of ['popstate','pagehide']){const h=await harness(),s=initialStateSession();h.app.setSession(s);const form=initialForm(h),target=form.children.find(c=>c.tag==='select');target.value='作者状态-2';target.events.get('change')();for(const fn of h.windowEvents.get(event)||[])fn();submit(form);assert.equal(posts(h).length,0);h.app.setSession({...s,revision:3});const fresh=initialForm(h);assert.notEqual(fresh,form);assert.equal(fresh.children.find(c=>c.tag==='select').value,s.draft.initial_state);}
 for(const patch of [{locked:true},{actionCount:15},{generation:8}]){const h=await harness(),s=Object.assign(initialStateSession(),patch);h.app.setSession(s);const form=initialForm(h),target=form.children.find(c=>c.tag==='select');target.value='作者状态-2';target.events.get('change')();assert.equal(form.children.find(c=>c.type==='submit').disabled,true);submit(form);assert.equal(posts(h).length,0);}
});

test('initial-state fresh selection works after Back, BFCache return or identical snapshot refresh',async()=>{
 for(const flow of ['back','bfcache','same-snapshot']){
  const h=await harness(),s=initialStateSession();h.app.setSession(s);const old=initialForm(h),oldTarget=old.children.find(c=>c.tag==='select');oldTarget.value='作者状态-2';oldTarget.events.get('change')();assert.equal(old.children.find(c=>c.type==='submit').disabled,false);
  const emit=(name,event={})=>{for(const fn of h.windowEvents.get(name)||[])fn(event);};
  if(flow==='back')emit('popstate');else {emit('pagehide');if(flow==='bfcache')emit('pageshow',{persisted:true});else h.app.setSession(structuredClone(s));}
  const fresh=initialForm(h);assert.notEqual(fresh,old);assert.equal(fresh.children.find(c=>c.tag==='select').value,s.draft.initial_state);assert.equal(fresh.children.find(c=>c.type==='submit').disabled,true);
  oldTarget.value='作者状态-2';oldTarget.events.get('change')();submit(old);assert.equal(posts(h).length,0,'detached form stays cancelled');
  const target=fresh.children.find(c=>c.tag==='select');target.value='作者状态-2';target.events.get('change')();assert.equal(fresh.children.find(c=>c.type==='submit').disabled,false);assert.equal(posts(h).length,0);submit(fresh);submit(fresh);await settle();assert.equal(posts(h).length,1);assert.equal(JSON.parse(posts(h)[0].options.body).action.initialStateId,'作者状态-2');
 }
});

// Synthetic DOM/API-intent coverage only, not native or PCM qualification.
function tempoStingerSession(overrides={}) {
 const s=stingerSession(overrides);Object.assign(s.draft,{constant_tempo:constantTempoFacts(128),constant_tempo_stinger_edit:{schema:'bugu.sme.constant-tempo-stinger-edit/v1'},layer_gain_edit:gainCapability,plan_sha256:'d'.repeat(64)});return s;
}
test('versioned tempo Stinger exposes only narrow edit forms and sends bound ID/sync',async()=>{
 const h=await harness({constantTempoStingerEditV1:true}),s=tempoStingerSession();h.app.setSession(s);
 assert.equal(h.elements.get('graph-edges').children.length,0);assert.equal(h.canvas.model.structureEditable,false);assert.equal(h.canvas.model.layoutEditable,false);
 assert.equal(gainForms(h).length,3);const form=stingerForm(h);assert.ok(form);assert.equal(form.children.find(e=>e.tag==='button').disabled,false);
 assert.deepEqual(h.elements.get('graph-structure').children.filter(e=>e.tag==='form').map(e=>e.dataset.command),['set-stinger-overlay']);
 form.children.find(e=>e.id==='stinger-id').value='0020000000000001';submit(form);await settle();assert.equal(posts(h).length,1);assert.equal(JSON.parse(posts(h)[0].options.body).action.type,'set-stinger-overlay');
});
test('tempo Stinger requires exact new marker and capability independently of legacy pins',async()=>{
 for(const marker of [undefined,null,{},true,{schema:'wrong'},{schema:'bugu.sme.constant-tempo-stinger-edit/v1',extra:true}]){
  const h=await harness({constantTempoStingerEditV1:true,constantTempoStingerBuildV1:true,stingerOverlayEditV1:true,stingerOverlayBuildV1:true}),s=tempoStingerSession({saved:true});s.draft.dirty=false;s.draft.constant_tempo_stinger_edit=marker;s.draft.constant_tempo_edit={schema:'bugu.sme.constant-tempo-edit/v1'};h.app.setSession(s);
  assert.equal(gainForms(h).length,0);assert.equal(h.elements.get('build').disabled,true);assert.equal(h.elements.get('undo').disabled,true);
  await h.app.sendCommand({type:'undo'});assert.equal(posts(h).length,0);
 }
 const h=await harness({stingerOverlayEditV1:true,stingerOverlayBuildV1:true}),s=tempoStingerSession({saved:true});s.draft.dirty=false;h.app.setSession(s);assert.equal(h.elements.get('build').disabled,true);assert.equal(gainForms(h).length,0);
});
test('tempo Stinger allows saved-only build with new build capability, blocks broad edits',async()=>{
 for(const [saved,dirty] of [[true,false],[false,true],[true,true]]){
  const h=await harness({constantTempoStingerBuildV1:true,constantTempoStingerEditV1:true}),s=tempoStingerSession({saved});s.draft.dirty=dirty;h.app.setSession(s);assert.equal(h.elements.get('build').disabled,!saved||dirty);
  for(const type of ['set-initial-state','add-layer','remove-layer','swap-layer-sounds','set-node-position','retarget','split-state','merge-state','add-edge','remove-edge','set-fixed-sidechain'])await h.app.sendCommand({type});assert.equal(posts(h).length,0);
  if(saved&&!dirty){h.elements.get('build').events.get('click')();await settle();assert.equal(posts(h).length,1);const body=JSON.parse(posts(h)[0].options.body);assert.equal(body.triggerAtFrame,32768);assert.equal(body.route,undefined);}
 }
});
test('tempo Stinger dirty audition uses own capability and default route trigger request',async()=>{
 for(const enabled of [false,true]){
  const h=await harness({constantTempoStingerDraftAuditionV1:enabled}),s=tempoStingerSession();h.app.setSession(s);assert.equal(h.elements.get('draft-audition-panel').hidden,false);assert.equal(h.elements.get('draft-audition').disabled,!enabled);
  h.elements.get('draft-audition').events.get('click')();await settle();assert.equal(posts(h).length,Number(enabled));
  if(enabled){const body=JSON.parse(posts(h)[0].options.body);assert.equal(body.triggerAtFrame,32768);assert.equal(body.expectedDraftSha256,s.draft.draft_sha256);assert.equal(body.expectedPlanSha256,s.draft.plan_sha256);assert.equal(body.route,undefined);}
 }
});
function tempoStingerArtifact(s){return {id:'combo-wav',url:'/api/artifacts/combo-wav',sha256:'e'.repeat(64),bytes:100,revision:s.revision,mediaType:'audio/wav',constantTempoStinger:{schema:'bugu.sme.constant-tempo-stinger-artifact/v1',bpm:128},overlay:{eventId:'ffffffffffffffff',sync:'next_bar',requestedFrame:32768,effectiveFrame:90000,boundaryFrame:360000,drainedFrame:366000,acknowledged:true}};}
test('tempo Stinger saved export gates require new capabilities and exact combo proof, never restored private audition',async()=>{
 const h=await harness({constantTempoStingerBuildV1:true,constantTempoStingerRuntimeExportV1:true,constantTempoStingerPortableV1:true}),s=tempoStingerSession({saved:true});s.draft.dirty=false;s.artifact=tempoStingerArtifact(s);h.app.setSession(s);
 assert.equal(h.app.artifactMatchesSelection(s.artifact),true);assert.equal(h.app.runtimeExportProblem(),null);assert.equal(h.app.portableExportProblem(),null);
 for(const mutate of [a=>delete a.constantTempoStinger,a=>a.constantTempoStinger.bpm=120,a=>a.overlay.eventId='0000000000000001',a=>a.overlay.sync='immediate',a=>a.overlay.acknowledged=false,a=>a.constantTempoStingerDraft={schema:'bugu.sme.constant-tempo-stinger-draft-audition/v1'},a=>a.draftAudition={}]){
  const next=structuredClone(s);mutate(next.artifact);h.app.setSession(next);assert.equal(h.app.artifactMatchesSelection(next.artifact),false);assert.notEqual(h.app.runtimeExportProblem(),null);assert.notEqual(h.app.portableExportProblem(),null);
 }
 const old=await harness({constantTempoStingerBuildV1:true});old.app.setSession(s);assert.notEqual(old.app.runtimeExportProblem(),null);assert.notEqual(old.app.portableExportProblem(),null);
});

function arrangementStingerSession() {
 const s=membershipSession();Object.assign(s.draft,tempoStingerSession().draft,{states:s.draft.states,layer_membership_edit:s.draft.layer_membership_edit});
 s.draft.constant_tempo_stinger_arrangement={schema:'bugu.sme.constant-tempo-stinger-arrangement/v1'};
 s.draft.initial_state_edit={schema:'bugu.sme.initial-state-edit/v1'};s.draft.layer_sound_swap=swapCapability;
 s.draft.author_layout={schema:'bugu.sme.author-layout/v1',nodes:s.draft.states.map(state=>({state:state.id,x:100,y:100}))};
 s.draft.edges.push({id:'return',from:'作者状态-2',to:'作者状态-0'});return s;
}
test('explicit Stinger arrangement opens existing bounded controls without ordinary tempo-edit marker',async()=>{
 const h=await harness({constantTempoStingerEditV1:true}),s=arrangementStingerSession();h.app.setSession(s);
 assert.equal(s.draft.constant_tempo_edit,undefined);assert.equal(h.canvas.model.structureEditable,true);assert.equal(h.canvas.model.layoutEditable,true);
 assert.equal(h.elements.get('graph-edges').children.length,3);assert.ok(initialForm(h));assert.ok(swapForm(h));assert.equal(membershipForms(h).length,3);
 for(const kind of ['split-state','merge-state','add-edge','remove-edge','set-stinger-overlay'])assert.ok(structuralForm(h,kind),kind);
 assert.match(h.elements.get('arrangement-description').textContent,/独立编排能力/);assert.equal(h.elements.get('live-controls').hidden,true);assert.equal(h.elements.get('checkpoint-project').disabled,true);assert.equal(h.elements.get('media-update-project').disabled,true);
 for(const type of ['set-exit-cue','set-fixed-sidechain'])await h.app.sendCommand({type});assert.equal(posts(h).length,0);
});
test('old, malformed and orphan Stinger arrangement markers never widen controls or dispatch',async()=>{
 for(const mutation of [d=>delete d.constant_tempo_stinger_arrangement,d=>d.constant_tempo_stinger_arrangement=null,d=>d.constant_tempo_stinger_arrangement={},d=>d.constant_tempo_stinger_arrangement={schema:'wrong'},d=>d.constant_tempo_stinger_arrangement={schema:'bugu.sme.constant-tempo-stinger-arrangement/v1',extra:true},d=>delete d.constant_tempo_stinger_edit,d=>d.cue_timing={states:[]},d=>d.fixed_sidechain={definition:'{}'}]) {
  const h=await harness({constantTempoStingerEditV1:true}),s=arrangementStingerSession();mutation(s.draft);s.draft.constant_tempo_edit={schema:'bugu.sme.constant-tempo-edit/v1'};h.app.setSession(s);
  assert.equal(h.canvas.model.structureEditable,false);assert.equal(h.canvas.model.layoutEditable,false);assert.equal(h.elements.get('graph-edges').children.length,0);assert.equal(membershipForms(h).length,0);
  await h.app.sendCommand({type:'add-edge',edgeId:'extra',fromId:'作者状态-0',toId:'作者状态-2',...boundHashes});assert.equal(posts(h).length,0);
 }
 const h=await harness(),s=arrangementStingerSession();h.app.setSession(s);assert.equal(h.canvas.model.structureEditable,false);assert.equal(h.canvas.model.layoutEditable,false);
});
test('Stinger arrangement retains separate layout, membership, swap and initial-state subcapability gates',async()=>{
 for(const capability of ['author_layout','layer_membership_edit','layer_sound_swap','initial_state_edit']) {
  const h=await harness({constantTempoStingerEditV1:true}),s=arrangementStingerSession();delete s.draft[capability];h.app.setSession(s);
  if(capability==='author_layout'){assert.equal(h.canvas.model.layoutEditable,false);await h.app.sendCommand({type:'set-node-position',stateId:'作者状态-0',x:20,y:20,...boundHashes});}
  if(capability==='layer_membership_edit'){assert.equal(membershipForms(h).length,0);await h.app.sendCommand({type:'add-layer',stateId:'作者状态-0',segmentId:'segment-0',layerId:'new',soundId:'sound-4',expectedLayerCount:2,...boundHashes});}
  if(capability==='layer_sound_swap')await h.app.sendCommand({...swapAction,layerBId:'layer-2',expectedSoundBId:'sound-2'});
  if(capability==='initial_state_edit'){assert.equal(initialForm(h),undefined);await h.app.sendCommand({type:'set-initial-state',initialStateId:'作者状态-2',expectedInitialStateId:'作者状态-0',...boundHashes});}
  assert.equal(posts(h).length,0,capability);
 }
});
test('all Stinger arrangement command families dispatch current bindings without optimistic mutation',async()=>{
 const actions=[
  {type:'set-node-position',stateId:'作者状态-0',x:120,y:200},
  {type:'retarget',edgeId:'edge-Ω',expectedFrom:'作者状态-0',expectedTo:'作者状态-1',newFrom:'作者状态-0',newTo:'作者状态-2'},
  {type:'set-initial-state',initialStateId:'作者状态-2',expectedInitialStateId:'作者状态-0'},
  {...swapAction,layerBId:'layer-2',expectedSoundBId:'sound-2'},
  {type:'add-layer',stateId:'作者状态-0',segmentId:'segment-0',layerId:'new-layer',soundId:'sound-4',expectedLayerCount:2},
  {type:'remove-layer',stateId:'作者状态-0',segmentId:'segment-0',layerId:'layer-0',expectedSoundId:'sound-0',expectedGainDb:-10,expectedLayerCount:2},
  {type:'split-state',stateId:'作者状态-0',layerId:'layer-0',newStateId:'NewState',newEdgeId:'new-edge'},
  {type:'merge-state',stateId:'作者状态-2',expectedPredecessorId:'作者状态-1',expectedEdgeId:'branch'},
  {type:'add-edge',edgeId:'new-edge',fromId:'作者状态-0',toId:'作者状态-2'},
  {type:'remove-edge',edgeId:'return',expectedFrom:'作者状态-2',expectedTo:'作者状态-0'},
 ];
 for(const action of actions){const h=await harness({constantTempoStingerEditV1:true}),s=arrangementStingerSession();h.app.setSession(s);const before=JSON.stringify(s);await h.app.sendCommand({...action,...boundHashes});assert.equal(posts(h).length,1,action.type);assert.deepEqual(JSON.parse(posts(h)[0].options.body).action,{...action,...boundHashes});assert.equal(JSON.stringify(s),before);}
});
test('Stinger arrangement detached forms and delayed admission lose ownership on capability or document changes',async()=>{
 for(const mutate of [s=>delete s.draft.constant_tempo_stinger_arrangement,s=>s.id='other',s=>s.revision++,s=>s.draft.draft_sha256='a'.repeat(64)]) {
  const h=await harness({constantTempoStingerEditV1:true}),s=arrangementStingerSession();h.app.setSession(s);const stale=membershipForms(h)[0];fillMembership(stale);const next=structuredClone(s);mutate(next);h.app.setSession(next);submit(stale);await settle();assert.equal(posts(h).length,0);
 }
 const h=await harness({constantTempoStingerEditV1:true}),s=arrangementStingerSession();h.app.setSession(s);h.app.forgetRecovery();const oldFetch=h.context.fetch;let resolve;h.context.fetch=(url,options)=>url==='/api/recovery'?new Promise(done=>{resolve=done;}):oldFetch(url,options);
 const pending=h.app.sendCommand({type:'add-edge',edgeId:'late-edge',fromId:'作者状态-0',toId:'作者状态-2',...boundHashes});await settle();const next=structuredClone(s);delete next.draft.constant_tempo_stinger_arrangement;h.app.setSession(next);resolve({ok:true,json:async()=>({scope:'current-server',instanceId:'launch',sessions:[],warnings:[],active:null})});await pending;assert.equal(posts(h).length,0);
});

test('Stinger arrangement actual forms and canvas dispatch once through existing controls',async()=>{
 for(const type of ['add-layer','remove-layer','swap-layer-sounds','set-initial-state','set-node-position','retarget','split-state','merge-state','add-edge','remove-edge']) {
  const h=await harness({constantTempoStingerEditV1:true}),s=arrangementStingerSession();
  if(type==='split-state')s.draft.states[0].layers[1].id='layer-extra';
  if(type==='remove-edge')s.draft.edges.push({id:'shortcut',from:'作者状态-0',to:'作者状态-2'});
  if(type==='merge-state')s.draft.edges.pop();
  h.app.setSession(s);
  if(type==='add-layer'){const form=membershipForms(h)[0];fillMembership(form);submit(form);submit(form);}
  else if(type==='remove-layer'){const button=removeButtons(h)[0];button.events.get('click')();button.events.get('click')();}
  else if(type==='swap-layer-sounds'){const form=swapForm(h),selects=form.children.filter(x=>x.tag==='select');selects[0].value='layer-0';selects[1].value='layer-2';for(const select of selects)select.events.get('change')();submit(form);submit(form);}
  else if(type==='set-initial-state'){const form=initialForm(h),select=form.children.find(x=>x.tag==='select');select.value='作者状态-2';select.events.get('change')();submit(form);submit(form);}
  else if(type==='set-node-position')await h.canvas.callbacks.moveNode('作者状态-0',120,200);
  else if(type==='retarget'){const form=h.elements.get('graph-edges').children[0];form.children.filter(x=>x.tag==='select')[1].value='作者状态-2';submit(form);submit(form);}
  else {const form=prepareStructural(h,type);if(type==='add-edge'){field(form,'add-edge-from').value='作者状态-0';field(form,'add-edge-to').value='作者状态-2';}submit(form);submit(form);}
  await settle();assert.equal(posts(h).length,1,type);assert.equal(JSON.parse(posts(h)[0].options.body).action.type,type);
 }
});

function meterSession(){const s=graphSession();s.draft.fixed_meter=fixedMeterFacts();s.draft.fixed_meter_edit={schema:'bugu.sme.fixed-meter-edit/v1'};return s;}
test('fixed 6/8 uses separate strict edit and Build capabilities; read/export/Cue/Live stay closed',async()=>{
 const h=await harness({fixedMeterEditV1:true,fixedMeterBuildV1:true,mediaCatalogV3:true,sourceAuditionV1:true,sourceWaveform:true,initialLive:true});const s=meterSession();s.saved=true;s.draft.dirty=false;h.app.setSession(s);
 assert.equal(h.canvas.model.disabled,false);assert.equal(h.elements.get('build').disabled,false);
 assert.equal(h.elements.get('undo').disabled,false);assert.equal(h.elements.get('save-as').disabled,false);
 assert.equal(h.catalog.model.disabled,true);assert.equal(h.waveform.model.disabled,true);assert.equal(h.elements.get('live-controls').hidden,true);
 assert.match(h.elements.get('profile-scope').textContent,/6\/8/);
 assert.ok(h.app.runtimeExportProblem());assert.ok(h.app.portableExportProblem());assert.ok(h.app.draftAuditionProblem());
 await h.app.sendCommand({type:'set-exit-cue',tick:3000});assert.equal(posts(h).length,0);
 await h.app.sendCommand({type:'undo'});assert.equal(posts(h).length,1);assert.equal(JSON.parse(posts(h)[0].options.body).expectedRevision,2);
});
test('fixed 6/8 malformed/old-tool identities cannot borrow ordinary capability',async()=>{
 for(const mutate of [s=>{},s=>{s.draft.fixed_meter.bpm_unit='eighth';},s=>{s.draft.fixed_meter.beat_groups=[2,2,2];},s=>{s.draft.fixed_meter_edit.extra=true;},s=>{s.draft.constant_tempo=constantTempoFacts(120);}]){
  const h=await harness({graphBuildV3:true});const s=meterSession();mutate(s);h.app.setSession(s);
  assert.equal(h.canvas.model.disabled,true);assert.equal(h.elements.get('build').disabled,true);assert.equal(h.elements.get('save-as').disabled,true);
  await h.app.sendCommand({type:'undo'});assert.equal(posts(h).length,0);
 }
 const h=await harness({fixedMeterEditV1:true,fixedMeterBuildV1:true});const s=meterSession();s.draft.fixed_meter.loop_frames=384000;h.app.setSession(s);assert.equal(h.canvas.model.disabled,true);assert.equal(h.elements.get('build').disabled,true);
});
