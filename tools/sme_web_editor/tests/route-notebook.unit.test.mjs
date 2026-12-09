// Production notebook codec. No browser, filesystem upload or native invocation.
import test from 'node:test';
import assert from 'node:assert/strict';
import {readRouteNotebook,writeRouteNotebook,mergeRouteNotebook,ROUTE_NOTEBOOK_BYTES} from '../web/route_audition.ts';
import {constantTempoFacts} from '../constant_tempo.ts';
const draft=()=>({schema:'bugu.sme.web-draft/v3',draft_sha256:'a'.repeat(64),policy_sha256:'b'.repeat(64),initial_state:'a',states:['a','b','c'].map(id=>({id,segment_id:'seg-'+id,layers:[]})),edges:[{id:'ab',from:'a',to:'b'},{id:'ba',from:'b',to:'a'},{id:'ac',from:'a',to:'c'},{id:'bc',from:'b',to:'c'}]});
const routes=()=>[{name:'零跳',stateIds:['a'],edgeIds:[]},{name:'Cycle',stateIds:['a','b','a','b','a','b','a','b','a'],edgeIds:['ab','ba','ab','ba','ab','ba','ab','ba']},{name:'Direct',stateIds:['a','c'],edgeIds:['ac']}];
const cue=()=>({schema:'bugu.sme.exit-cue-timing/v1',sample_rate:48000,ppq:960,bpm:120,frames_per_tick:25,min_tick:2880,max_tick:4608,states:['a','b','c'].map(id=>({state:id,segment:'seg-'+id,cue:'cue-'+id,tick:3840,frame:96000}))});
const value=(d=draft())=>JSON.parse(writeRouteNotebook(d,routes()));

test('round trips ordinary, Cue and all supported tempo profiles including zero/eight repeated hops',()=>{
 for(const profile of ['ordinary','cue',120,125,128,144,150]){
  const d=draft();if(profile==='cue')d.cue_timing=cue();else if(typeof profile==='number')d.constant_tempo=constantTempoFacts(profile);
  const before=JSON.stringify(d),text=writeRouteNotebook(d,routes()),parsed=readRouteNotebook(text,d);
  assert.deepEqual(parsed.routes,routes());assert.equal(parsed.originSourceSha256,d.draft_sha256);assert.equal(JSON.stringify(d),before);assert.ok(Buffer.byteLength(text)<ROUTE_NOTEBOOK_BYTES);
  parsed.routes[0].name='changed';assert.deepEqual(readRouteNotebook(text,d).routes,routes());
 }
});

test('stable compatibility accepts new owners/revisions/source/media/gain/layout/Cue ticks and reordered JSON keys',()=>{
 const d={...draft(),cue_timing:cue()},v=value(d),next=structuredClone(d);
 Object.assign(next,{id:'new',saved_revision:8,generation:9,authority_sha256:'d'.repeat(64),base_project_sha256:'e'.repeat(64),draft_sha256:'f'.repeat(64),author_layout:{positions:[]}});
 next.states[0].layers=[{id:'new',gain_db:-22,sound_id:'different'}];next.states[0].name='renamed';next.cue_timing.states[0].tick=2880;next.cue_timing.states[0].frame=72000;
 v.graph=Object.fromEntries(Object.entries(v.graph).reverse());assert.deepEqual(readRouteNotebook(JSON.stringify(v),next).routes,routes());assert.notEqual(v.originSourceSha256,next.draft_sha256);
});

for(const [label,change] of Object.entries({policy:d=>d.policy_sha256='c'.repeat(64),initial:d=>d.initial_state='b',state:d=>d.states[0].id='other',segment:d=>d.states[0].segment_id='other',stateOrder:d=>d.states.reverse(),edgeOrder:d=>d.edges.reverse(),edgeId:d=>d.edges[0].id='other',offRouteEdge:d=>d.edges[3].to='a',edgeRemoved:d=>d.edges.pop(),tempo:d=>d.constant_tempo=constantTempoFacts(128),cue:d=>d.cue_timing=cue(),overlay:d=>d.stinger_overlay={},sidechain:d=>d.fixed_sidechain={}}))test('reject incompatible '+label,()=>{const d=draft(),text=writeRouteNotebook(d,routes());change(d);assert.throws(()=>readRouteNotebook(text,d));});

test('Cue identity and constant tempo changes cannot silently retime imported routes',()=>{
 for(const change of [d=>d.cue_timing.states[0].cue='other',d=>d.cue_timing.states[0].segment='other',d=>d.cue_timing.max_tick++,d=>delete d.cue_timing]){
  const d={...draft(),cue_timing:cue()},text=writeRouteNotebook(d,routes());change(d);assert.throws(()=>readRouteNotebook(text,d));
 }
 for(const bpm of [120,125,128,144,150]){const d={...draft(),constant_tempo:constantTempoFacts(bpm)},text=writeRouteNotebook(d,routes());d.constant_tempo=constantTempoFacts(bpm===128?150:128);assert.throws(()=>readRouteNotebook(text,d));}
});

for(const [label,change] of Object.entries({version:v=>v.schema='v2',extra:v=>v.path='/private',missing:v=>delete v.graph,hash:v=>v.originSourceSha256='invalid',graphExtra:v=>v.graph.extra=true,graphNested:v=>v.graph.states[0].path='secret',graphType:v=>v.graph.states={},empty:v=>v.routes=[],tooMany:v=>v.routes=Array(5).fill(v.routes[0]),nameType:v=>v.routes[0].name=3,emptyName:v=>v.routes[0].name='',trim:v=>v.routes[0].name=' x ',longName:v=>v.routes[0].name='x'.repeat(49),control:v=>v.routes[0].name='a\n',surrogate:v=>v.routes[0].name='\ud800',duplicateName:v=>v.routes[1].name=v.routes[0].name,duplicatePath:v=>v.routes[1]={...v.routes[0],name:'Other'},routeExtra:v=>v.routes[0].url='https://example.com',stateType:v=>v.routes[0].stateIds=[{}],edgeType:v=>v.routes[0].edgeIds={},wrongInitial:v=>v.routes[0].stateIds=['b'],missingHop:v=>v.routes[2].stateIds=['a','c','b'],wrongEdge:v=>v.routes[2].edgeIds=['ab'],tooLong:v=>v.routes[1].stateIds.push('b'),emptyPath:v=>v.routes[0].stateIds=[]}))test('strict notebook rejects '+label,()=>{const v=value();change(v);assert.throws(()=>readRouteNotebook(JSON.stringify(v),draft()));});

test('reject malformed/oversize/deep/pollution JSON without changing prototypes',()=>{
 for(const text of ['', '[', 'null', '[]', '{}', ' '.repeat(ROUTE_NOTEBOOK_BYTES+1), '"'+'界'.repeat(12000)+'"'])assert.throws(()=>readRouteNotebook(text,draft()));
 const text=writeRouteNotebook(draft(),routes());for(const key of ['__proto__','constructor','prototype']){
  assert.throws(()=>readRouteNotebook(text.replace('{','{"'+key+'":{"polluted":true},'),draft()));
  assert.throws(()=>readRouteNotebook(text.replace('"graph": {','"graph": {"'+key+'":{"polluted":true},'),draft()));
 }
 const v=value();v.graph.states[0].id=JSON.parse('['.repeat(4000)+'0'+']'.repeat(4000));assert.throws(()=>readRouteNotebook(JSON.stringify(v),draft()));assert.equal({}.polluted,undefined);
 assert.throws(()=>writeRouteNotebook(draft(),[]));
});

test('append merge is atomic, bounded, detached and idempotent only for exact duplicates',()=>{
 const current=routes().slice(0,1),incoming=routes(),before=JSON.stringify(current),merged=mergeRouteNotebook(current,incoming);assert.deepEqual(merged,routes());assert.equal(JSON.stringify(current),before);merged[0].stateIds.push('x');assert.deepEqual(current,routes().slice(0,1));
 assert.deepEqual(mergeRouteNotebook(incoming,incoming),incoming);
 for(const conflicting of [{...routes()[2],name:current[0].name},{...current[0],name:'Different'},{...current[0],edgeIds:['forged']}]){assert.throws(()=>mergeRouteNotebook(current,[routes()[2],conflicting]));assert.equal(JSON.stringify(current),before);}
 const full=[...routes(),{name:'Via b',stateIds:['a','b','c'],edgeIds:['ab','bc']}];assert.throws(()=>mergeRouteNotebook(full,[{name:'Extra',stateIds:['a','b'],edgeIds:['ab']}]));assert.equal(full.length,4);
});

test('notebook allowlist excludes project paths, media paths, tokens, source bytes and audio receipts',()=>{
 const d=draft();Object.assign(d,{token:'secret',path:'/private',source:'contents',artifact:{url:'https://private'}});d.states[0].layers=[{path:'/private/media.wav',license:'private'}];
 const text=writeRouteNotebook(d,routes());assert.doesNotMatch(text,/secret|private|contents|artifact|license|layers/);
 const malicious=routes();malicious[0].name='<img src=x onerror=alert(1)>';assert.equal(readRouteNotebook(writeRouteNotebook(d,malicious),d).routes[0].name,malicious[0].name);
});
