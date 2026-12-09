import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import {mkdir,writeFile,readFile,symlink} from 'node:fs/promises';
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import {fixtureDirectory,apiError} from './test-helpers.mjs';
import {sha256,scanTree} from '../safety.ts';
import {packagePortableProject,storedZip,validateExportNames,assertExportBinding,assertCurrentExport,EXPORT_LIMITS} from '../portable_export.ts';
import {routeAuditionArtifact} from '../route_audition.ts';
import {initialV3Plan} from '../graph_v3.ts';
const empty=Buffer.alloc(0),entry=(p)=>({path:p,data:empty});
test('archive paths reject traversal, cross-platform ambiguity and case collisions',()=>{
 for(const p of ['../a','/a','a//b','a/./b','a\\b','a:b','a.','a ','AUX.txt','a/NUL','a/COM1.wav','é'])assert.throws(()=>storedZip([entry(p)]),apiError('unsafe_export_name'));
 assert.throws(()=>storedZip([entry('a'),entry('A')]),apiError('unsafe_export_name'));
 assert.throws(()=>storedZip([entry('a'),entry('a/b')]),apiError('unsafe_export_name'));
 assert.throws(()=>storedZip(Array.from({length:EXPORT_LIMITS.entries+1},(_,i)=>entry('x'+i))),apiError('export_limit'));
 assert.throws(()=>storedZip([{path:'big',data:Buffer.alloc(EXPORT_LIMITS.zipBytes)}]),apiError('export_limit'));
});
async function fixture(){
 const base=await fixtureDirectory('portable-export'),root=path.join(base,'project');await mkdir(root);for(const d of ['audio','markers','.sme-v3-history'])await mkdir(path.join(root,d));
 const files={'project.toml':Buffer.from('name="portable"\n'),'author-spec.json':Buffer.from(JSON.stringify({schema:'bugu.sme.scene-author/v3',profile:'bounded-directed-scene/v1',generator:'bugu.sme.graph-preview/v1',default_route:'lowest-edge-id/v1'})),'.sme-v3-history/origin.toml':Buffer.from('name="origin"\n'),'.sme-v3-history/journal.json':Buffer.from('{"savedRedo":true}'),'audio/used.wav':Buffer.from('retained used'),'audio/unused.wav':Buffer.from('retained unused')};
 const authority={schema:'bugu.sme.graph-project/v3',scope:'content_binding_and_complete_replay_not_signed_ancestry',project_sha256:sha256(files['project.toml']),origin_source_sha256:sha256(files['.sme-v3-history/origin.toml']),policy_sha256:sha256(files['author-spec.json']),journal_sha256:sha256(files['.sme-v3-history/journal.json']),saved_revision:7,generation:2,sources:['unused','used'].map(n=>({sound:n,path:`audio/${n}.wav`,bytes:files[`audio/${n}.wav`].length,sha256:sha256(files[`audio/${n}.wav`])})),retained_files:['unused','used'].map(n=>({path:`audio/${n}.wav`,bytes:files[`audio/${n}.wav`].length,sha256:sha256(files[`audio/${n}.wav`])})),retained_directories:['audio','markers']};
 files['source-provenance-v3.json']=Buffer.from(JSON.stringify(authority));for(const [p,b] of Object.entries(files))await writeFile(path.join(root,p),b);
 const draft={schema:'bugu.sme.web-draft/v3',draft_sha256:authority.project_sha256,base_project_sha256:authority.project_sha256,policy_sha256:authority.policy_sha256,authority_sha256:sha256(files['source-provenance-v3.json']),saved_revision:7,document_revision:7,generation:2,dirty:false,source_dirty:false,history_dirty:false,route:{state_ids:['one'],edge_ids:[]},states:[{id:'one'}],edges:[],initial_state:'one',script_sha256:'a'.repeat(64),provenance_sha256:'b'.repeat(64),route_binding_sha256:'c'.repeat(64)};
 const wav=Buffer.from('RIFF1234WAVE1234567890'),wavPath=path.join(base,'preview.wav');await writeFile(wavPath,wav);const artifact={id:'render-id',revision:3,sha256:sha256(wav),bytes:wav.length,mediaType:'audio/wav',url:'/wav'};artifact.routeAudition=routeAuditionArtifact(draft,'default',sha256(JSON.stringify(initialV3Plan(draft.base_project_sha256,draft.policy_sha256,draft.authority_sha256,7))+'\n'));
 const input={root,seal:(await scanTree(root,EXPORT_LIMITS.projectBytes)).hash,draft,revision:3,artifact,wavPath,output:path.join(base,'portable.zip'),tools:{projectV3:{sha256:'d'.repeat(64)},runtimeV3:{sha256:'e'.repeat(64)}}};
 return {base,files,input,authority,async reseal(){input.seal=(await scanTree(root,EXPORT_LIMITS.projectBytes)).hash;}};
}
test('actual ZIP passes independent Python CRC, inventories, exact project bytes and routes',async()=>{
 const f=await fixture(),r=await packagePortableProject(f.input);assert.equal(r.sha256,sha256(await readFile(f.input.output)));assert.equal(r.manifest.project.authoritySha256,f.input.draft.authority_sha256);assert.ok(r.manifest.inventory.some(e=>e.path==='project/audio/unused.wav'));assert.equal(r.manifest.tools.runtimeV3.sha256,'e'.repeat(64));assert.equal(JSON.stringify(r.manifest).includes(f.base),false);
 const {stdout}=await promisify(execFile)('python',['-c',`import zipfile,json,hashlib,sys,os
z=zipfile.ZipFile(sys.argv[1]); assert z.testzip() is None
m=json.loads(z.read('manifest.json'))
for e in m['inventory']:
 p=e['path']+('/' if e['kind']=='directory' else '')
 b=z.read(p); assert len(b)==e['bytes'] and hashlib.sha256(b).hexdigest()==e['sha256']
 if p.startswith('project/') and not p.endswith('/'):
  assert b==open(os.path.join(sys.argv[2],p[8:]),'rb').read()
assert set(z.namelist())=={e['path']+('/' if e['kind']=='directory' else '') for e in m['inventory']}|{'manifest.json'}
print('zip verified')`,f.input.output,f.input.root]);assert.match(stdout,/verified/);
});
test('tampered native retained inventory fails even with refreshed project seal',async()=>{const f=await fixture();await writeFile(path.join(f.input.root,'audio/unused.wav'),'tampered');await f.reseal();await assert.rejects(packagePortableProject(f.input),apiError('invalid_export_inventory'));});
test('tampered WAV, dirty/unsupported state, cancellation, changed seal fail closed',async()=>{
 const f=await fixture();await writeFile(f.input.wavPath,'broken');await assert.rejects(packagePortableProject(f.input),apiError('artifact_changed'));
 await assert.rejects(packagePortableProject({...f.input,draft:{...f.input.draft,history_dirty:true}}),apiError('unsupported_export'));
 await assert.rejects(packagePortableProject({...f.input,seal:'f'.repeat(64)}),apiError('source_changed'));
 let checks=0;await assert.rejects(packagePortableProject({...f.input,check(){if(++checks===3)throw Error('cancelled');}}),/cancelled/);assert.equal(checks,3);
});
test('unexpected retained credentials and symlinks never get stripped into a seemingly valid package',async()=>{const f=await fixture();await writeFile(path.join(f.input.root,'launch.json'),'secret');await f.reseal();await assert.rejects(packagePortableProject(f.input),apiError('unsupported_export_entry'));const g=await fixture();await symlink(g.input.wavPath,path.join(g.input.root,'audio/link.wav'));await assert.rejects(packagePortableProject(g.input),apiError('unsafe_path'));});
test('binding rejects stale revisions/source/policy/artifact and incomplete receipt',async()=>{
 const f=await fixture(),a=f.input.artifact,s={id:'session',revision:3,draft:f.input.draft,artifact:a,actionCount:0,saved:true},op={kind:'build',status:'succeeded',receiptStatus:'persisted',sessionId:s.id,artifact:a},req={expectedRevision:3,artifactId:a.id,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256};
 assertExportBinding(s,a,op,req);for(const patch of [{expectedRevision:2},{artifactId:'old'},{expectedSourceSha256:'f'.repeat(64)},{expectedPolicySha256:'f'.repeat(64)}])assert.throws(()=>assertExportBinding(s,a,op,{...req,...patch}),apiError('stale_export'));
 for(const receiptStatus of ['failed','pending'])assert.throws(()=>assertExportBinding(s,a,{...op,receiptStatus},req),apiError('stale_artifact'));
 for(const patch of [{dirty:true},{source_dirty:true},{history_dirty:true}])assert.throws(()=>assertExportBinding({...s,draft:{...s.draft,...patch}},a,op,req),apiError('unsaved_draft'));
 for(const patch of [{schema:'legacy'},{stinger_overlay:{}},{fixed_sidechain:{}}])assert.throws(()=>assertExportBinding({...s,draft:{...s.draft,...patch}},a,op,req),apiError('unsupported_export'));
 const value={id:'export',revision:3,sourceSha256:s.draft.draft_sha256,artifactId:a.id},ex={kind:'export',status:'succeeded',receiptStatus:'persisted',sessionId:s.id,portableExport:value};assertCurrentExport(value,s,ex);for(const patch of [{status:'failed'},{receiptStatus:'failed'},{portableExport:undefined},{sessionId:'other'}])assert.throws(()=>assertCurrentExport(value,s,{...ex,...patch}),apiError('stale_export'));
});
test('special files, native case collisions and operational metadata fail closed',async()=>{
 const f=await fixture();await promisify(execFile)('mkfifo',[path.join(f.input.root,'audio/pipe.wav')]);await assert.rejects(packagePortableProject(f.input),apiError('unsafe_path'));
 const g=await fixture();await writeFile(path.join(g.input.root,'audio/USED.wav'),'collision');await g.reseal();await assert.rejects(packagePortableProject(g.input),apiError('unsafe_export_name'));
 const h=await fixture();await writeFile(path.join(h.input.root,'markers/server-config.json'),'{"token":"not-exported"}');await h.reseal();await assert.rejects(packagePortableProject(h.input),apiError('unsupported_export_entry'));
});
test('native standard metadata stays byte exact; cancellation retains completed private ZIP',async()=>{
 const f=await fixture();const add={'.gitignore':'/.sme-recovery/\n','graph-create-policy.json':'{}','scene-script.json':'{}','source-provenance.json':'{}'};
 for(const [p,text] of Object.entries(add)){const bytes=Buffer.from(text);await writeFile(path.join(f.input.root,p),bytes);f.authority.retained_files.push({path:p,bytes:bytes.length,sha256:sha256(bytes)});}
 f.authority.retained_files.sort((a,b)=>a.path<b.path?-1:1);const text=JSON.stringify(f.authority);await writeFile(path.join(f.input.root,'source-provenance-v3.json'),text);f.input.draft.authority_sha256=sha256(text);await f.reseal();
 const {existsSync}=await import('node:fs');await assert.rejects(packagePortableProject({...f.input,check(){if(existsSync(f.input.output))throw Error('cancelled after private output');}}),/cancelled after private output/);assert.equal(existsSync(f.input.output),true);assert.equal(await readFile(path.join(f.input.root,'.gitignore'),'utf8'),add['.gitignore']);
});
