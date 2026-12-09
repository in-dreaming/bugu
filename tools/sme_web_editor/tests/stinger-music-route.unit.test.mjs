/** Execute unchanged production route fragments with synthetic session/IO.
 * Custody/admission regression only; not native or audible playback evidence. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {stripTypeScriptTypes} from 'node:module';
import {EventEmitter} from 'node:events';
import {supportsMediaCatalog} from '../media_catalog.ts';
import {constantTempoFacts} from '../constant_tempo.ts';
import {assert as apiAssert,fields,positive,hashString} from '../safety.ts';
const source=await readFile(new URL('../server.ts',import.meta.url),'utf8');
const start=name=>`if((match=url.match(/^\\/api\\/sessions\\/([a-f0-9-]{36})\\/${name}$/)))`;
function fragment(name,end){const a=source.indexOf(start(name)),b=source.indexOf(start(end),a+1);assert.ok(a>0&&b>a);return source.slice(a,b);}
const routes={catalog:fragment('media-catalog','waveform'),audio:fragment('source-audition','media-catalog')};
const id='11111111-1111-1111-1111-111111111111',hash='a'.repeat(64);
function fixture(kind,overrides={}){
 const fault={seal:0},events=[],draft={schema:'bugu.sme.web-draft/v3',constant_tempo:constantTempoFacts(128),constant_tempo_stinger_edit:{schema:'bugu.sme.constant-tempo-stinger-edit/v1'},stinger_overlay:{definition:'synthetic native-validated overlay'},draft_sha256:hash,plan_sha256:hash},project={},s={id,revision:1,project,draft},res=new EventEmitter();res.headersSent=false;res.destroyed=false;let flush;
 res.writeHead=()=>{events.push('headers');res.headersSent=true;};res.end=(bytes,done)=>{events.push('end');flush=done;};res.destroy=()=>{res.destroyed=true;res.emit('close');};
 const deps={url:`/api/sessions/${id}/${kind==='catalog'?'media-catalog':'source-audition'}`,value:{expectedRevision:1,expectedSourceSha256:hash,expectedPlanSha256:hash,...(kind==='audio'?{soundId:'music',expectedFileSha256:hash}:{})},fields,positive,hashString,authored:v=>v,getSession:()=>s,closing:false,gate:{active:false,poisoned:false},uploadReading:false,preparationDownloadReading:false,draftDownloadReading:false,assert:apiAssert,V3_DRAFT:draft.schema,supportsMediaCatalog,AbortController,WAVEFORM_LIMITS:{timeoutMs:5000},setTimeout,clearTimeout,res,sessions:new Map([[id,s]]),unchanged:async()=>{events.push('seal');if(fault.seal===events.filter(e=>e==='seal').length)throw Error('source seal changed');},readMediaCatalog:async(root,d,check)=>{check();events.push('read');return {ledgerSha256:null,sources:[]};},readSourceAudition:async(root,d,sound,file,check)=>{check();events.push('read');return Buffer.from('synthetic music');},send:()=>events.push('send')};
 Object.assign(deps,overrides);
 const keys=Object.keys(deps),body=stripTypeScriptTypes(`function factory(){let waveformAbort=null; async function run(){let match;${routes[kind]}}; return {run,held:()=>waveformAbort!==null};}`)+';return factory();',owner=new Function(...keys,body)(...keys.map(k=>deps[k]));
 return {fault,deps,events,draft,s,res,owner,flush:()=>flush?.()};
}
for(const kind of ['catalog','audio']){
 test(`${kind}: versioned narrow read retains both source seals and releases custody`,async()=>{const f=fixture(kind),pending=f.owner.run();if(kind==='audio'){for(let i=0;i<20&&!f.events.includes('end');i++)await new Promise(r=>setImmediate(r));assert.equal(f.owner.held(),true);f.flush();}await pending;assert.deepEqual(f.events,kind==='catalog'?['seal','read','seal','send']:['seal','read','seal','headers','end']);assert.equal(f.owner.held(),false);});
 test(`${kind}: unsupported role, stale revision and upload admission reject before reading`,async()=>{
  for(const mutate of [f=>delete f.draft.constant_tempo_stinger_edit,f=>f.draft.cue_timing={},f=>f.s.revision++,f=>f.deps.value.expectedSourceSha256='b'.repeat(64),f=>f.deps.value.expectedPlanSha256='b'.repeat(64),f=>f.deps.gate.active=true]){const f=fixture(kind);mutate(f);await assert.rejects(f.owner.run());assert.deepEqual(f.events,[]);assert.equal(f.owner.held(),false);}
 });
 test(`${kind}: second seal failure or cancellation cannot send audio/catalog`,async()=>{
  // Inject errors through the captured mutable project/session during the real
  // request check, after entering its asynchronous first seal.
  const sealed=fixture(kind);sealed.fault.seal=2;await assert.rejects(sealed.owner.run(),/source seal changed/);assert.deepEqual(sealed.events,['seal','read','seal']);assert.equal(sealed.owner.held(),false);
  const f=fixture(kind),pending=f.owner.run();f.s.revision++;await assert.rejects(pending,e=>e.code==='stale_revision');assert.equal(f.events.includes('send')||f.events.includes('headers'),false);assert.equal(f.owner.held(),false);
  const g=fixture(kind),aborted=g.owner.run();g.res.emit('close');await assert.rejects(aborted,e=>e.code==='stale_revision');assert.equal(g.events.includes('send')||g.events.includes('headers'),false);assert.equal(g.owner.held(),false);
 });
}

for(const kind of ['catalog','audio'])test(`${kind}: upload/download/closing guards remain fail-closed`,async()=>{
 for(const field of ['closing','uploadReading','preparationDownloadReading','draftDownloadReading']){const f=fixture(kind,{[field]:true});await assert.rejects(f.owner.run(),e=>e.code==='operation_busy');assert.deepEqual(f.events,[]);}
});
test('audio response holds shared source-read ownership until flush or disconnect, rejecting a second read',async()=>{
 for(const disconnect of [false,true]){const f=fixture('audio'),pending=f.owner.run();for(let i=0;i<20&&!f.events.includes('end');i++)await new Promise(r=>setImmediate(r));assert.equal(f.owner.held(),true);await assert.rejects(f.owner.run(),e=>e.code==='source_read_busy');if(disconnect)f.res.emit('close');else f.flush();await pending;assert.equal(f.owner.held(),false);}
});
