import {constantTempoFacts} from '../constant_tempo.ts';
// Production module tests with synthetic native-reader output, not native-validation evidence.
import test from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import {writeFileSync} from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {readMediaCatalog,supportsMediaCatalog} from '../media_catalog.ts';
import {sha256} from '../safety.ts';
const hash=c=>c.repeat(64);
async function fixture(t, mode='none') {
  const root=await fs.mkdtemp(path.join(os.tmpdir(),'media-catalog-'));
  t.after(()=>fs.rm(root,{recursive:true,force:true}));
  await fs.mkdir(path.join(root,'media'));
  const sources=[];
  for(let i=0;i<16;i++){const bytes=Buffer.from(`retained source ${i}`);const row={sound:`sound-${i}`,path:`media/${i}.wav`,bytes:bytes.length,sha256:sha256(bytes)};sources.push(row);await fs.writeFile(path.join(root,row.path),bytes);}
  const authority={schema:'bugu.sme.graph-project/v3',scope:'test',project_sha256:hash('a'),origin_source_sha256:hash('b'),policy_sha256:hash('c'),journal_sha256:hash('d'),saved_revision:3,generation:1,sources,retained_files:[],retained_directories:['media']};
  const draft={schema:'bugu.sme.web-draft/v3',base_project_sha256:hash('a'),policy_sha256:hash('c'),saved_revision:3,states:[{id:'state',name:'State',segment_id:'segment',layers:[{id:'layer',name:'Layer',sound_id:'sound-0',path:'media/0.wav',gain_db:-3}]}],layer_membership_edit:{available_sound_ids:sources.slice(1).map(s=>s.sound)}};
  const ledger={schema:'bugu.sme.media-source-ledger/v1',license_scope:'user_declarations_not_independently_verified',sources:sources.map((s,i)=>({...s,declaration:mode==='declared'&&i===15?'user_declared':'existing_baseline',...(mode==='declared'&&i===15?{original_filename:'original.wav',license:'User says CC0'}:{})}))};
  async function writeAuthority(){const bytes=Buffer.from(JSON.stringify(authority));await fs.writeFile(path.join(root,'source-provenance-v3.json'),bytes);draft.authority_sha256=sha256(bytes);}
  async function writeLedger(){const bytes=Buffer.from(JSON.stringify(ledger));await fs.writeFile(path.join(root,'media-source-ledger.json'),bytes);authority.retained_files=[{path:'media-source-ledger.json',bytes:bytes.length,sha256:sha256(bytes)}];await writeAuthority();}
  if(mode!=='none')await writeLedger();else await writeAuthority();
  return {root,draft,authority,ledger,writeAuthority,writeLedger,read:check=>readMediaCatalog(root,draft,check)};
}
test('all sixteen sources include fifteen unassigned; absent/current baseline/user declaration remain distinct',async t=>{
  for(const mode of ['none','baseline','declared']){const f=await fixture(t,mode),before=JSON.stringify(f.draft),result=await f.read();assert.equal(result.sources.length,16);assert.equal(result.sources.filter(s=>!s.assignments.length).length,15);assert.deepEqual(result.sources[0].assignments,[{stateId:'state',stateName:'State',segmentId:'segment',layerId:'layer',layerName:'Layer',gainDb:-3}]);assert.equal(result.sources[15].declaration,mode==='none'?'not_recorded':mode==='declared'?'user_declared':'existing_baseline');assert.equal(result.ledgerSha256===null,mode==='none');assert.equal(result.sources[15].license,mode==='declared'?'User says CC0':undefined);assert.equal(JSON.stringify(f.draft),before);}
});
test('authority hash and native project/policy/revision identity are mandatory',async t=>{
  for(const key of ['authority_sha256','base_project_sha256','policy_sha256','saved_revision']){const f=await fixture(t);f.draft[key]=key==='saved_revision'?99:hash('f');await assert.rejects(f.read(),e=>e.code==='media_catalog_changed');}
});
test('each retained file including unassigned files is hash-checked',async t=>{
  const f=await fixture(t);for(let i=0;i<16;i++){const file=path.join(f.root,`media/${i}.wav`),original=await fs.readFile(file);await fs.writeFile(file,Buffer.alloc(original.length,65));await assert.rejects(f.read(),e=>e.code==='media_catalog_changed');await fs.writeFile(file,original);}
});
test('authority rejects extra fields, invalid hashes, duplicate inventory, count and assignment mismatches',async t=>{
  const mutations=[f=>f.authority.extra=true,f=>f.authority.sources[0].extra=true,f=>f.authority.sources[0].sha256='invalid',f=>f.authority.sources[1]={...f.authority.sources[0]},f=>f.authority.sources.pop(),f=>f.draft.states[0].layers[0].sound_id='unknown',f=>f.draft.states[0].layers[0].path='media/1.wav',f=>f.draft.layer_membership_edit.available_sound_ids.pop()];
  for(const mutate of mutations){const f=await fixture(t);mutate(f);await f.writeAuthority();await assert.rejects(f.read(),undefined,mutate.toString());}
});
test('unsafe paths and symlink media, ancestor, authority and ledger are rejected',async t=>{
  for(const bad of ['../outside.wav','/tmp/a.wav','media//0.wav','media/./0.wav','media/../0.wav','C:/a.wav','media\\0.wav','media/\u0000.wav']){const f=await fixture(t);f.authority.sources[0].path=bad;await f.writeAuthority();await assert.rejects(f.read());}
  for(const target of ['media/15.wav','media','source-provenance-v3.json','media-source-ledger.json']){const f=await fixture(t,'baseline'),file=path.join(f.root,target),moved=file+'.original';await fs.rename(file,moved);await fs.symlink(moved,file);await assert.rejects(f.read(),e=>e.code==='unsafe_path');}
});
test('malformed or stale current ledger fails closed rather than becoming not_recorded',async t=>{
  for(const content of ['{','{"schema":1,"schema":2}',JSON.stringify({schema:'bogus'}),'x'.repeat(32769)]){const f=await fixture(t,'baseline');await fs.writeFile(path.join(f.root,'media-source-ledger.json'),content);await assert.rejects(f.read());}
  for(const mutate of [f=>f.ledger.sources[15].sha256=hash('f'),f=>f.ledger.sources[15].extra=true,f=>f.ledger.sources[15].license='invented',f=>f.ledger.sources.pop()]){const f=await fixture(t,'baseline');mutate(f);await f.writeLedger();await assert.rejects(f.read());}
  const missing=await fixture(t,'baseline');await fs.unlink(path.join(missing.root,'media-source-ledger.json'));await assert.rejects(missing.read());
  const unbound=await fixture(t,'baseline');unbound.authority.retained_files=[];await unbound.writeAuthority();await assert.rejects(unbound.read());
  const stale=await fixture(t,'declared');stale.ledger.sources[15].license='changed';await fs.writeFile(path.join(stale.root,'media-source-ledger.json'),JSON.stringify(stale.ledger));await assert.rejects(stale.read());
});
test('unsupported drafts and cooperative cancellation never return a partial catalog',async t=>{
  for(const mutate of [f=>f.draft.schema='bugu.sme.web-draft/v1',f=>f.draft.schema='bugu.sme.web-draft/v2',f=>f.draft.stinger_overlay={},f=>f.draft.fixed_sidechain={}]){const f=await fixture(t);mutate(f);await assert.rejects(f.read(),e=>e.code==='media_catalog_unsupported');}
  for(const stop of [1,2,3,17,33,34]){const f=await fixture(t);let calls=0;const abort=new DOMException('cancelled','AbortError');await assert.rejects(f.read(()=>{if(++calls===stop)throw abort;}),e=>e===abort);assert.equal(calls,stop);}
});

test('source changed after request starts is rejected rather than returning cached facts',async t=>{
  const f=await fixture(t);let calls=0;await assert.rejects(f.read(()=>{if(++calls===2)writeFileSync(path.join(f.root,'media/15.wav'),'changed during catalog request');}),e=>e.code==='media_catalog_changed');
});
test('ordinary exit-Cue metadata does not prevent the read-only source inventory',async t=>{
  const f=await fixture(t);f.draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1'};assert.equal((await f.read()).sources.length,16);
});

function combo(draft,bpm=128){Object.assign(draft,{constant_tempo:constantTempoFacts(bpm),constant_tempo_stinger_edit:{schema:'bugu.sme.constant-tempo-stinger-edit/v1'},stinger_overlay:{definition:'independently native-validated overlay',runtime_qualified:false,requires_explicit_overlay_bundle:true}});}
test('versioned narrow and arrangement Stinger read only sixteen music sources across all admitted tempos and ledger modes',async t=>{
 for(const bpm of [120,125,128,144,150])for(const arrangement of [false,true])for(const ledger of ['none','baseline','declared']){
  const f=await fixture(t,ledger);combo(f.draft,bpm);if(arrangement)f.draft.constant_tempo_stinger_arrangement={schema:'bugu.sme.constant-tempo-stinger-arrangement/v1'};
  const overlay=Buffer.from('independent overlay fixture');await fs.writeFile(path.join(f.root,'stinger.wav'),overlay);f.authority.retained_files.push({path:'stinger.wav',bytes:overlay.length,sha256:sha256(overlay)});await f.writeAuthority();
  const before=JSON.stringify(f.draft),result=await f.read();assert.equal(result.sources.length,16);assert.ok(result.sources.every(s=>s.relativePath!=='stinger.wav'));assert.equal(JSON.stringify(f.draft),before);assert.equal(result.sources[15].declaration,ledger==='none'?'not_recorded':ledger==='declared'?'user_declared':'existing_baseline');
 }
});
test('versioned read-only gate rejects forged/missing capabilities and mixed profiles',async t=>{
 const mutations=[d=>delete d.constant_tempo_stinger_edit,d=>d.constant_tempo_stinger_edit=null,d=>d.constant_tempo_stinger_edit={schema:'bugu.sme.constant-tempo-stinger-edit/v2'},d=>d.constant_tempo_stinger_edit.extra=true,d=>delete d.constant_tempo,d=>d.constant_tempo.loop_frames++,d=>d.cue_timing={},d=>d.fixed_sidechain={},d=>d.stinger_overlay=null,d=>delete d.stinger_overlay];
 for(const mutate of mutations){const f=await fixture(t);combo(f.draft);mutate(f.draft);assert.equal(supportsMediaCatalog(f.draft),false);await assert.rejects(f.read(),e=>e.code==='media_catalog_unsupported');}
});
test('Stinger does not relax the sixteen-source authority, ledger, available pool or current hashes',async t=>{
 const mutations=[async f=>{f.authority.sources.push({sound:'overlay',path:'stinger.wav',bytes:1,sha256:hash('a')});await f.writeAuthority();},async f=>{f.ledger.sources.push({...f.ledger.sources[0],sound:'overlay'});await f.writeLedger();},async f=>{f.draft.layer_membership_edit.available_sound_ids.push('overlay');},async f=>{await fs.writeFile(path.join(f.root,'media/15.wav'),'tamper');}];
 for(const mutate of mutations){const f=await fixture(t,'declared');combo(f.draft);await mutate(f);await assert.rejects(f.read());}
});
