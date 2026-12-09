import { LivePlayer } from '../web/live.ts';
// Execute the production frontend in a minimal DOM test double. This checks
// state transitions and network intent; it is not browser/layout/audio evidence.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { canResubmitPending } from '../web/recovery.ts';

class Element {
  constructor(){this.children=[];this.hidden=false;this.value='';this.dataset={};this.events=new Map();this.classList={add(){},remove(){},toggle(){}};this.style={setProperty(){}};}
  get options(){return this.children;}
  append(...children){this.children.push(...children);}
  replaceChildren(...children){this.children=children;}
  addEventListener(event,fn){this.events.set(event,fn);}
  querySelectorAll(){return [];}
  setAttribute(){}
  removeAttribute(){}
  setCustomValidity(message){this.validationMessage=message;}
  reportValidity(){}
  pause(){}
  load(){}
  getAttribute(){return null;}
}
const routeSource = stripTypeScriptTypes(await readFile(new URL('../web/route_audition.ts', import.meta.url), 'utf8'), { mode: 'strip' }).replace(/^import .*;\s*$/gm, '').replace(/^export /gm, '');
const source = routeSource + '\n' + stripTypeScriptTypes(await readFile(new URL('../web/app.ts',import.meta.url),'utf8'),{mode:'strip'})
  .replace(/^import .*;\s*$/gm,'')
  .replace('void initialize();','globalThis.app = { initialize, submitPending, startOperation, getPending: () => pending, configureSelection: (next, ids) => { session = next; selected = ids; render(); } };');
async function harness({stored=null, unavailable=false, storageDisabled=false,diskRecovery=undefined,savedSessionId=null,sessionError=null,sessionFailure=null,warnings=undefined,active=null,retainedSessions=[]}={}) {
  const elements=new Map(); const values=new Map([...(stored ? [['bugu.editor.pending',JSON.stringify(stored)]]:[]),...(savedSessionId ? [['bugu.editor.session',savedSessionId]]:[])]); const requests=[];
  const recovery={scope:'current-server',instanceId:'new-launch',...(diskRecovery?{diskRecovery}:{}),sessions:retainedSessions,active,warnings:warnings??[{operationId:'retained-op',kind:'save-as',reasons:['publication_unknown'],outputRelativePath:'operations/retained-op/saved-project'}]};
  const context=vm.createContext({mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),
    LivePlayer,canResubmitPending,console,URLSearchParams,URL,AbortController,TextEncoder,crypto:{randomUUID:()=> 'fresh-request'},setTimeout,
    document:{getElementById(id){if(!elements.has(id))elements.set(id,new Element());return elements.get(id);},createElement(){return new Element();},addEventListener(){}},
    Option: class extends Element {},
    window:{location:{hash:'#token=new-token',pathname:'/',search:''},addEventListener(){},setTimeout},
    history:{state:null,replaceState(){}},
    sessionStorage:{getItem(k){if(storageDisabled)throw Error('disabled');return values.get(k)||null;},setItem(k,v){if(storageDisabled)throw Error('disabled');values.set(k,v);},removeItem(k){values.delete(k);}},
    fetch:async(url,options)=>{
      requests.push({url,options});
      if(url.startsWith('/api/sessions/')&&options.method==='GET'&&savedSessionId){
        if(sessionFailure==='network')throw Error('network disconnected');
        if(sessionFailure==='invalid-json')return {ok:false,status:404,json:async()=>{throw Error('bad JSON');}};
        if(sessionError)return {ok:false,status:sessionError.status,json:async()=>({error:{code:sessionError.code,message:sessionError.message||'lookup failed'}})};
      }
      if(url==='/api/bootstrap')return {ok:true,json:async()=>({projects:[],recipes:[],capabilities:{maxActions:15,maxGenerations:8},limits:{}})};
      if(url==='/api/recovery'&&!unavailable)return {ok:true,json:async()=>recovery};
      return {ok:false,status:503,json:async()=>({error:{code:'unavailable',message:'unavailable'}})};
    },
  });
  vm.runInContext(source,context); await context.app.initialize();
  return {app:context.app,requests,values,elements};
}
const pending=instance=>({kind:'save-as',serverInstanceId:instance,requestId:'original-request',path:'/api/sessions/old-session/save-as',body:{requestId:'original-request',name:'branch',expectedRevision:2},operationId:null,phase:'preparing',cancellable:false,cancelRequested:false,uncertain:true});

test('new fragment token at same origin cannot replay an old unacknowledged POST',async()=>{
  const original=pending('old-launch'); const h=await harness({stored:original});
  await h.app.submitPending();
  assert.equal(h.app.getPending()?.requestId,'original-request');
  assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);
  assert.deepEqual(JSON.parse(h.values.get('bugu.editor.pending')),original);
  assert.equal(h.elements.get('retry-operation').hidden,true);
});
test('legacy pending without instance retains its body but cannot POST',async()=>{
  const original=pending(undefined);const h=await harness({stored:original});await h.app.submitPending();
  assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);
  assert.equal(h.app.getPending().body.requestId,'original-request');
});
test('failed recovery discovery cannot create a never-sent phantom pending request',async()=>{
  const h=await harness({unavailable:true});await h.app.startOperation('open','/api/sessions',{projectId:'p'});
  assert.equal(h.app.getPending(),null);assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);
  assert.equal(h.values.has('bugu.editor.pending'),false);
});
test('unknown publication warning returns from server with browser storage disabled',async()=>{
  const h=await harness({storageDisabled:true});
  assert.equal(h.elements.get('recovery-panel').hidden,false);
  const texts=element=>[element.textContent||'',...element.children.flatMap(child=>texts(child))];
  assert.ok(texts(h.elements.get('recovery-panel')).join(' ').includes('发布结果未知'));
  assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);
});

test('disk recovery renders only an explicit restore action and no automatic POST',async()=>{
  const h=await harness({diskRecovery:{status:'available',issues:[],candidates:[{id:'old-candidate',name:'Old Draft',revision:4,dirty:true,blocked:false}]}});
  assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);
  const button=h.elements.get('recovery-panel').children.find(e=>e.textContent?.startsWith('从上次服务恢复'));
  assert.ok(button);assert.equal(button.disabled,false);await button.events.get('click')();
  const posts=h.requests.filter(r=>r.options.method==='POST');assert.equal(posts.length,1);assert.equal(posts[0].url,'/api/recovery/restore');assert.equal(JSON.parse(posts[0].options.body).candidateId,'old-candidate');
});
test('unresolved prior custody remains visible and blocks even a forced restore callback',async()=>{
  const h=await harness({diskRecovery:{status:'blocked',issues:[{code:'prior_operation_unresolved',operationId:'old-operation'}],candidates:[{id:'old-candidate',name:'Old Draft',revision:4,dirty:true,blocked:true}]}});
  const button=h.elements.get('recovery-panel').children.find(e=>e.textContent?.startsWith('从上次服务恢复'));assert.equal(button.disabled,true);await button.events.get('click')();assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);
});
const selectionSession = (overrides = {}) => ({
  id: 'session', revision: 1, actionCount: 0, generation: 0, locked: false, saved: false,
  validation: { status: 'not_run' },
  draft: { dirty: false, document_revision: 1, base_project_sha256: 'a'.repeat(64), scenes: [
    { id: 'segment-a', name: 'A', layers: [{ id: 'layer-a', sound_id: 'sound-a', sound_name: 'Sound A', gain_db: -10 }] },
    { id: 'segment-b', name: 'B', layers: [{ id: 'layer-b', sound_id: 'sound-b', sound_name: 'Sound B', gain_db: -20 }] },
  ] }, ...overrides,
});
test('track exchange sends authored segment bindings and repeated clicks cannot resubmit pending work', async () => {
  const h = await harness();
  h.app.configureSelection(selectionSession(), ['layer-a', 'layer-b']);
  assert.equal(h.elements.get('exchange').disabled, false);
  assert.equal(h.elements.get('swap').disabled, false);
  await h.elements.get('exchange').events.get('click')();
  await h.elements.get('exchange').events.get('click')();
  const posts = h.requests.filter(r => r.options.method === 'POST');
  assert.equal(posts.length, 1);
  assert.deepEqual(JSON.parse(posts[0].options.body).action, { type: 'exchange', layerAId: 'layer-a', layerBId: 'layer-b', expectedSegmentAId: 'segment-a', expectedSegmentBId: 'segment-b' });
});
test('exchange is disabled for incomplete, same-scene, locked and exhausted selections', async () => {
  const h = await harness();
  const same = selectionSession(); same.draft.scenes[1].id = 'segment-a';
  for (const [session, ids] of [[selectionSession(), []], [selectionSession(), ['layer-a']], [same, ['layer-a', 'layer-b']], [selectionSession({ locked: true }), ['layer-a', 'layer-b']], [selectionSession({ actionCount: 15 }), ['layer-a', 'layer-b']], [selectionSession({ generation: 8 }), ['layer-a', 'layer-b']]]) {
    h.app.configureSelection(session, ids);
    assert.equal(h.elements.get('exchange').disabled, true);
    await h.elements.get('exchange').events.get('click')();
  }
  assert.equal(h.requests.filter(r => r.options.method === 'POST').length, 0);
});

function variableSession(overrides={}) {
  const s=selectionSession(overrides);s.draft.schema='bugu.sme.web-draft/v2';
  s.draft.scenes[0].layers.push({id:'layer-c',sound_id:'sound-c',sound_name:'C',gain_db:0});
  s.draft.available_sounds=[{id:'available',name:'Available',path:'media/available.wav'}];return s;
}
const settle=()=>new Promise(resolve=>setTimeout(resolve,0));
test('V2 remove sends membership and source preconditions once without changing local draft',async()=>{
  const h=await harness();const s=variableSession();h.app.configureSelection(s,['layer-a']);
  const button=h.elements.get('remove-track');assert.equal(button.hidden,false);assert.equal(button.disabled,false);
  button.events.get('click')();button.events.get('click')();await settle();
  const posts=h.requests.filter(r=>r.options.method==='POST');assert.equal(posts.length,1);
  assert.deepEqual(JSON.parse(posts[0].options.body).action,{type:'remove-track',layerId:'layer-a',expectedSegmentId:'segment-a',expectedSoundId:'sound-a'});
  assert.equal(s.draft.scenes[0].layers.length,2);
});
test('remove is unavailable for V1, final track, multiple selection, locked and exhausted work',async()=>{
  for(const [s,ids] of [[selectionSession(),['layer-a']],[variableSession(),['layer-b']],[variableSession(),['layer-a','layer-b']],[variableSession({locked:true}),['layer-a']],[variableSession({actionCount:15}),['layer-a']],[variableSession({generation:8}),['layer-a']]]){
    const h=await harness();h.app.configureSelection(s,ids);assert.equal(h.elements.get('remove-track').disabled,true);h.elements.get('remove-track').events.get('click')();await settle();assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);
  }
});
test('V2 add sends explicit fresh ID and current layer count once, retaining library until native result',async()=>{
  const h=await harness();const s=variableSession();h.app.configureSelection(s,[]);
  h.elements.get('add-track-scene').value='segment-a';h.elements.get('add-track-sound').value='available';h.elements.get('add-track-id').value='新音轨';
  const submit=h.elements.get('add-track-form').events.get('submit');submit({preventDefault(){}});submit({preventDefault(){}});await settle();
  const posts=h.requests.filter(r=>r.options.method==='POST');assert.equal(posts.length,1);
  const body=JSON.parse(posts[0].options.body);assert.equal(body.expectedRevision,1);assert.deepEqual(body.action,{type:'add-track',segmentId:'segment-a',layerId:'新音轨',soundId:'available',expectedLayerCount:2});
  assert.equal(s.draft.scenes[0].layers.length,2);assert.equal(s.draft.available_sounds.length,1);
});
test('add rejects duplicate or invalid IDs and unavailable sound without local changes',async()=>{
  const h=await harness();const s=variableSession();h.app.configureSelection(s,[]);h.elements.get('add-track-scene').value='segment-a';h.elements.get('add-track-sound').value='available';
  for(const id of ['layer-a','','é'.repeat(128),'bad\n']){h.elements.get('add-track-id').value=id;h.elements.get('add-track-form').events.get('submit')({preventDefault(){}});}
  h.elements.get('add-track-id').value='new';h.elements.get('add-track-sound').value='not-available';h.elements.get('add-track-form').events.get('submit')({preventDefault(){}});await settle();
  assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);
});
test('V2 add controls disable for full scenes, no sources, busy, action and generation limits',async()=>{
  for(const kind of ['full','empty','locked','actions','generation','v1']){
    const h=await harness();const s=variableSession();
    if(kind==='full')for(const scene of s.draft.scenes)while(scene.layers.length<4)scene.layers.push({id:`extra-${scene.id}-${scene.layers.length}`});
    if(kind==='empty')s.draft.available_sounds=[];
    if(kind==='locked')s.locked=true;if(kind==='actions')s.actionCount=15;if(kind==='generation')s.generation=8;if(kind==='v1')s.draft.schema='bugu.sme.web-draft/v1';
    h.app.configureSelection(s,[]);assert.equal(h.elements.get('add-track').disabled,true);
    h.elements.get('add-track-form').events.get('submit')({preventDefault(){}});await settle();assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);
  }
});
test('revision changes clear add-track input and rebind sources before submission',async()=>{
  const h=await harness();h.app.configureSelection(variableSession(),[]);h.elements.get('add-track-id').value='stale-id';
  h.app.configureSelection(variableSession({revision:2}),[]);assert.equal(h.elements.get('add-track-id').value,'');
});

const expiredSession='aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
test('explicit missing old-session GET retires only a stale browser pointer and offers manual disk restore',async()=>{
 for(const code of ['not_found']){
  const h=await harness({savedSessionId:expiredSession,sessionError:{status:404,code,message:'Unknown session.'},warnings:[],diskRecovery:{status:'available',issues:[],candidates:[{id:expiredSession,name:'Recoverable draft',revision:2,dirty:true,blocked:false}]}});
  assert.equal(h.values.has('bugu.editor.session'),false);assert.match(h.elements.get('notice-text').textContent,/不在当前服务中/);assert.match(h.elements.get('notice-text').textContent,/恢复区域/);assert.doesNotMatch(h.elements.get('notice-text').textContent,/丢失|已删除/);assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);
  assert.ok(h.elements.get('recovery-panel').children.some(e=>e.textContent?.startsWith('从上次服务恢复')));
 }
});
test('missing old session without catalog suggests explicit recovery, never claims disk data is gone',async()=>{const h=await harness({savedSessionId:expiredSession,sessionError:{status:404,code:'not_found',message:'Unknown session.'},warnings:[]});assert.equal(h.values.has('bugu.editor.session'),false);assert.match(h.elements.get('notice-text').textContent,/原工作目录显式恢复/);assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);});
test('network errors, denial, server failure, invalid response and unrelated 404 retain old-session reference',async()=>{
 for(const opts of [{sessionFailure:'network'},{sessionFailure:'invalid-json'},...[[401,'unauthorized'],[403,'forbidden'],[500,'not_found'],[404,'unknown_endpoint'],[404,'unknown_session'],[404,'not_found'],[409,'custody_unknown']].map(([status,code])=>({sessionError:{status,code,message:code==='not_found'&&status===404?'Unknown endpoint.':'Unknown session.'}})),{savedSessionId:'not-a-session-route',sessionError:{status:404,code:'not_found',message:'Unknown session.'}}]){
  const id=opts.savedSessionId||expiredSession,h=await harness({savedSessionId:id,warnings:[],...opts});assert.equal(h.values.get('bugu.editor.session'),id);assert.match(h.elements.get('notice-text').textContent,/已保留本页引用/);assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);
 }
});
test('missing-session lookup cannot clear a reference during unresolved recovery or active custody',async()=>{
 for(const opts of [{unavailable:true},{warnings:[{operationId:'op',kind:'save-as',reasons:['custody_unknown']}]},{warnings:[{operationId:'op',kind:'save-as',reasons:['receipt_unconfirmed']}]},{warnings:[{operationId:'op',kind:'save-as',reasons:['publication_unknown']}]},{warnings:[{operationId:'op',kind:'save-as',reasons:['publication_retained']}]},{diskRecovery:{status:'blocked',issues:[{code:'prior_operation_unresolved'}],candidates:[]}},{active:{id:'active-op',kind:'command',phase:'preview'}},{retainedSessions:[{id:expiredSession,projectName:'Contradictory live record',revision:2,dirty:true,locked:false}]}]){
  const h=await harness({savedSessionId:expiredSession,sessionError:{status:404,code:'not_found',message:'Unknown session.'},warnings:[],...opts});assert.equal(h.values.get('bugu.editor.session'),expiredSession);assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);assert.equal(h.elements.get('recovery-panel').hidden,false);
 }
});
test('missing old session never deletes or resubmits an unconfirmed cross-instance pending body',async()=>{
 const original=pending('old-launch'),h=await harness({savedSessionId:expiredSession,sessionError:{status:404,code:'not_found',message:'Unknown session.'},warnings:[],stored:original});assert.equal(h.values.get('bugu.editor.session'),expiredSession);assert.deepEqual(JSON.parse(h.values.get('bugu.editor.pending')),original);assert.equal(h.app.getPending().requestId,original.requestId);assert.equal(h.elements.get('retry-operation').hidden,true);await h.app.submitPending();assert.equal(h.requests.filter(r=>r.options.method==='POST').length,0);assert.match(h.elements.get('notice-text').textContent,/不能安全重发/);
});
