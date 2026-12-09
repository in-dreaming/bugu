/** Synthetic receipt-boundary tests, never native audio evidence. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {parseStemUpload} from '../stem_upload.ts';
import {sha256} from '../safety.ts';
import {validateStemPreflightReceipt,stemRecipeHash,passedStemCheck,parseStemCheckResult,rejectedStemCheck} from '../stem_preflight.ts';
function fixture(){
 const wav=Buffer.alloc(44);wav.write('RIFF');wav.writeUInt32LE(36,4);wav.write('WAVE',8);
 const manifest={schema:'bugu.sme.stem-upload/v1',profile:'graph-v3',scenes:Array.from({length:4},(_,i)=>({name:`Scene${i}`,stems:Array.from({length:4},(_,j)=>({name:`Stem${j}`,filename:`source-${i}-${j}.wav`,bytes:44,sha256:sha256(wav),license:'Unit test declaration only'}))}))};
 const json=Buffer.from(JSON.stringify(manifest)),head=Buffer.alloc(12);head.write('BUGUSTM1');head.writeUInt32LE(json.length,8);return parseStemUpload(Buffer.concat([head,json,...Array(16).fill(wav)]));
}
const upload=fixture(),h=n=>String(n).repeat(64);
function native(){return {schema:'bugu.sme.stem-preflight/v1',scope:'fixed_scene_inputs_not_published',published:false,runtime_executed:false,recipe_sha256:stemRecipeHash(upload),project_sha256:h(1),spec_sha256:h(2),script_sha256:h(3),source_count:16,source_bytes:upload.sourceBytes,sources:upload.sources.map((s,i)=>({scene_index:Math.floor(i/4),stem_index:i%4,scene:s.scene,stem:s.stem,sound:`sound-${i}-${s.stem}`,original_path:s.path,path:`audio/stem-${i}-${s.stem}.wav`,bytes:s.bytes,sha256:s.sha256,sample_rate_hz:48000,channels:1,source_frames:384000}))};}
function rejection(field='scenes[2].stems[1].path',reason='InvalidLoop'){return {schema_version:1,command:'check-scene',success:false,project_id:null,project_hash:null,outputs:[],diagnostics:[{code:'scene.StemPreflightRejected',severity:'error',args:{field,reason,operation:'open',publication:{container_retained:false,container_location:'none',container_mode_at_acquisition:null,payload_published:false,payload_cleanup:'not_needed'}}}]};}
test('native passed receipt binds exact recipe, all media and unpublished scope',()=>{
 const r=native();assert.deepEqual(validateStemPreflightReceipt(r,upload),r);assert.deepEqual(parseStemCheckResult(passedStemCheck(upload),upload),passedStemCheck(upload));
});
test('native passed receipt rejects counts, source bytes, publication, runtime and extra data',()=>{
 for(const patch of [{source_count:15},{source_bytes:upload.sourceBytes+1},{published:true},{runtime_executed:true},{scope:'published'},{extra:true},{recipe_sha256:h(4)}])assert.throws(()=>validateStemPreflightReceipt({...native(),...patch},upload));
});
test('every ordered native source identity and measured fixed profile is checked',()=>{
 for(const patch of [{scene_index:0},{stem_index:0},{scene:'Other'},{stem:'Other'},{sound:'sound-0-other'},{original_path:'../../wrong.wav'},{path:'audio/other.wav'},{bytes:45},{sha256:h(4)},{sample_rate_hz:44100},{channels:2},{source_frames:383999},{extra:true}]){const r=native();r.sources[9]={...r.sources[9],...patch};assert.throws(()=>validateStemPreflightReceipt(r,upload),JSON.stringify(patch));}
 for(const size of [0,15,17]){const r=native();r.sources=Array.from({length:size},(_,i)=>r.sources[i%16]);assert.throws(()=>validateStemPreflightReceipt(r,upload));}
});
test('dedicated native input rejection maps only its actual first failing slot',()=>{
 const r=rejectedStemCheck(rejection(),upload);assert.equal(r.status,'failed');assert.equal(r.issue.code,'InvalidLoop');assert.equal(r.issue.sceneIndex,2);assert.equal(r.issue.stemIndex,1);assert.equal(r.archiveSha256,upload.sha256);assert.match(r.issue.message,/未开始发布/);assert.doesNotMatch(r.issue.message,/实际/);
});
test('actual incompatible native media facts are shown without guessing missing facts',()=>{
 const input=rejection('scenes[2].stems[1].path','media_fixed_profile_mismatch');input.diagnostics[0].args.media={sample_rate_hz:96000,channels:1,source_frames:384000};const r=rejectedStemCheck(input,upload);assert.match(r.issue.message,/实际：96000 Hz、1 声道、384000 帧/);
 for(const patch of [{channels:-1},{source_frames:Infinity},{sample_rate_hz:'48000'},{extra:true}]){const bad=structuredClone(input);Object.assign(bad.diagnostics[0].args.media,patch);assert.throws(()=>rejectedStemCheck(bad,upload));}
});
test('global and out-of-profile fields never invent a slot',()=>{
 for(const field of ['project','project.platform.profile_hash','','scenes[5].stems[1].path']){const r=rejectedStemCheck(rejection(field,'SampleOutOfRange'),upload);assert.equal(r.issue.sceneIndex,undefined);assert.equal(r.issue.stemIndex,undefined);}
});
test('process/output/other-command diagnostics cannot masquerade as ordinary bad media',()=>{
 for(const edit of [r=>r.command='create-scene',r=>r.success=true,r=>r.outputs=['anything'],r=>r.diagnostics[0].code='scene.ProjectCreationRejected',r=>r.diagnostics[0].args.operation='write',r=>r.diagnostics[0].args.publication.payload_published=true,r=>r.diagnostics[0].args.publication.container_retained=true,r=>r.diagnostics=[]]){const r=rejection();edit(r);assert.throws(()=>rejectedStemCheck(r,upload));}
});
test('public passed/failed result cannot lose input identity or fabricate compatibility',()=>{
 const result=passedStemCheck(upload);
 for(const patch of [{archiveSha256:h(5)},{recipeSha256:h(5)},{sourceBytes:0},{sourceCount:15},{status:'unknown'},{issue:{code:'InvalidWav',message:'invalid'}}])assert.throws(()=>parseStemCheckResult({...result,...patch},upload));
 const failed=rejectedStemCheck(rejection(),upload);for(const patch of [{sceneIndex:0},{stemIndex:0},{field:'project'},{message:'bad\nmessage'},{code:'../../bad'}])assert.throws(()=>parseStemCheckResult({...failed,issue:{...failed.issue,...patch}},upload));
});

test('stem checker is an optional exact executable pin, never uploaded arguments',async()=>{
 const {parseStartupConfig}=await import('../config.ts');const pin={path:'/tmp/stem-check-tool',sha256:h('a')};
 const base={workRoot:'/tmp/stem-check-work',projects:[],executables:{author:pin,preview:pin,runtime:pin}};
 assert.equal(parseStartupConfig(base).executables.stemCheckV1,undefined);
 assert.deepEqual(parseStartupConfig({...base,executables:{...base.executables,stemCheckV1:pin}}).executables.stemCheckV1,pin);
 for(const change of [{argv:['check-scene']},{path:'relative'},{sha256:h('G')},{sha256:'a'},{environment:{PATH:'/tmp'}}])assert.throws(()=>parseStartupConfig({...base,executables:{...base.executables,stemCheckV1:{...pin,...change}}}));
});
