/** Synthetic byte-binding negatives, never native/PCM qualification. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {graphMusicId} from '../graph_edge_live.ts';
import {sha256} from '../safety.ts';
import {validateAuthoredBundle,validateAuthoredRender,authoredBundleFiles,authoredRenderFiles} from '../authored_scene_bundle.ts';
const bytes=o=>Buffer.from(JSON.stringify(o));
function fixture(){
 const project=Buffer.from('synthetic authored source'),policy=bytes({schema:'bugu.sme.authored-scene-policy/v1',max_regions:8,max_source_frames:384000});
 const regions=[{id:'r',start_tick:0,end_tick:3840,milli_bpm:120000,start_frame:0,end_frame:96000}];
 const d={authored_timing_edit:{schema:'bugu.sme.authored-timing-edit/v1'},authored_timing:{tempo_id:'tempo',loop_end_tick:3840,loop_frames:96000,regions,exit_cues:['a','b'].map(state=>({id:state+'-exit',state,segment:'s'+state,tick:1920,frame:48000})),transitions:[{id:'ab',from:'a',to:'b',fade_ticks:240,fade_frames:6000},{id:'ba',from:'b',to:'a',fade_ticks:240,fade_frames:6000}]},dirty:false,draft_sha256:sha256(project),policy_sha256:sha256(policy)};
 const b={'project.toml':project,'authored-policy.json':policy,'bank.smebank':Buffer.from('synthetic bank'),'scene-script.json':bytes({synthetic:true})};
 b['timing.json']=bytes({schema:'bugu.sme.authored-timing-projection/v1',source_sha256:d.draft_sha256,bank_sha256:sha256(b['bank.smebank']),tempo_id:graphMusicId('tempo'),cues:['a','b'].map(state=>({id:graphMusicId(state+'-exit'),segment_id:graphMusicId('s'+state),kind:'exit',tick:1920,frame:48000,tail_frames:6000,min_lead_frames:0})),sample_rate_hz:48000,ppq:960,meter_numerator:4,meter_denominator:4,loop_ticks:3840,loop_frames:96000,regions:regions.map(({id,...x})=>x)});
 b['source-provenance.json']=bytes({schema:'bugu.sme.authored-source-provenance/v1',project_sha256:d.draft_sha256,policy_sha256:d.policy_sha256,sources:Array(16).fill({synthetic:true})});
 d.provenance_sha256=sha256(b['source-provenance.json']);d.script_sha256=sha256(b['scene-script.json']);
 const m={schema:'bugu.sme.authored-scene-bundle/v1',profile:'bounded_authored_scene_v1',runtime_qualified:false,overlay:null,audio:null,sidechain:null};
 for(const [k,n] of [['project','project.toml'],['policy','authored-policy.json'],['bank','bank.smebank'],['timing','timing.json'],['script','scene-script.json'],['provenance','source-provenance.json']])m[k]={file:n,bytes:b[n].length,sha256:sha256(b[n])};
 b['manifest.json']=bytes(m);const summary={schema:'bugu.sme.authored-scene-author-result/v1',manifest_sha256:sha256(b['manifest.json']),bank_sha256:sha256(b['bank.smebank']),timing_sha256:sha256(b['timing.json']),runtime_qualified:false,scope:'compiled_bundle_integrity_not_runtime_admission'};
 return {d,b,summary,project,policy};
}
test('authored bundle binds publisher payloads and exact saved timing without claiming PCM',()=>{
 const {d,b,summary,project,policy}=fixture();const proof=validateAuthoredBundle(summary,d,b,project,policy);assert.equal(proof.loopFrames,96000);assert.equal(proof.bankSha256,sha256(b['bank.smebank']));assert.equal(proof.overlaySha256,null);
 for(const mutate of [x=>x.b['extra']=Buffer.from('x'),x=>x.b['bank.smebank']=Buffer.from('other'),x=>x.summary.runtime_qualified=true,x=>x.d.dirty=true,x=>x.d.authored_timing.regions[0].end_frame++,x=>delete x.d.authored_timing_edit]){const x=fixture();mutate(x);assert.throws(()=>validateAuthoredBundle(x.summary,x.d,x.b,x.project,x.policy));}
});
test('authored render rejects missing native report/inventory rather than treating a publisher as playback',()=>{
 const {d,b}=fixture();assert.throws(()=>validateAuthoredRender(d,b,{}));assert.throws(()=>validateAuthoredRender(d,b,{...b,'output.wav':Buffer.alloc(44)}));
 assert.deepEqual(authoredBundleFiles(d).sort(),Object.keys(b).sort());assert.ok(authoredRenderFiles(d).includes('timing-witness.json'));assert.ok(!authoredRenderFiles(d).includes('bank.smebank'));
});
function resign(f){const files=Object.entries(f).filter(([n])=>n!=='artifacts.json').map(([name,b])=>({name,bytes:b.length,sha256:sha256(b)}));f['artifacts.json']=bytes({schema:'bugu.sme.authored-scene-artifacts/v1',result:'passed',files,listed_bytes:files.reduce((a,x)=>a+x.bytes,0),output_budget_bytes:8*1024*1024,self_hash_excluded:true});}
function rendered(x){
 const {d,b}=x,f={};for(const n of authoredBundleFiles(d).filter(n=>n!=='bank.smebank'))f[n==='manifest.json'?'bundle-manifest.json':n]=Buffer.from(b[n]);
 const w=Buffer.alloc(44+110000*4);w.write('RIFF');w.writeUInt32LE(w.length-8,4);w.write('WAVEfmt ',8);w.writeUInt32LE(16,16);w.writeUInt16LE(1,20);w.writeUInt16LE(2,22);w.writeUInt32LE(48000,24);w.writeUInt32LE(192000,28);w.writeUInt16LE(4,32);w.writeUInt16LE(16,34);w.write('data',36);w.writeUInt32LE(w.length-44,40);f['output.wav']=w;
 f['timing-witness.json']=bytes({schema:'bugu.sme.authored-timing-witness/v1',source_sha256:d.draft_sha256,bank_sha256:sha256(b['bank.smebank']),timing_sha256:sha256(b['timing.json']),tempo_id:graphMusicId('tempo'),loop_ticks:3840,loop_frames:96000,tick_frames:Array.from({length:3841},(_,i)=>i*25),beats:[],bars:[]});
 const s={schema:'bugu.sme.authored-scene-execution/v1',result:'passed',error_name:null,cleanup_error:null,bank_sha256:sha256(b['bank.smebank']),bundle_manifest_sha256:sha256(b['manifest.json']),script_sha256:sha256(b['scene-script.json']),output_sha256:sha256(w),rendered_frames:110000,metrics:{finite:true},peak_music_instances:8,peak_stream_windows:8,stages:[{state_id:graphMusicId('a'),entry_frame:0},{state_id:graphMusicId('b'),entry_frame:48000},{state_id:graphMusicId('a'),entry_frame:96000}],transitions:[{edge_id:graphMusicId('ab'),from_state:graphMusicId('a'),to_state:graphMusicId('b'),onset_frame:48000,overlap_frames:6000},{edge_id:graphMusicId('ba'),from_state:graphMusicId('b'),to_state:graphMusicId('a'),onset_frame:96000,overlap_frames:6000}]};
 for(const k of ['same_bank','same_session','worker_started','worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','host_completion_observation_complete'])s[k]=true;for(const k of ['shutdown_sample_leases','shutdown_live_instances','host_completion_dropped'])s[k]=0;for(const k of ['expected_action_count','request_accepted','request_terminal','script_actions_completed'])s[k]=4;
 f['report.json']=bytes({schema:'bugu.sme.authored-scene-report/v1',profile:'bounded_authored_scene_v1',qualification:'runtime_execution_only',pcm_qualified:false,source_sha256:d.draft_sha256,timing_sha256:sha256(b['timing.json']),scene:s,authored_lifecycle:{no_first_loop_seam:true},overlay:null,sidechain:null});resign(f);return f;
}
test('synthetic authored render validates exact bytes but rejects re-signed wrong source, WAV, lifecycle or fade',()=>{
 const x=fixture(),f=rendered(x);validateAuthoredRender(x.d,x.b,f);
 for(const mutate of [r=>r.source_sha256='a'.repeat(64),r=>r.scene.bank_sha256='b'.repeat(64),r=>r.scene.worker_joined=false,r=>r.scene.transitions[0].overlap_frames=5999,r=>r.scene.transitions[1].edge_id=graphMusicId('wrong'),r=>r.authored_lifecycle.no_first_loop_seam=false,r=>r.pcm_qualified=true]){const y=rendered(x),r=JSON.parse(y['report.json']);mutate(r);y['report.json']=bytes(r);resign(y);assert.throws(()=>validateAuthoredRender(x.d,x.b,y));}
 const wrongWav=rendered(x);wrongWav['output.wav'][44]=42;resign(wrongWav);assert.throws(()=>validateAuthoredRender(x.d,x.b,wrongWav));
 const wrongWitness=rendered(x),w=JSON.parse(wrongWitness['timing-witness.json']);w.bank_sha256='c'.repeat(64);wrongWitness['timing-witness.json']=bytes(w);resign(wrongWitness);assert.throws(()=>validateAuthoredRender(x.d,x.b,wrongWitness));
});
test('snapshot provenance, script, complete exit and fade are not optional binding facts',()=>{
 for(const mutate of [d=>d.provenance_sha256='a'.repeat(64),d=>d.script_sha256='b'.repeat(64),d=>d.authored_timing.exit_cues[0].frame++,d=>d.authored_timing.exit_cues.pop()]){const x=fixture();mutate(x.d);assert.throws(()=>validateAuthoredBundle(x.summary,x.d,x.b,x.project,x.policy));}
 const x=fixture();x.d.authored_timing.transitions[0].fade_frames=5999;assert.throws(()=>validateAuthoredRender(x.d,x.b,rendered(x)));
});

test('authored witness dedicated budget accepts full legal tables without widening stem JSON',async()=>{
 const {authoredWitnessJson}=await import('../authored_witness.ts');const {manifestJson,STEM_UPLOAD_LIMITS}=await import('../stem_upload.ts');
 for(const ticks of [11520,15360,128000]){const w={schema:'bugu.sme.authored-timing-witness/v1',source_sha256:'a'.repeat(64),bank_sha256:'b'.repeat(64),timing_sha256:'c'.repeat(64),tempo_id:'0000000000000001',loop_ticks:ticks,loop_frames:384000,tick_frames:Array.from({length:ticks+1},(_,i)=>Math.floor(i*384000/ticks)),beats:[],bars:[]};assert.equal(authoredWitnessJson(bytes(w)).tick_frames.length,ticks+1);assert.throws(()=>manifestJson(bytes(w)));}
 assert.equal(STEM_UPLOAD_LIMITS.jsonNodes,2048);
});
test('authored witness rejects byte/node/array/depth excess and duplicate escaped keys',async()=>{
 const {authoredWitnessJson,AUTHORED_WITNESS_LIMITS:L}=await import('../authored_witness.ts');
 const x=fixture(),w=JSON.parse(rendered(x)['timing-witness.json']);
 for(const b of [Buffer.alloc(L.bytes+1,32),bytes({...w,loop_ticks:128001,tick_frames:Array(128002).fill(0)}),bytes({...w,beats:Array(4097).fill({tick:0,frame:0,ordinal:0})}),bytes(Array(L.nodes+1).fill(0)),Buffer.from('[[[[[[0]]]]]]'),Buffer.from(JSON.stringify(w).replace('"loop_ticks":3840','"loop_ticks":3840,"loop_\\u0074icks":3840')),Buffer.from(JSON.stringify({...w,beats:[{tick:0,frame:0,ordinal:0}]}).replace('"ordinal":0','"ordinal":0,"ordinal":1'))])assert.throws(()=>authoredWitnessJson(b));
});

test('authored saved runtime handoff copies exact validated bundle bytes and refuses changed evidence',async()=>{
 const {mkdtemp,mkdir,writeFile,readFile,rename,symlink}=await import('node:fs/promises'),{tmpdir}=await import('node:os'),path=await import('node:path');
 const {scanTree}=await import('../safety.ts'),{packageAuthoredRuntimeBundle,readVerifiedAuthoredRuntimeBundle}=await import('../authored_runtime_export.ts');
 const root=await mkdtemp(path.join(tmpdir(),'authored-export-')),x=fixture(),f=rendered(x);
 const inputPath=path.join(root,'input'),bundlePath=path.join(root,'bundle'),renderPath=path.join(root,'render'),receiptPath=path.join(root,'receipt');
 for(const p of [inputPath,bundlePath,renderPath])await mkdir(p);
 for(const [n,b] of Object.entries({'project.toml':x.project,'author-spec.json':x.policy}))await writeFile(path.join(inputPath,n),b);
 for(const [n,b] of Object.entries(x.b))await writeFile(path.join(bundlePath,n),b);
 for(const [n,b] of Object.entries(f))await writeFile(path.join(renderPath,n),b);
 await writeFile(receiptPath,bytes(x.summary));
 const pin={publisher:{sha256:'a'.repeat(64)},runtime:{sha256:'b'.repeat(64)}};
 const e={draft:x.d,inputPath,inputSha256:(await scanTree(inputPath,20*1024*1024)).hash,bundlePath,bundleSha256:(await scanTree(bundlePath,20*1024*1024)).hash,renderPath,renderSha256:(await scanTree(renderPath,8*1024*1024)).hash,receiptPath,receiptSha256:sha256(bytes(x.summary)),tools:{publisherSha256:pin.publisher.sha256,runtimeSha256:pin.runtime.sha256}};
 const a={id:'saved',revision:2,sha256:sha256(f['output.wav']),bytes:f['output.wav'].length,authoredTiming:validateAuthoredBundle(x.summary,x.d,x.b,x.project,x.policy)};
 const output=path.join(root,'handoff.zip'),result=await packageAuthoredRuntimeBundle({evidence:e,artifact:a,revision:2,output,tools:pin});
 const zip=await readFile(output);assert.equal(result.sha256,sha256(zip));
 const entries={};let offset=0;while(zip.readUInt32LE(offset)===0x04034b50){const n=zip.readUInt16LE(offset+26),extra=zip.readUInt16LE(offset+28),size=zip.readUInt32LE(offset+18),name=zip.toString('utf8',offset+30,offset+30+n),start=offset+30+n+extra;entries[name]=zip.subarray(start,start+size);offset=start+size;}
 for(const [n,b] of Object.entries(x.b))assert.deepEqual(entries['bundle/'+n],b);
 const manifest=JSON.parse(entries['handoff.json']);assert.equal(manifest.schema,'bugu.sme.authored-runtime-handoff/v1');assert.equal(manifest.preview.sha256,a.sha256);assert.equal(manifest.tools.runtime.sha256,pin.runtime.sha256);assert.equal(manifest.bundle.scriptSha256,x.d.script_sha256);
 assert.equal(Object.keys(entries).length,Object.keys(x.b).length+3);assert.ok(!JSON.stringify(manifest).includes(root));for(const row of manifest.inventory)assert.equal(row.sha256,sha256(entries[row.path+(row.kind==='directory'?'/':'')]));
 await assert.rejects(()=>packageAuthoredRuntimeBundle({evidence:e,artifact:a,revision:2,output:path.join(root,'wrong.zip'),tools:{...pin,runtime:{sha256:'c'.repeat(64)}}}));
 await assert.rejects(()=>readVerifiedAuthoredRuntimeBundle(e,{...a,sha256:'0'.repeat(64)}));
 for(const [file,original] of [[path.join(bundlePath,'timing.json'),x.b['timing.json']],[path.join(renderPath,'report.json'),f['report.json']],[path.join(inputPath,'author-spec.json'),x.policy],[receiptPath,bytes(x.summary)]]){
   await writeFile(file,Buffer.from('changed'));await assert.rejects(()=>readVerifiedAuthoredRuntimeBundle(e,a));await writeFile(file,original);
 }
 await rename(path.join(bundlePath,'timing.json'),path.join(root,'timing-saved.json'));await symlink(path.join(root,'timing-saved.json'),path.join(bundlePath,'timing.json'));await assert.rejects(()=>readVerifiedAuthoredRuntimeBundle(e,a));
 await rename(path.join(bundlePath,'timing.json'),path.join(root,'timing-link'));await rename(path.join(root,'timing-saved.json'),path.join(bundlePath,'timing.json'));
 await writeFile(path.join(bundlePath,'unapproved'),Buffer.from('x'));await assert.rejects(()=>readVerifiedAuthoredRuntimeBundle(e,a));
});
test('authored export binds complete current saved artifact, source, policy, receipt and symbolic script',async()=>{
 const {assertAuthoredRuntimeExportBinding,assertCurrentAuthoredRuntimeExport,AUTHORED_RUNTIME_SCHEMA}=await import('../authored_runtime_export.ts'),x=fixture();
 const d={...x.d,schema:'bugu.sme.web-draft/v3'},a={id:'a',revision:2,authoredTiming:validateAuthoredBundle(x.summary,x.d,x.b,x.project,x.policy)},s={id:'s',revision:2,draft:d,saved:true,actionCount:0,artifact:a},op={kind:'build',status:'succeeded',receiptStatus:'persisted',sessionId:'s',artifact:a},req={expectedRevision:2,artifactId:'a',expectedSourceSha256:d.draft_sha256,expectedPolicySha256:d.policy_sha256};
 assertAuthoredRuntimeExportBinding(s,a,op,req);
 for(const bad of [{...s,saved:false},{...s,actionCount:1},{...s,draft:{...d,history_dirty:true}},{...s,artifact:{...a,sha256:'changed'}}])assert.throws(()=>assertAuthoredRuntimeExportBinding(bad,a,op,req));
 for(const bad of [{...op,receiptStatus:'failed'},{...op,kind:'draft-audition'},{...op,sessionId:'another'},{...op,artifact:{...a,bytes:0}}])assert.throws(()=>assertAuthoredRuntimeExportBinding(s,a,bad,req));
 for(const bad of [{...req,expectedRevision:3},{...req,expectedPolicySha256:'0'.repeat(64)}])assert.throws(()=>assertAuthoredRuntimeExportBinding(s,a,op,bad));
 const v={schema:AUTHORED_RUNTIME_SCHEMA,revision:2,artifactId:'a',sourceSha256:d.draft_sha256,routeBindingSha256:d.script_sha256},exp={...op,kind:'runtime-export',runtimeExport:v};assertCurrentAuthoredRuntimeExport(v,s,exp);
 for(const other of [{...s,revision:3},{...s,draft:{...d,script_sha256:'0'.repeat(64)}},{...s,draft:{...d,policy_sha256:'0'.repeat(64)}}])assert.throws(()=>assertCurrentAuthoredRuntimeExport(v,other,exp));
});
