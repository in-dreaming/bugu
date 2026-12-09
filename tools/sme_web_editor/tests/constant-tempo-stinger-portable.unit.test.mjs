import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import os from 'node:os';
import {mkdtemp,mkdir,writeFile,readFile,symlink,lstat} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {storedZip,EXPORT_LIMITS} from '../portable_export.ts';
import {parseConstantTempoStingerProject,extractConstantTempoStingerProject,IMPORT_LIMITS,inspectPortableProjectSchema} from '../constant_tempo_stinger_portable_import.ts';
import {sha256,scanTree} from '../safety.ts';
import {constantTempoFacts} from '../constant_tempo.ts';
import {parsePortableProject} from '../portable_import.ts';
import {packageConstantTempoStingerProject,assertConstantTempoStingerExportBinding} from '../constant_tempo_stinger_portable_export.ts';
import {validateConstantTempoStingerImportedDraft} from '../constant_tempo_stinger_portable_import.ts';
const tools={constantTempoStingerProjectV1:{sha256:'a'.repeat(64)},constantTempoStingerPublisherV1:{sha256:'b'.repeat(64)},constantTempoStingerRuntimeV1:{sha256:'c'.repeat(64)}};
function pcm(){const b=Buffer.alloc(48);b.write('RIFF');b.writeUInt32LE(40,4);b.write('WAVEfmt ',8);b.writeUInt32LE(16,16);b.writeUInt16LE(1,20);b.writeUInt16LE(1,22);b.writeUInt32LE(48000,24);b.writeUInt32LE(96000,28);b.writeUInt16LE(2,32);b.writeUInt16LE(16,34);b.write('data',36);b.writeUInt32LE(4,40);return b;}
function fixture(cue=false){
 const json=x=>Buffer.from(JSON.stringify(x)),empty=Buffer.alloc(0),files={
 'project.toml':Buffer.from('name="preserved"\n'),
 'author-spec.json':json({schema:'bugu.sme.scene-author/v3',profile:'bounded-directed-constant-tempo/v1',generator:'bugu.sme.graph-constant-tempo-preview/v1',default_route:'lowest-edge-id/v1',bpm:128}),
 '.sme-v3-history/origin.toml':Buffer.from('name="origin"\n'),
 'audio/unused.wav':pcm(),
 };
 files['.sme-v3-history/journal.json']=json({schema:'bugu.sme.graph-project-history/v3',origin_source_sha256:sha256(files['.sme-v3-history/origin.toml']),policy_sha256:sha256(files['author-spec.json']),generations:[]});
 files['source-provenance-v3.json']=json({schema:'bugu.sme.graph-project/v3',scope:'content_binding_and_complete_replay_not_signed_ancestry',project_sha256:sha256(files['project.toml']),origin_source_sha256:sha256(files['.sme-v3-history/origin.toml']),policy_sha256:sha256(files['author-spec.json']),journal_sha256:sha256(files['.sme-v3-history/journal.json']),saved_revision:1,generation:0,sources:[{sound:'unused',path:'audio/unused.wav',bytes:files['audio/unused.wav'].length,sha256:sha256(files['audio/unused.wav'])}],retained_files:[{path:'audio/unused.wav',bytes:files['audio/unused.wav'].length,sha256:sha256(files['audio/unused.wav'])}],retained_directories:['audio','markers']});
 const entries=[{path:'project',directory:true,data:empty},...['.sme-v3-history','audio','markers'].map(p=>({path:'project/'+p,directory:true,data:empty})),...Object.entries(files).map(([p,data])=>({path:'project/'+p,data}))];
 // Export emits sorted depth-first traversal, including explicit empty directories.
 entries.sort((a,b)=>a.path<b.path?-1:1);
 const digest=createHash('sha256');for(const e of entries.slice(1)){digest.update(JSON.stringify([e.path.slice(8),e.directory?'directory':'file'])+'\n');if(!e.directory)digest.update(sha256(e.data));}
 const wav=Buffer.from('RIFF1234WAVEretained preview');entries.push({path:'audio',directory:true,data:empty},{path:'audio/preview.wav',data:wav},{path:'README.txt',data:Buffer.from('Portable project')});
 const route={stateIds:['one'],edgeIds:[],scriptSha256:'c'.repeat(64),provenanceSha256:'d'.repeat(64),routeBindingSha256:'e'.repeat(64)};
 const project={root:'project/',sourceSha256:sha256(files['project.toml']),policySha256:sha256(files['author-spec.json']),authoritySha256:sha256(files['source-provenance-v3.json']),savedRevision:1,documentRevision:1,generation:0,treeSha256:digest.digest('hex')};
 const definition=JSON.stringify({schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:'0000000000000001',source_path:'audio/unused.wav',audio_sha256:sha256(files['audio/unused.wav']),frames:2,sync:'next_beat'});
 const manifest={schema:'bugu.sme.constant-tempo-stinger-portable-project/v1',constantTempo:constantTempoFacts(128),stingerOverlay:{definition,runtime_qualified:false,requires_explicit_overlay_bundle:true},authorCapability:{schema:'bugu.sme.constant-tempo-stinger-edit/v1'},project,sessionRevision:1,artifact:{constantTempoStinger:{schema:'bugu.sme.constant-tempo-stinger-artifact/v1',bpm:128},id:'preview',sha256:sha256(wav),bytes:wav.length,path:'audio/preview.wav',overlay:{eventId:'0000000000000001',sync:'next_beat',requestedFrame:256,effectiveFrame:22500,boundaryFrame:22502,drainedFrame:22784,acknowledged:true}},savedDefaultRoute:route,tools,inventoryScope:'all entries except manifest.json',inventory:[]};
 return {files,entries,manifest,zip(){manifest.inventory=entries.map(e=>({path:e.path,kind:e.directory?'directory':'file',bytes:e.data.length,sha256:sha256(e.data)}));return storedZip([...entries,{path:'manifest.json',data:json(manifest)}]);}};
}
test('explicit constant-tempo Stinger packages retain exact source/history/media without preview replay',async()=>{for(const cue of [false,true]){const f=fixture(cue),p=parseConstantTempoStingerProject(f.zip(),tools),base=await mkdtemp(path.join(os.tmpdir(),'portable-import-')),out=path.join(base,'fresh');await extractConstantTempoStingerProject(p,out);assert.equal((await scanTree(out,EXPORT_LIMITS.projectBytes)).hash,p.project.treeSha256);for(const [name,bytes] of Object.entries(f.files))assert.deepEqual(await readFile(path.join(out,name)),bytes);await assert.rejects(lstat(path.join(out,'audio/preview.wav')),{code:'ENOENT'});await assert.rejects(extractConstantTempoStingerProject(p,out),{code:'EEXIST'});}});
test('rejects truncation, trailing bytes, empty and oversized input',()=>{const z=fixture().zip();for(const b of [Buffer.alloc(0),z.subarray(0,21),z.subarray(0,-1),Buffer.concat([z,Buffer.from('extra')]),Buffer.alloc(EXPORT_LIMITS.zipBytes+1)])assert.throws(()=>parseConstantTempoStingerProject(b,tools));});
test('rejects all altered ZIP header fields, CRC, local offsets, attributes and payloads',()=>{const z=fixture().zip(),end=z.length-22,c=z.readUInt32LE(end+16);for(const offset of [0,4,6,8,10,12,14,18,22,26,28,31,c,c+4,c+6,c+8,c+10,c+12,c+14,c+16,c+20,c+24,c+28,c+30,c+32,c+34,c+36,c+38,c+42,end+4,end+6,end+8,end+10,end+12,end+16,end+20]){const b=Buffer.from(z);b[offset]^=1;assert.throws(()=>parseConstantTempoStingerProject(b,tools),`offset ${offset}`);}});
test('rejects unknown paths, missing parents, directory/file tricks and operational files',()=>{for(const e of [{path:'project/launch.json',data:Buffer.from('{}')},{path:'project/audio/token.wav',data:Buffer.from('x')},{path:'project/audio/nested/x.wav',data:Buffer.from('x')},{path:'project/author-spec.json/child',data:Buffer.from('x')},{path:'script.sh',data:Buffer.from('x')},{path:'audio/other.wav',data:Buffer.from('x')}]){const f=fixture();f.entries.push(e);assert.throws(()=>parseConstantTempoStingerProject(f.zip(),tools));}});
test('rejects manifest inventory, pinned tools, source/policy/authority/tree and route identity mutations',()=>{for(const mutate of [m=>m.project.sourceSha256='0'.repeat(64),m=>m.project.policySha256='0'.repeat(64),m=>m.project.authoritySha256='0'.repeat(64),m=>m.project.treeSha256='0'.repeat(64),m=>m.project.root='../',m=>m.project.documentRevision++,m=>m.tools={...tools,projectV3:{sha256:'0'.repeat(64)}},m=>m.artifact.sha256='0'.repeat(64),m=>m.artifact.overlay.eventId='0000000000000002',m=>m.savedDefaultRoute.stateIds=[],m=>m.extra=true]){const f=fixture();mutate(f.manifest);assert.throws(()=>parseConstantTempoStingerProject(f.zip(),tools));}const f=fixture(),z=f.zip();const p=parseConstantTempoStingerProject(z,tools);p.manifest.inventory.pop();assert.throws(()=>parseConstantTempoStingerProject(storedZip([...p.entries.filter(e=>e.path!=='manifest.json'),{path:'manifest.json',data:Buffer.from(JSON.stringify(p.manifest))}]),tools));});
test('retained media/history edits fail even with refreshed ZIP inventory',()=>{for(const file of ['project/audio/unused.wav','project/.sme-v3-history/journal.json','project/project.toml','project/author-spec.json']){const f=fixture();f.entries.find(e=>e.path===file).data=Buffer.from('changed');assert.throws(()=>parseConstantTempoStingerProject(f.zip(),tools));}});
test('rejects duplicate JSON keys and malformed UTF-8',()=>{for(const bytes of [Buffer.from('{"schema":1,"schema":2}'),Buffer.from('{"schema":1,"\\u0073chema":2}'),Buffer.from([0xff])]){const f=fixture();f.zip();assert.throws(()=>parseConstantTempoStingerProject(storedZip([...f.entries,{path:'manifest.json',data:bytes}]),tools));}});
test('validated extraction is immune to caller mutation and forged parsed objects',async()=>{const f=fixture(),z=f.zip(),p=parseConstantTempoStingerProject(z,tools),base=await mkdtemp(path.join(os.tmpdir(),'portable-mutation-'));z.fill(0);p.entries[0].path='../outside';p.entries.find(e=>e.path==='project/project.toml').data.fill(0);p.project.treeSha256='0'.repeat(64);const out=path.join(base,'fresh');await extractConstantTempoStingerProject(p,out);assert.deepEqual(await readFile(path.join(out,'project.toml')),f.files['project.toml']);await assert.rejects(extractConstantTempoStingerProject({...p},path.join(base,'forged')));});
test('cancellation and symlink destinations never overwrite existing files',async()=>{const f=fixture(),p=parseConstantTempoStingerProject(f.zip(),tools),base=await mkdtemp(path.join(os.tmpdir(),'portable-cancel-'));await mkdir(path.join(base,'existing'));await writeFile(path.join(base,'existing','sentinel'),'keep');await symlink(path.join(base,'existing'),path.join(base,'link'));await assert.rejects(extractConstantTempoStingerProject(p,path.join(base,'link','fresh')));await assert.rejects(extractConstantTempoStingerProject(p,path.join(base,'existing')));await assert.rejects(extractConstantTempoStingerProject(p,path.join(base,'cancelled'),()=>{throw Error('cancel');}),/cancel/);assert.equal(await readFile(path.join(base,'existing','sentinel'),'utf8'),'keep');});
test('raw hostile paths and directory type attributes are rejected before extraction',()=>{const z=fixture().zip();for(const [from,to] of [['project/markers/','project/../evil/'],['project/markers/','project\\markers/'],['project/markers/','project/CONxxxx/'],['project/markers/','/roject/markers/']]){assert.equal(from.length,to.length);const b=Buffer.from(z);let i=0;while((i=b.indexOf(from,i))!==-1){b.write(to,i,'ascii');i+=to.length;}assert.throws(()=>parseConstantTempoStingerProject(b,tools));}const b=Buffer.from(z),c=b.readUInt32LE(b.length-6);b.writeUInt32LE(0xa1ff0000,c+38);assert.throws(()=>parseConstantTempoStingerProject(b,tools));});

test('metadata byte limits precede decoding, schema checks and native parsing',()=>{
 const cases=[['manifest.json',IMPORT_LIMITS.manifestBytes],['project/project.toml',IMPORT_LIMITS.sourceBytes],['project/author-spec.json',IMPORT_LIMITS.policyBytes],['project/source-provenance-v3.json',IMPORT_LIMITS.authorityBytes],['project/.sme-v3-history/origin.toml',IMPORT_LIMITS.sourceBytes],['project/.sme-v3-history/journal.json',IMPORT_LIMITS.journalBytes]];
 for(const [name,limit] of cases){const f=fixture();f.zip();const entries=[...f.entries,{path:'manifest.json',data:Buffer.from(JSON.stringify(f.manifest))}];entries.find(e=>e.path===name).data=Buffer.alloc(limit+1,0xff);const zip=storedZip(entries);assert.ok(zip.length<EXPORT_LIMITS.zipBytes);assert.throws(()=>parseConstantTempoStingerProject(zip,tools),e=>e.code==='invalid_portable_import'&&e.message===`Portable metadata byte limit exceeded: ${name}.`);}
});
test('a manifest exactly at its byte cap remains accepted',()=>{const f=fixture();f.zip();const manifest=Buffer.from(JSON.stringify(f.manifest)),padded=Buffer.concat([manifest,Buffer.alloc(IMPORT_LIMITS.manifestBytes-manifest.length,0x20)]);assert.equal(padded.length,IMPORT_LIMITS.manifestBytes);const parsed=parseConstantTempoStingerProject(storedZip([...f.entries,{path:'manifest.json',data:padded}]),tools);assert.equal(parsed.project.sourceSha256,f.manifest.project.sourceSha256);});
test('wide JSON arrays and object keys hit the node budget before JSON object allocation',()=>{
 const f=fixture();for(const text of ['['+'{},'.repeat(IMPORT_LIMITS.jsonNodes-1)+'{}]',JSON.stringify(Object.fromEntries(Array.from({length:IMPORT_LIMITS.jsonNodes/2},(_,i)=>['k'+i,0])))]){const bytes=Buffer.from(text);assert.ok(bytes.length<IMPORT_LIMITS.manifestBytes);assert.throws(()=>parseConstantTempoStingerProject(storedZip([...f.entries,{path:'manifest.json',data:bytes}]),tools),e=>e.code==='invalid_portable_import'&&e.message==='Portable JSON node limit exceeded.');}
});

test('native generation count cannot exceed eight',()=>{const f=fixture();f.manifest.project.generation=IMPORT_LIMITS.generations+1;assert.throws(()=>parseConstantTempoStingerProject(f.zip(),tools),e=>e.code==='invalid_portable_import'&&e.message==='Portable generation limit exceeded.');});

function draftFor(f){const m=f.manifest,p=m.project,r=m.savedDefaultRoute;return {schema:'bugu.sme.web-draft/v3',constant_tempo:m.constantTempo,constant_tempo_stinger_edit:m.authorCapability,stinger_overlay:m.stingerOverlay,draft_sha256:p.sourceSha256,policy_sha256:p.policySha256,authority_sha256:p.authoritySha256,saved_revision:p.savedRevision,document_revision:p.documentRevision,generation:p.generation,dirty:false,source_dirty:false,history_dirty:false,route:{state_ids:r.stateIds,edge_ids:r.edgeIds},script_sha256:r.scriptSha256,provenance_sha256:r.provenanceSha256,route_binding_sha256:r.routeBindingSha256};}
test('legacy readers reject versioned archives; every explicit pin and marker is mandatory',()=>{
 const f=fixture();assert.throws(()=>parsePortableProject(f.zip(),{projectV3:tools.constantTempoStingerProjectV1,runtimeV3:tools.constantTempoStingerRuntimeV1}));
 for(const mutate of [m=>m.schema='bugu.sme.portable-project/v1',m=>delete m.authorCapability,m=>m.authorCapability.extra=true,m=>m.constantTempo.bpm=150,m=>m.stingerOverlay.runtime_qualified=true,m=>m.artifact.overlay.boundaryFrame++,m=>m.artifact.overlay.acknowledged=false,m=>m.artifact.constantTempoStinger.bpm=150,m=>delete m.artifact.constantTempoStinger]){const g=fixture();mutate(g.manifest);assert.throws(()=>parseConstantTempoStingerProject(g.zip(),tools));}
 for(const role of Object.keys(tools)){const supplied=structuredClone(tools);supplied[role].sha256='d'.repeat(64);assert.throws(()=>parseConstantTempoStingerProject(f.zip(),supplied));}
});
test('native reopen comparison is mandatory and immune to mutable public manifest',()=>{
 const f=fixture(),p=parseConstantTempoStingerProject(f.zip(),tools),d=draftFor(f);validateConstantTempoStingerImportedDraft(p,d);
 p.manifest.constantTempo.bpm=150;validateConstantTempoStingerImportedDraft(p,d);
 for(const patch of [{constant_tempo:constantTempoFacts(150)},{constant_tempo_stinger_edit:undefined},{dirty:true},{stinger_overlay:undefined},{route:{state_ids:['different'],edge_ids:[]}}])assert.throws(()=>validateConstantTempoStingerImportedDraft(p,{...d,...patch}));
 assert.throws(()=>validateConstantTempoStingerImportedDraft({...p},d));
});
test('versioned saved export round-trips retained bytes and requires exact Build receipt',async()=>{
 const f=fixture(),p=parseConstantTempoStingerProject(f.zip(),tools),base=await mkdtemp(path.join(os.tmpdir(),'tempo-stinger-export-')),root=path.join(base,'project');await extractConstantTempoStingerProject(p,root);
 const draft=draftFor(f),a={...f.manifest.artifact,revision:1,mediaType:'audio/wav',url:'/api/artifacts/preview'};delete a.path;
 const session={id:'session',revision:1,draft,artifact:a,actionCount:0,saved:true},op={kind:'build',status:'succeeded',receiptStatus:'persisted',sessionId:'session',artifact:a},request={expectedRevision:1,artifactId:a.id,expectedSourceSha256:draft.draft_sha256,expectedPolicySha256:draft.policy_sha256};
 assertConstantTempoStingerExportBinding(session,a,op,request);
 for(const patch of [{constantTempoStingerDraft:{}},{draftAudition:{}},{constantTempoStinger:undefined},{constantTempoStinger:{schema:'bugu.sme.constant-tempo-stinger-artifact/v1',bpm:150}}]){const bad={...a,...patch};assert.throws(()=>assertConstantTempoStingerExportBinding({...session,artifact:bad},bad,{...op,artifact:bad},request));}
 for(const patch of [{receiptStatus:'pending'},{kind:'draft-audition'},{sessionId:'other'},{artifact:{...a,overlay:{...a.overlay,requestedFrame:512}}}])assert.throws(()=>assertConstantTempoStingerExportBinding(session,a,{...op,...patch},request));
 assert.throws(()=>assertConstantTempoStingerExportBinding({...session,draft:{...draft,history_dirty:true}},a,op,request));
 const wavPath=path.join(base,'preview.wav');await writeFile(wavPath,f.entries.find(e=>e.path==='audio/preview.wav').data);
 const output=path.join(base,'export.zip'),input={root,seal:p.project.treeSha256,draft,revision:1,artifact:a,wavPath,output,tools};
 const result=await packageConstantTempoStingerProject(input),zip=await readFile(output),q=parseConstantTempoStingerProject(zip,tools);assert.equal(result.sha256,sha256(zip));assert.equal(q.project.treeSha256,p.project.treeSha256);validateConstantTempoStingerImportedDraft(q,draft);
 await assert.rejects(packageConstantTempoStingerProject({...input,output:path.join(base,'bad.zip'),draft:{...draft,constant_tempo_stinger_edit:undefined}}));
});

test('shared import dispatch reads only strict canonical bounded ZIP schema',()=>{
 const f=fixture();assert.equal(inspectPortableProjectSchema(f.zip()),'bugu.sme.constant-tempo-stinger-portable-project/v1');f.manifest.schema='bugu.sme.portable-project/v1';assert.equal(inspectPortableProjectSchema(f.zip()),'bugu.sme.portable-project/v1');
 const zip=f.zip();zip[14]^=1;assert.throws(()=>inspectPortableProjectSchema(zip));
 assert.throws(()=>inspectPortableProjectSchema(storedZip([...f.entries,{path:'manifest.json',data:Buffer.from('{"schema":"x","schema":"y"}')}])));
});

function rootOverlayFixture(name='qualification-overlay.wav',extra){
 const f=fixture(),bytes=pcm();f.files[name]=bytes;f.entries.push({path:'project/'+name,data:bytes});
 if(extra){f.files[extra]=bytes;f.entries.push({path:'project/'+extra,data:bytes});}
 const def=JSON.parse(f.manifest.stingerOverlay.definition);def.source_path=name;def.audio_sha256=sha256(bytes);f.manifest.stingerOverlay.definition=JSON.stringify(def);
 const authority=JSON.parse(f.files['source-provenance-v3.json']);authority.retained_files.push({path:name,bytes:bytes.length,sha256:sha256(bytes)});if(extra)authority.retained_files.push({path:extra,bytes:bytes.length,sha256:sha256(bytes)});authority.retained_files.sort((a,b)=>a.path<b.path?-1:1);
 f.files['source-provenance-v3.json']=Buffer.from(JSON.stringify(authority));f.entries.find(e=>e.path==='project/source-provenance-v3.json').data=f.files['source-provenance-v3.json'];f.manifest.project.authoritySha256=sha256(f.files['source-provenance-v3.json']);
 const project=f.entries.filter(e=>e.path.startsWith('project/')).sort((a,b)=>a.path<b.path?-1:1),h=createHash('sha256');for(const e of project){h.update(JSON.stringify([e.path.slice(8),e.directory?'directory':'file'])+'\n');if(!e.directory)h.update(sha256(e.data));}f.manifest.project.treeSha256=h.digest('hex');
 return f;
}
test('exact declared root overlay WAV is portable without allowing unrelated root media or sensitive filenames',async()=>{
 const f=rootOverlayFixture();assert.equal(inspectPortableProjectSchema(f.zip()),f.manifest.schema);
 const parsed=parseConstantTempoStingerProject(f.zip(),tools),base=await mkdtemp(path.join(os.tmpdir(),'stinger-root-overlay-')),root=path.join(base,'project');await extractConstantTempoStingerProject(parsed,root);assert.deepEqual(await readFile(path.join(root,'qualification-overlay.wav')),pcm());
 const draft=draftFor(f),artifact={...f.manifest.artifact,revision:1,mediaType:'audio/wav',url:'/api/artifacts/preview'};delete artifact.path;const wavPath=path.join(base,'preview.wav');await writeFile(wavPath,f.entries.find(e=>e.path==='audio/preview.wav').data);
 const output=path.join(base,'export.zip');await packageConstantTempoStingerProject({root,seal:parsed.project.treeSha256,draft,revision:1,artifact,wavPath,output,tools});const roundtrip=parseConstantTempoStingerProject(await readFile(output),tools);validateConstantTempoStingerImportedDraft(roundtrip,draft);
 for(const hostile of [rootOverlayFixture('qualification-overlay.wav','other.wav'),rootOverlayFixture('credential.wav'),rootOverlayFixture('token.wav')]){assert.equal(inspectPortableProjectSchema(hostile.zip()),hostile.manifest.schema);assert.throws(()=>parseConstantTempoStingerProject(hostile.zip(),tools));}
 const corrupt=rootOverlayFixture();corrupt.entries.find(e=>e.path==='project/qualification-overlay.wav').data=Buffer.from('tampered');assert.throws(()=>parseConstantTempoStingerProject(corrupt.zip(),tools));
 const old=rootOverlayFixture();old.manifest.schema='bugu.sme.portable-project/v1';assert.equal(inspectPortableProjectSchema(old.zip()),old.manifest.schema);assert.throws(()=>parsePortableProject(old.zip(),{projectV3:tools.constantTempoStingerProjectV1,runtimeV3:tools.constantTempoStingerRuntimeV1}));
});

test('portable Stinger arrangement marker is exact and cannot disappear or appear across native import',()=>{
 const cap={schema:'bugu.sme.constant-tempo-stinger-arrangement/v1'},f=fixture();f.manifest.arrangementCapability=cap;const parsed=parseConstantTempoStingerProject(f.zip(),tools),draft={...draftFor(f),constant_tempo_stinger_arrangement:cap};validateConstantTempoStingerImportedDraft(parsed,draft);assert.throws(()=>validateConstantTempoStingerImportedDraft(parsed,draftFor(f)));
 for(const value of [null,{},true,{schema:'other'},{...cap,extra:true}]){const bad=fixture();bad.manifest.arrangementCapability=value;assert.throws(()=>parseConstantTempoStingerProject(bad.zip(),tools));}
 const old=fixture(),legacy=parseConstantTempoStingerProject(old.zip(),tools);validateConstantTempoStingerImportedDraft(legacy,draftFor(old));assert.throws(()=>validateConstantTempoStingerImportedDraft(legacy,{...draftFor(old),constant_tempo_stinger_arrangement:cap}));
 assert.throws(()=>parseConstantTempoStingerProject(f.zip(),{...tools,constantTempoStingerProjectV1:{sha256:'d'.repeat(64)}}));
});
test('new arrangement capability survives actual ZIP packaging and immutable parsed snapshot',async()=>{
 const f=fixture(),p=parseConstantTempoStingerProject(f.zip(),tools),base=await mkdtemp(path.join(os.tmpdir(),'stinger-arrangement-export-')),root=path.join(base,'project');await extractConstantTempoStingerProject(p,root);
 const cap={schema:'bugu.sme.constant-tempo-stinger-arrangement/v1'},draft={...draftFor(f),constant_tempo_stinger_arrangement:cap},artifact={...f.manifest.artifact,revision:1,mediaType:'audio/wav',url:'/api/artifacts/preview'};delete artifact.path;
 const wavPath=path.join(base,'preview.wav'),output=path.join(base,'export.zip');await writeFile(wavPath,f.entries.find(e=>e.path==='audio/preview.wav').data);await packageConstantTempoStingerProject({root,seal:p.project.treeSha256,draft,revision:1,artifact,wavPath,output,tools});
 const q=parseConstantTempoStingerProject(await readFile(output),tools);assert.deepEqual(q.manifest.arrangementCapability,cap);validateConstantTempoStingerImportedDraft(q,draft);delete q.manifest.arrangementCapability;assert.throws(()=>validateConstantTempoStingerImportedDraft(q,draftFor(f)));validateConstantTempoStingerImportedDraft(q,draft);
});
