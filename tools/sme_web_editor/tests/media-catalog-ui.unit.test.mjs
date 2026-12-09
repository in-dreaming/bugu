// Lightweight DOM-state evidence only: no layout, browser, audio or native executable.
import test from 'node:test';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {constantTempoFacts} from '../constant_tempo.ts';
import {mountMediaCatalog,validateMediaCatalog} from '../web/media_catalog.ts';
const hash=c=>c.repeat(64);
function session(){return {id:'session / Ω',projectId:'project',revision:2,locked:false,operationId:null,draft:{schema:'bugu.sme.web-draft/v3',draft_sha256:hash('a'),plan_sha256:hash('b'),base_project_sha256:hash('c'),authority_sha256:hash('d'),states:[{id:'state',name:'<img src=x onerror=alert(1)>',segment_id:'segment',layers:[{id:'layer',name:'Layer',sound_id:'sound-0',path:'media/0.wav',gain_db:-3}]}],layer_membership_edit:{available_sound_ids:Array.from({length:15},(_,i)=>`sound-${i+1}`)}}};}
function catalog(s=session(),ledger=true){return {schema:'bugu.sme.media-catalog/v1',projectId:s.projectId,sessionId:s.id,revision:s.revision,draftSha256:s.draft.draft_sha256,planSha256:s.draft.plan_sha256,baseProjectSha256:s.draft.base_project_sha256,authoritySha256:s.draft.authority_sha256,ledgerSha256:ledger?hash('e'):null,licenseScope:'user_declarations_not_independently_verified',sources:Array.from({length:16},(_,i)=>({soundId:`sound-${i}`,relativePath:`media/${i}.wav`,fileBytes:100,fileSha256:hash('f'),assignments:i?[]:[{stateId:'state',stateName:s.draft.states[0].name,segmentId:'segment',layerId:'layer',layerName:'Layer',gainDb:-3}],declaration:!ledger?'not_recorded':i===15?'user_declared':'existing_baseline',...(ledger&&i===15?{originalFilename:'sample.wav',license:'<script>alert(1)</script>'}:{})}))};}
class Element {
  constructor(tag,doc){this.tagName=tag;this.ownerDocument=doc;this.children=[];this.parentNode=null;this.events=new Map();this.attributes=new Map();this.dataset={};this.className='';this.textContent='';this.value='';this.hidden=false;this.disabled=false;}
  append(...nodes){for(const n of nodes){n.parentNode=this;this.children.push(n);}}
  replaceChildren(...nodes){this.children.forEach(n=>n.parentNode=null);this.children=[];this.append(...nodes);}
  remove(){if(this.parentNode)this.parentNode.children=this.parentNode.children.filter(n=>n!==this);this.parentNode=null;}
  addEventListener(type,fn){this.events.set(type,[...(this.events.get(type)||[]),fn]);}
  setAttribute(k,v){this.attributes.set(k,v);}
  removeAttribute(k){this.attributes.delete(k);if(k==='src')this.src='';}
  pause(){this.paused=true;this.pauseCount=(this.pauseCount||0)+1;}
  load(){this.loadCount=(this.loadCount||0)+1;}
  play(){this.playCount=(this.playCount||0)+1;this.paused=false;return this.playResult||Promise.resolve();}
  set innerHTML(_){throw Error('HTML injection sink used');}
}
const flatten=n=>[n,...n.children.flatMap(flatten)];
const content=n=>flatten(n).map(n=>n.textContent).join(' ');
const emit=(n,type)=>{for(const fn of n.events.get(type)||[])fn({});};
const settle=()=>new Promise(r=>setImmediate(r));
const deferred=()=>{let resolve;const promise=new Promise(r=>resolve=r);return {promise,resolve};};
function harness(options={}){
  const doc={createElement:tag=>new Element(tag,doc)},container=new Element('main',doc),requests=[];
  const model={session:session(),disabled:false,token:'test-token',...options};
  const injected=model.fetch;model.fetch=async(url,opts)=>{requests.push({url,opts});return injected?injected(url,opts):Response.json(catalog(model.session));};
  const handle=mountMediaCatalog(container,model),root=container.children[0];
  const action=name=>flatten(root).find(n=>n.dataset.mediaCatalogAction===name),filter=flatten(root).find(n=>n.tagName==='select'),list=flatten(root).find(n=>n.className==='media-catalog-list'),status=flatten(root).find(n=>n.attributes.get('role')==='status');
  return {model,handle,root,container,requests,action,filter,list,status,async load(){emit(action('load'),'click');await settle();},update(){handle.update({...model});},change(value){filter.value=value;emit(filter,'change');}};
}
test('validator returns independent plain data for all sixteen sources, baseline, declarations and no ledger',()=>{
  for(const ledger of [true,false]){const s=session(),v=catalog(s,ledger),result=validateMediaCatalog(v,s);assert.deepEqual(result,v);assert.notEqual(result,v);assert.notEqual(result.sources,v.sources);assert.notEqual(result.sources[0].assignments,v.sources[0].assignments);v.sources[0].assignments[0].gainDb=99;assert.equal(result.sources[0].assignments[0].gainDb,-3);}
});
test('validator rejects identity/hash/unknown fields, declaration inconsistencies and stale assignments',()=>{
  const mutations=[...['projectId','sessionId','revision','draftSha256','planSha256','baseProjectSha256','authoritySha256','schema','licenseScope'].map(k=>v=>v[k]='wrong'),v=>v.extra=true,v=>v.ledgerSha256='bad',v=>v.sources.pop(),v=>v.sources[0].extra=true,v=>v.sources[0].fileSha256=hash('F'),v=>v.sources[0].fileBytes=0,v=>v.sources[0].fileBytes=20*1024*1024+1,v=>v.sources[1].soundId='sound-0',v=>v.sources[1].relativePath='media/0.wav',v=>v.sources[0].assignments=[],v=>v.sources[0].assignments[0].gainDb=9,v=>v.sources[0].assignments[0].extra=true,v=>v.sources[0].declaration='not_recorded',v=>v.ledgerSha256=null,v=>v.sources[15].originalFilename='../x',v=>v.sources[15].license='',v=>v.sources[15].soundId='unknown',v=>v.sources[0].relativePath='media/other.wav'];
  for(const mutate of mutations){const v=catalog();mutate(v);assert.throws(()=>validateMediaCatalog(v,session()),/无效/,mutate.toString());}
  for(const p of ['/tmp/a','../a','a/./b','a/../b','a//b','a\\b','C:/a','a/\u0000']){const v=catalog();v.sources[15].relativePath=p;assert.throws(()=>validateMediaCatalog(v,session()));}
});
test('explicit load uses exact bound POST; filter is local, plain text only and session remains unchanged',async()=>{
  const h=harness(),before=JSON.stringify(h.model.session);assert.equal(h.requests.length,0);await h.load();assert.equal(h.list.children.length,16);assert.equal(h.requests.length,1);
  const {url,opts}=h.requests[0];assert.equal(url,'/api/sessions/session%20%2F%20%CE%A9/media-catalog');assert.equal(opts.method,'POST');assert.equal(opts.credentials,'omit');assert.equal(opts.cache,'no-store');assert.deepEqual(opts.headers,{'Content-Type':'application/json','X-Bugu-Token':'test-token'});assert.deepEqual(JSON.parse(opts.body),{expectedRevision:2,expectedSourceSha256:hash('a'),expectedPlanSha256:hash('b')});
  assert.match(content(h.list),/<script>alert\(1\)<\/script>/);assert.equal(flatten(h.root).some(n=>['script','img'].includes(n.tagName)),false);assert.match(h.status.textContent,/16.*15.*1/);
  h.change('unused');assert.equal(h.list.children.length,15);h.change('declared');assert.equal(h.list.children.length,1);assert.equal(h.list.children[0].dataset.soundId,'sound-15');h.change('all');assert.equal(h.list.children.length,16);assert.equal(h.requests.length,1);assert.equal(JSON.stringify(h.model.session),before);
});
const identityChanges=[m=>m.session.id='other',m=>m.session.projectId='other',m=>m.session.revision++,m=>m.session.draft.draft_sha256=hash('e'),m=>m.session.draft.plan_sha256=hash('e'),m=>m.session.draft.base_project_sha256=hash('e'),m=>m.session.draft.authority_sha256=hash('e'),m=>m.token='replacement',m=>m.disabled=true,m=>m.session.locked=true,m=>m.session.operationId='operation'];
test('every identity change clears accepted data and aborts/discards late fetch responses',async()=>{
  for(const mutate of identityChanges){const loaded=harness();await loaded.load();mutate(loaded.model);loaded.update();assert.equal(loaded.list.children.length,0);assert.equal(loaded.filter.value,'all');
    const pending=deferred(),s=session(),h=harness({fetch:()=>pending.promise});emit(h.action('load'),'click');mutate(h.model);h.update();assert.equal(h.requests[0].opts.signal.aborted,true);pending.resolve(Response.json(catalog(s)));await settle();assert.equal(h.list.children.length,0,mutate.toString());}
});
test('double-click coalesces; cancel allows reload and old response cannot replace the new catalog',async()=>{
  const pending=deferred();let count=0;const h=harness({fetch:()=>++count===1?pending.promise:Promise.resolve(Response.json(catalog()))});emit(h.action('load'),'click');emit(h.action('load'),'click');assert.equal(count,1);assert.equal(h.action('load').disabled,true);emit(h.action('cancel'),'click');assert.equal(h.requests[0].opts.signal.aborted,true);await h.load();assert.equal(count,2);assert.equal(h.list.children.length,16);pending.resolve(Response.json({invalid:true}));await settle();assert.equal(h.list.children.length,16);
});
test('late stream completion after cancel, identity update or destroy stays invisible',async()=>{
  for(const action of ['cancel','identity','destroy']){let stream;const h=harness({fetch:async()=>new Response(new ReadableStream({start(c){stream=c;}}),{headers:{'Content-Type':'application/json'}})});await h.load();if(action==='cancel')emit(h.action('cancel'),'click');else if(action==='identity'){h.model.session.revision++;h.update();}else h.handle.destroy();stream.enqueue(new TextEncoder().encode(JSON.stringify(catalog())));stream.close();await settle();assert.equal(h.list.children.length,0);assert.equal(h.requests[0].opts.signal.aborted,true);if(action==='destroy'){h.handle.update(h.model);emit(h.action('load'),'click');assert.equal(h.container.children.length,0);assert.equal(h.requests.length,1);}}
});
test('disabled, locked, operation, missing token/session, V1/V2, Stinger and fixed sidechain do not fetch',async()=>{
  const variants=[{disabled:true},{token:''},{session:null},...[s=>s.locked=true,s=>s.operationId='busy',s=>s.draft.schema='bugu.sme.web-draft/v1',s=>s.draft.schema='bugu.sme.web-draft/v2',s=>s.draft.stinger_overlay={},s=>s.draft.fixed_sidechain={}].map(fn=>{const s=session();fn(s);return {session:s};})];
  for(const options of variants){const h=harness(options);await h.load();assert.equal(h.requests.length,0);assert.equal(h.action('load').disabled,true);}
});
test('256 KiB cap applies to declared size and streamed bytes; bad JSON, MIME, UTF-8 and HTTP fail closed',async()=>{
  const cases=[()=>new Response('x',{headers:{'Content-Type':'application/json','Content-Length':'262145'}}),()=>new Response('x',{headers:{'Content-Type':'application/json','Content-Length':'invalid'}}),()=>new Response(' '.repeat(262145),{headers:{'Content-Type':'application/json'}}),()=>new Response('{}',{headers:{'Content-Type':'text/html'}}),()=>new Response('{',{headers:{'Content-Type':'application/json'}}),()=>new Response(Uint8Array.of(255),{headers:{'Content-Type':'application/json'}}),()=>Response.json(catalog(),{status:409}),()=>new Response(null,{headers:{'Content-Type':'application/json'}})];
  for(const response of cases){const h=harness({fetch:async()=>response()});await h.load();assert.equal(h.list.children.length,0);assert.equal(h.action('load').disabled,false);assert.equal(h.action('cancel').hidden,true);assert.ok(h.status.textContent);}
  const raw=JSON.stringify(catalog()),exact=raw+' '.repeat(262144-Buffer.byteLength(raw));const h=harness({fetch:async()=>new Response(exact,{headers:{'Content-Type':'application/json','Content-Length':'262144'}})});await h.load();assert.equal(h.list.children.length,16);
});

// Source playback tests use an inert audio stub. They qualify lifecycle, never audible output.
const wav=new Uint8Array(100).fill(7),wavSha=createHash('sha256').update(wav).digest('hex');
function sourceResponse(bytes=wav,headers={}){return new Response(bytes,{headers:{'Content-Type':'audio/wav','Content-Length':String(wav.length),'X-Bugu-Source-Sha256':wavSha,...headers}});}
function auditionHarness(options={}){
  const c=catalog(options.session||session());for(const row of c.sources){row.fileBytes=wav.length;row.fileSha256=wavSha;}
  const h=harness({canAudition:true,...options,fetch:async(url,opts)=>url.endsWith('/media-catalog')?Response.json(c):options.sourceFetch?options.sourceFetch(url,opts):sourceResponse()});
  h.audio=()=>flatten(h.root).find(n=>n.tagName==='audio');
  h.source=async(i=0,{pending=false}={})=>{
    emit(flatten(h.list.children[i]).find(n=>n.dataset.mediaCatalogAction==='load-source'),'click');
    // WebCrypto completes on a real worker. A fixed number of immediates may
    // finish before that worker runs under load; wait for a real UI outcome.
    // Deliberately hung fetch/stream cases opt out and own their fake timeout.
    if(pending){await settle();return;}
    const deadline=performance.now()+3000;
    while(!h.audio()&&!h.action('stop-source').disabled&&performance.now()<deadline)await settle();
    assert.ok(h.audio()||h.action('stop-source').disabled,'Source loading did not reach audio or an error outcome within 3 seconds');
  };
  return h;
}
test('source audition requires capability and explicit load, audio readiness, then separate explicit play',async()=>{
  const ordinary=harness();await ordinary.load();assert.equal(ordinary.action('load-source'),undefined);
  let before=0;const h=auditionHarness({onBeforePlayback:()=>before++});await h.load();assert.equal(h.audio(),undefined);h.change('unused');await h.source();
  const request=h.requests[1];assert.match(request.url,/source-audition$/);assert.equal(request.opts.credentials,'omit');assert.equal(request.opts.cache,'no-store');assert.deepEqual(JSON.parse(request.opts.body),{expectedRevision:2,expectedSourceSha256:hash('a'),expectedPlanSha256:hash('b'),soundId:'sound-1',expectedFileSha256:wavSha});
  const audio=h.audio();assert.ok(audio);assert.equal(audio.playCount,undefined);assert.equal(h.action('play-source').disabled,true);emit(h.action('play-source'),'click');assert.equal(before,0);
  emit(audio,'canplay');assert.equal(h.action('play-source').disabled,false);assert.equal(audio.playCount,undefined);emit(h.action('play-source'),'click');emit(h.action('play-source'),'click');await settle();assert.equal(audio.playCount,1);assert.equal(before,1);
  emit(audio,'ended');emit(h.action('play-source'),'click');await settle();assert.equal(audio.playCount,2);emit(h.action('stop-source'),'click');assert.equal(audio.paused,true);assert.equal(audio.src,'');assert.equal(h.audio(),undefined);assert.equal(h.list.children.length,15);
});
test('source harness waits for actual WebCrypto completion beyond thirty event-loop turns',async()=>{
  const subtle=crypto.subtle,original=subtle.digest,descriptor=Object.getOwnPropertyDescriptor(subtle,'digest');
  let turns=0;const h=auditionHarness();
  try{
    subtle.digest=async function(...args){for(let i=0;i<100;i++){await settle();turns++;}return Reflect.apply(original,this,args);};
    await h.load();await h.source();assert.equal(turns,100);assert.ok(h.audio());assert.equal(h.action('play-source').disabled,true);
  }finally{
    h.handle.destroy();if(descriptor)Object.defineProperty(subtle,'digest',descriptor);else delete subtle.digest;
  }
});
test('source MIME, required hash header, length, actual hash and exact streamed size reject before audio creation',async()=>{
  const cases=[()=>sourceResponse(wav,{'Content-Encoding':'gzip'}),()=>sourceResponse(wav,{'Transfer-Encoding':'chunked'}),()=>sourceResponse(wav,{'Content-Type':'text/html'}),()=>sourceResponse(wav,{'X-Bugu-Source-Sha256':hash('f')}),()=>sourceResponse(wav,{'Content-Length':'invalid'}),()=>sourceResponse(wav,{'Content-Length':'1048577'}),()=>sourceResponse(new Uint8Array(100)),()=>sourceResponse(wav.slice(1)),()=>sourceResponse(new Uint8Array(101)),()=>new Response(wav,{headers:{'Content-Type':'audio/wav','X-Bugu-Source-Sha256':wavSha}}),()=>new Response(wav,{status:409,headers:{'Content-Type':'audio/wav','Content-Length':'100','X-Bugu-Source-Sha256':wavSha}})];
  for(const sourceFetch of cases){const h=auditionHarness({sourceFetch});await h.load();await h.source();assert.equal(h.audio(),undefined);assert.equal(h.action('play-source').disabled,true);assert.equal(h.action('stop-source').disabled,true);assert.equal(h.list.children.length,16);h.handle.destroy();}
});
test('source lifecycle releases URL and pauses on switching, stop, identity changes, capability loss, reload and destroy',async()=>{
  const original=URL.revokeObjectURL,revoked=[];URL.revokeObjectURL=url=>{revoked.push(url);original(url);};
  try{for(const action of ['switch','stop','reload','destroy',...identityChanges,'capability']){
    const h=auditionHarness();await h.load();await h.source();const audio=h.audio(),url=audio.src;emit(audio,'canplay');emit(h.action('play-source'),'click');await settle();
    if(action==='switch')await h.source(1);else if(action==='stop')h.handle.stopPlayback();else if(action==='reload')await h.load();else if(action==='destroy')h.handle.destroy();else if(action==='capability'){h.model.canAudition=false;h.update();}else{action(h.model);h.update();}
    assert.equal(audio.paused,true);assert.equal(audio.src,'');assert.ok(revoked.includes(url));assert.equal(h.action('play-source')?.disabled??true,true);h.handle.destroy();
  }}finally{URL.revokeObjectURL=original;}
});
test('cancel and repeated source selection abort pending fetch and discard late response without automatic playback',async()=>{
  const pending=deferred();let count=0;const h=auditionHarness({sourceFetch:()=>++count===1?pending.promise:sourceResponse()});await h.load();emit(h.action('load-source'),'click');const first=h.requests[1];emit(h.action('stop-source'),'click');assert.equal(first.opts.signal.aborted,true);await h.source(1);const audio=h.audio();pending.resolve(sourceResponse());await settle();assert.equal(h.audio(),audio);assert.equal(audio.playCount,undefined);h.handle.destroy();
  const p=deferred();count=0;const repeated=auditionHarness({sourceFetch:()=>++count===1?p.promise:sourceResponse()});await repeated.load();emit(repeated.action('load-source'),'click');await repeated.source();assert.equal(repeated.requests[1].opts.signal.aborted,true);p.resolve(sourceResponse());await settle();assert.equal(repeated.audio().playCount,undefined);repeated.handle.destroy();
});
test('source stream is canceled immediately on stop, and oversized chunks are rejected without audio',async()=>{
  let canceled=0;const h=auditionHarness({sourceFetch:()=>new Response(new ReadableStream({cancel(){canceled++;}}),{headers:{'Content-Type':'audio/wav','Content-Length':'100','X-Bugu-Source-Sha256':wavSha}})});await h.load();emit(h.action('load-source'),'click');await settle();h.handle.stopPlayback();await settle();assert.equal(canceled,1);assert.equal(h.audio(),undefined);
  let oversizeCanceled=0;const large=auditionHarness({sourceFetch:()=>new Response(new ReadableStream({start(c){c.enqueue(new Uint8Array(1048577));},cancel(){oversizeCanceled++;}}),{headers:{'Content-Type':'audio/wav','Content-Length':'100','X-Bugu-Source-Sha256':wavSha}})});await large.load();await large.source();assert.equal(oversizeCanceled,1);assert.equal(large.audio(),undefined);
});
test('play rejection, media failure and late play resolution cannot retain or revive old audio',async()=>{
  for(const action of ['reject','error','late']){const h=auditionHarness();await h.load();await h.source();const audio=h.audio();emit(audio,'canplay');
    if(action==='reject'){audio.playResult=Promise.reject(new Error('not allowed'));emit(h.action('play-source'),'click');await settle();}
    else if(action==='error')emit(audio,'error');
    else {const pending=deferred();audio.playResult=pending.promise;emit(h.action('play-source'),'click');h.handle.stopPlayback();pending.resolve();await settle();emit(audio,'canplay');}
    assert.equal(h.audio(),undefined);assert.equal(h.action('play-source').disabled,true);assert.equal(audio.paused,true);
  }
});

test('playback coordination callback is synchronous and may invalidate the source before playback',async()=>{
  let h;h=auditionHarness({onBeforePlayback:()=>h.handle.stopPlayback()});await h.load();await h.source();const audio=h.audio();emit(audio,'canplay');emit(h.action('play-source'),'click');assert.equal(audio.playCount,undefined);assert.equal(h.audio(),undefined);
});

test('30-second source timeout covers hung fetch, stream and decode readiness; ready and release clear timer',async(t)=>{
  t.mock.timers.enable({apis:['setTimeout']});
  for(const phase of ['fetch','stream','decode','ready','released']){
    const pending=deferred();let canceled=0;
    const h=auditionHarness({sourceFetch:()=>phase==='fetch'?pending.promise:phase==='stream'?new Response(new ReadableStream({cancel(){canceled++;}}),{headers:{'Content-Type':'audio/wav','Content-Length':'100','X-Bugu-Source-Sha256':wavSha}}):sourceResponse(wav,{'Content-Encoding':'identity'})});
    await h.load();await h.source(0,{pending:phase==='fetch'||phase==='stream'});const audio=h.audio(),signal=h.requests[1].opts.signal;
    if(phase==='ready')emit(audio,'canplay');
    if(phase==='released')h.handle.stopPlayback();
    t.mock.timers.tick(29_999);if(!['released'].includes(phase))assert.equal(signal.aborted,false);
    t.mock.timers.tick(1);await settle();
    if(phase==='ready'){assert.equal(signal.aborted,false);assert.equal(h.audio(),audio);assert.equal(h.action('play-source').disabled,false);assert.doesNotMatch(content(h.root),/超过 30 秒/);}
    else {assert.equal(signal.aborted,true);assert.equal(h.audio(),undefined);assert.equal(h.action('play-source').disabled,true);if(phase==='released')assert.doesNotMatch(content(h.root),/超过 30 秒/);else assert.match(content(h.root),/超过 30 秒/);}
    if(phase==='stream')assert.equal(canceled,1);
    if(phase==='fetch'){pending.resolve(sourceResponse());await settle();assert.equal(h.audio(),undefined);}
    h.handle.destroy();
  }
});

function stingerSession(){const s=session();Object.assign(s.draft,{constant_tempo:constantTempoFacts(128),constant_tempo_stinger_edit:{schema:'bugu.sme.constant-tempo-stinger-edit/v1'},stinger_overlay:{definition:'123456789abcdef0:next_bar',runtime_qualified:false,requires_explicit_overlay_bundle:true}});return s;}
test('versioned narrow Stinger profile browses sixteen music sources only with independent read capability',async()=>{
  const s=stingerSession(),before=JSON.stringify(s);
  assert.deepEqual(validateMediaCatalog(catalog(s),s).sources.length,16);
  const denied=harness({session:s,canAudition:true});await denied.load();assert.equal(denied.requests.length,0);
  const h=harness({session:s,canStingerCatalog:true});await h.load();assert.equal(h.list.children.length,16);
  assert.match(content(h.root),/Stinger 附件独立/);h.change('assigned');assert.equal(h.list.children.length,1);h.change('unused');assert.equal(h.list.children.length,15);
  assert.equal(h.action('load-source'),undefined);assert.equal(JSON.stringify(s),before);assert.equal(s.draft.constant_tempo_stinger_arrangement,undefined);
});
test('malformed or unversioned Stinger cannot borrow ordinary or read-only capabilities',async()=>{
 const mutations=[s=>delete s.draft.constant_tempo_stinger_edit,s=>s.draft.constant_tempo_stinger_edit.schema='future',s=>s.draft.constant_tempo_stinger_edit.extra=true,s=>s.draft.constant_tempo.loop_frames++,s=>s.draft.cue_timing={},s=>s.draft.fixed_sidechain={},s=>delete s.draft.stinger_overlay,s=>{s.draft.stinger_overlay=null;delete s.draft.constant_tempo_stinger_edit;}];
 for(const change of mutations){const s=stingerSession();change(s);const h=harness({session:s,canStingerCatalog:true,canStingerAudition:true,canAudition:true});await h.load();assert.equal(h.requests.length,0);assert.throws(()=>validateMediaCatalog(catalog(s),s));}
 const s=stingerSession(),v=catalog(s);v.sources.push({...v.sources[0],soundId:'stinger'});assert.throws(()=>validateMediaCatalog(v,s));
});
test('Stinger sources require independent audition permission and explicit ready then play, including unused music',async()=>{
 const denied=auditionHarness({session:stingerSession(),canStingerCatalog:true});await denied.load();assert.equal(denied.action('load-source'),undefined);
 const h=auditionHarness({session:stingerSession(),canStingerCatalog:true,canStingerAudition:true,canAudition:false});await h.load();
 h.change('unused');await h.source();const a=h.audio();assert.ok(a);assert.equal(a.playCount,undefined);emit(a,'canplay');assert.equal(a.playCount,undefined);emit(h.action('play-source'),'click');await settle();assert.equal(a.playCount,1);
 h.change('assigned');await h.source();assert.equal(a.paused,true);assert.equal(a.src,'');assert.equal(h.audio().playCount,undefined);h.handle.destroy();
});
test('Stinger edits undo redo save reopen and capability loss invalidate loaded or pending source authority',async()=>{
 const changes=[
  m=>{m.session.revision++;m.session.draft.states[0].layers[0].gain_db=-6;},
  m=>{m.session.revision++;m.session.draft.plan_sha256=hash('1');},
  m=>{m.session.revision++;m.session.draft.plan_sha256=hash('2');},
  m=>{m.session.revision++;m.session.draft.base_project_sha256=hash('3');m.session.draft.authority_sha256=hash('4');},
  m=>{m.session.id='reopened';m.session.projectId='saved-copy';},
  m=>m.canStingerCatalog=false,m=>m.canStingerAudition=false,
  m=>delete m.session.draft.constant_tempo_stinger_edit,
  m=>m.session.draft.constant_tempo.loop_frames++,
 ];
 for(const change of changes){
  const h=auditionHarness({session:stingerSession(),canStingerCatalog:true,canStingerAudition:true});await h.load();await h.source();const a=h.audio();emit(a,'canplay');emit(h.action('play-source'),'click');await settle();
  change(h.model);h.update();assert.equal(a.paused,true);assert.equal(a.src,'');assert.equal(h.audio(),undefined);assert.equal(h.list.children.length,0);emit(a,'canplay');assert.equal(h.action('play-source').disabled,true);
  const pending=deferred(),p=auditionHarness({session:stingerSession(),canStingerCatalog:true,canStingerAudition:true,sourceFetch:()=>pending.promise});await p.load();await p.source(0,{pending:true});change(p.model);p.update();assert.equal(p.requests[1].opts.signal.aborted,true);pending.resolve(sourceResponse());await settle();assert.equal(p.audio(),undefined);
 }
});
test('Stinger navigation destroy cancels source and cannot auto-play late audio',async()=>{
 const h=auditionHarness({session:stingerSession(),canStingerCatalog:true,canStingerAudition:true});await h.load();await h.source();const a=h.audio();h.handle.destroy();emit(a,'canplay');emit(a,'ended');assert.equal(a.paused,true);assert.equal(a.src,'');assert.equal(a.playCount,undefined);assert.equal(h.container.children.length,0);
});
test('Stinger track remove restore and saved-copy reopen refresh assignments without mutating or playing',async()=>{
 const s=stingerSession(),h=harness({session:s,canStingerCatalog:true,fetch:async()=>{
  const c=catalog(h.model.session);c.sources[0].assignments=h.model.session.draft.states[0].layers.map(l=>({stateId:'state',stateName:s.draft.states[0].name,segmentId:'segment',layerId:l.id,layerName:l.name,gainDb:l.gain_db}));
  return Response.json(c);
 }});
 await h.load();h.change('assigned');assert.equal(h.list.children.length,1);
 const layer={...s.draft.states[0].layers[0]};
 for(const [layers,unused] of [[[],16],[[layer],15],[[],16],[[layer],15]]){
  s.revision++;s.draft.states[0].layers=layers;s.draft.layer_membership_edit.available_sound_ids=Array.from({length:16},(_,i)=>'sound-'+i).filter(id=>!layers.some(l=>l.sound_id===id));h.update();
  assert.equal(h.list.children.length,0);await h.load();h.change('unused');assert.equal(h.list.children.length,unused);
 }
 h.model.session={...s,id:'saved-reopened',projectId:'saved-copy',revision:1,draft:{...s.draft,authority_sha256:hash('9')}};
 h.update();assert.equal(h.list.children.length,0);await h.load();h.change('assigned');assert.equal(h.list.children.length,1);
 assert.equal(h.requests.every(r=>r.url.endsWith('/media-catalog')),true);assert.equal(flatten(h.root).some(n=>n.tagName==='audio'),false);h.handle.destroy();
});
