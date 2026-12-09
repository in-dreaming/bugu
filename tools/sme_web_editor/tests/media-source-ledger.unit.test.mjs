import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import {mkdtemp,mkdir,writeFile,readFile,symlink,rename} from 'node:fs/promises';
import os from 'node:os';
import {createHash} from 'node:crypto';
import {MEDIA_LEDGER_NAME,parseCurrentMediaLedger,validateCurrentMediaLedger,validateMediaLedgerInventory} from '../media_source_ledger.ts';
import {packagePortableProject,storedZip} from '../portable_export.ts';
import {parsePortableProject,extractPortableProject} from '../portable_import.ts';
import {sha256,scanTree} from '../safety.ts';
const json=x=>Buffer.from(JSON.stringify(x)),h='a'.repeat(64);
async function fixture(withLedger=true,cue=false){
 const base=await mkdtemp(path.join(os.tmpdir(),'media-ledger-')),root=path.join(base,'project');await mkdir(root);await mkdir(path.join(root,'audio'));await mkdir(path.join(root,'.sme-v3-history'));
 const policy={schema:'bugu.sme.scene-author/v3',profile:cue?'bounded-directed-cue-exit/v1':'bounded-directed-scene/v1',generator:cue?'bugu.sme.graph-cue-preview/v1':'bugu.sme.graph-preview/v1',default_route:'lowest-edge-id/v1'};
 const files={'project.toml':Buffer.from('synthetic source, native verification is a separate gate'),'author-spec.json':json(policy),'.sme-v3-history/origin.toml':Buffer.from('origin')};
 const sources=Array.from({length:16},(_,i)=>{const p=`audio/sound-${i}.wav`,b=Buffer.from('synthetic media '+i);files[p]=b;return {sound:'sound_'+i,path:p,bytes:b.length,sha256:sha256(b)};});
 const ledger={schema:'bugu.sme.media-source-ledger/v1',license_scope:'user_declarations_not_independently_verified',sources:sources.map((s,i)=>({...s,declaration:i?'existing_baseline':'user_declared',...(!i?{original_filename:'钢琴.wav',license:'User declares permission'}:{})}))};
 files['.sme-v3-history/journal.json']=json({schema:'bugu.sme.graph-project-history/v3',origin_source_sha256:sha256(files['.sme-v3-history/origin.toml']),policy_sha256:sha256(files['author-spec.json']),generations:[]});
 if(withLedger)files[MEDIA_LEDGER_NAME]=json(ledger);
 const authority={schema:'bugu.sme.graph-project/v3',scope:'content_binding_and_complete_replay_not_signed_ancestry',project_sha256:sha256(files['project.toml']),origin_source_sha256:sha256(files['.sme-v3-history/origin.toml']),policy_sha256:sha256(files['author-spec.json']),journal_sha256:sha256(files['.sme-v3-history/journal.json']),saved_revision:1,generation:0,sources,retained_files:[],retained_directories:['audio']};
 const draft={schema:'bugu.sme.web-draft/v3',draft_sha256:authority.project_sha256,base_project_sha256:authority.project_sha256,policy_sha256:authority.policy_sha256,saved_revision:1,document_revision:1,generation:0,dirty:false,source_dirty:false,history_dirty:false,route:{state_ids:['one'],edge_ids:[]},script_sha256:h,provenance_sha256:h,route_binding_sha256:h};
 async function flush(){authority.project_sha256=sha256(files['project.toml']);draft.draft_sha256=draft.base_project_sha256=authority.project_sha256;authority.retained_files=Object.entries(files).filter(([p])=>p.startsWith('audio/')||p===MEDIA_LEDGER_NAME).sort(([a],[b])=>a<b?-1:1).map(([p,b])=>({path:p,bytes:b.length,sha256:sha256(b)}));files['source-provenance-v3.json']=json(authority);draft.authority_sha256=sha256(files['source-provenance-v3.json']);for(const [p,b] of Object.entries(files))await writeFile(path.join(root,p),b);}
 await flush();const wav=Buffer.from('RIFF1234WAVEpreview'),wavPath=path.join(base,'preview.wav');await writeFile(wavPath,wav);
 const artifact={id:'preview',bytes:wav.length,sha256:sha256(wav),routeAudition:{schema:'bugu.sme.route-audition/v1',mode:'default',stateIds:['one'],edgeIds:[],scriptSha256:h,provenanceSha256:h,routeBindingSha256:h,sourceSha256:draft.draft_sha256,policySha256:draft.policy_sha256,planSha256:h,stopAtFrame:128}};
 const tools={projectV3:{sha256:h},runtimeV3:{sha256:h}};
 async function pack(){return packagePortableProject({root,seal:(await scanTree(root,20*1024*1024)).hash,draft,revision:1,artifact,wavPath,output:path.join(base,'out.zip'),tools});}
 return {base,root,files,ledger,authority,draft,flush,pack,tools};
}
test('old no-ledger and ordinary/Cue ledger ZIP round trips retain exact declarations and old tool pins',async()=>{
 for(const [ledger,cue] of [[false,false],[true,false],[true,true]]){const f=await fixture(ledger,cue);await validateCurrentMediaLedger(f.root,f.draft);const result=await f.pack(),parsed=parsePortableProject(await readFile(path.join(f.base,'out.zip')),f.tools),out=path.join(f.base,'restored');await extractPortableProject(parsed,out);await validateCurrentMediaLedger(out,f.draft);assert.equal(result.manifest.schema,'bugu.sme.portable-project/v1');assert.deepEqual(result.manifest.tools,f.tools);if(ledger){assert.ok(result.manifest.inventory.some(e=>e.path==='project/'+MEDIA_LEDGER_NAME));assert.deepEqual(await readFile(path.join(out,MEDIA_LEDGER_NAME)),f.files[MEDIA_LEDGER_NAME]);}}
});
test('strict ledger rejects shape, extra/missing/duplicate targets, stale hashes and invalid declarations',async()=>{
 const f=await fixture();const mutations=[x=>x.extra=1,x=>x.sources.pop(),x=>x.sources.push(x.sources[0]),x=>x.sources[1]=x.sources[0],x=>x.sources[0].sound='wrong',x=>x.sources[0].path='../outside',x=>x.sources[0].path=x.sources[1].path,x=>x.sources[0].bytes++,x=>x.sources[0].sha256='0'.repeat(64),x=>x.sources[0].extra=1,x=>delete x.sources[0].license,x=>x.sources[1].license='invented',x=>x.sources[1].original_filename=null,x=>x.sources[0].original_filename='a/b.wav',x=>x.sources[0].original_filename='..',x=>x.sources[0].license='a\nb',x=>x.sources[0].license='é'.repeat(513),x=>x.sources[0].original_filename='é'.repeat(128),x=>x.sources[0].license='\ud800',x=>x.license_scope='verified'];
 for(const mutate of mutations){const l=structuredClone(f.ledger);mutate(l);f.files[MEDIA_LEDGER_NAME]=json(l);await f.flush();await assert.rejects(validateCurrentMediaLedger(f.root,f.draft));await assert.rejects(f.pack());}
});
test('duplicate JSON keys, invalid UTF8, budget and escaped aliases fail',()=>{for(const b of [Buffer.from('{"schema":1,"\\u0073chema":2}'),Buffer.from([0xff]),Buffer.alloc(32769),Buffer.from('{"sources":[],"sources":[]}')])assert.throws(()=>parseCurrentMediaLedger(b));});
test('authority anchoring, missing ledger, actual bytes, and safe filesystem node types are mandatory',async()=>{
 const f=await fixture();await assert.rejects(validateCurrentMediaLedger(f.root,{...f.draft,authority_sha256:'0'.repeat(64)}));
 await rename(path.join(f.root,MEDIA_LEDGER_NAME),path.join(f.root,'saved-ledger'));await assert.rejects(validateCurrentMediaLedger(f.root));await symlink(path.join(f.root,'saved-ledger'),path.join(f.root,MEDIA_LEDGER_NAME));await assert.rejects(validateCurrentMediaLedger(f.root));
 const g=await fixture();await writeFile(path.join(g.root,g.ledger.sources[0].path),'tampered');await assert.rejects(validateCurrentMediaLedger(g.root));
 const k=await fixture();await rename(path.join(k.root,MEDIA_LEDGER_NAME),path.join(k.root,'saved-ledger'));await mkdir(path.join(k.root,MEDIA_LEDGER_NAME));await assert.rejects(validateCurrentMediaLedger(k.root));
 const a=structuredClone(g.authority);a.retained_files=a.retained_files.filter(x=>x.path!==MEDIA_LEDGER_NAME);assert.throws(()=>validateMediaLedgerInventory(g.files[MEDIA_LEDGER_NAME],a,p=>g.files[p]));
});
test('arrangement edits and dirty preview do not bind ledger to obsolete project source hashes',async()=>{
 const f=await fixture();f.files['project.toml']=Buffer.from('updated graph without any media change');await f.flush();await validateCurrentMediaLedger(f.root,f.draft);await validateCurrentMediaLedger(f.root,{...f.draft,dirty:true,draft_sha256:'0'.repeat(64)});
 const swapped={...f.ledger,sources:[...f.ledger.sources].reverse()};f.files[MEDIA_LEDGER_NAME]=json(swapped);await f.flush();await validateCurrentMediaLedger(f.root,f.draft);
});
test('ZIP semantic ledger corruption fails even after all archive and authority hashes are refreshed',async()=>{
 const f=await fixture();await f.pack();const p=parsePortableProject(await readFile(path.join(f.base,'out.zip')),f.tools);
 // Rebuild from filesystem with valid new authority but semantically stale ledger,
 // then replace only the serialized entry. All outer bindings are recomputed.
 const entries=p.entries.filter(e=>e.path!=='manifest.json'),ledger=structuredClone(f.ledger);ledger.sources[0].license='bad\nlicense';const b=json(ledger);entries.find(e=>e.path==='project/'+MEDIA_LEDGER_NAME).data=b;
 const authority=structuredClone(f.authority);const retained=authority.retained_files.find(e=>e.path===MEDIA_LEDGER_NAME);retained.bytes=b.length;retained.sha256=sha256(b);const a=json(authority);entries.find(e=>e.path==='project/source-provenance-v3.json').data=a;
 const manifest=structuredClone(p.manifest);manifest.project.authoritySha256=sha256(a);const digest=createHash('sha256');for(const e of entries.filter(e=>e.path.startsWith('project/')).sort((a,b)=>a.path<b.path?-1:1)){digest.update(JSON.stringify([e.path.slice(8),e.directory?'directory':'file'])+'\n');if(!e.directory)digest.update(sha256(e.data));}manifest.project.treeSha256=digest.digest('hex');manifest.inventory=entries.map(e=>({path:e.path,kind:e.directory?'directory':'file',bytes:e.data.length,sha256:sha256(e.data)}));
 assert.throws(()=>parsePortableProject(storedZip([...entries,{path:'manifest.json',data:json(manifest)}]),f.tools),e=>e.code==='invalid_media_ledger');
});
