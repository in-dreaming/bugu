import test from 'node:test';
import assert from 'node:assert/strict';
import {mkdtemp,mkdir,readFile,readdir,lstat,symlink,writeFile} from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import {parseStemUpload,captureStemUpload,STEM_UPLOAD_FILES,STEM_UPLOAD_LIMITS} from '../stem_upload.ts';
import {sha256} from '../safety.ts';

function wav(size=44,fill=0){const bytes=Buffer.alloc(size,fill);bytes.write('RIFF');bytes.writeUInt32LE(size-8,4);bytes.write('WAVE',8);return bytes;}
function packet(manifest,sources,raw){const json=raw??Buffer.from(JSON.stringify(manifest)),head=Buffer.alloc(12);head.write('BUGUSTM1');head.writeUInt32LE(json.length,8);return Buffer.concat([head,json,...sources]);}
function fixture(profile='graph-v3',size=44){
 const sources=Array.from({length:16},(_,i)=>wav(size,i)),manifest={schema:'bugu.sme.stem-upload/v1',profile,scenes:Array.from({length:4},(_,i)=>({name:`State${i}`,stems:Array.from({length:4},(_,j)=>({name:`Stem${j}`,filename:`音源-${i}-${j}.WAV`,bytes:sources[i*4+j].length,sha256:sha256(sources[i*4+j]),license:`Original recording owned by source ${i*4+j} author`}))}))};
 return {manifest,sources,upload(raw){return packet(manifest,sources,raw);}};
}
function first(f){return f.manifest.scenes[0].stems[0];}
function changeWave(f,mutate){mutate(f.sources[0]);first(f).sha256=sha256(f.sources[0]);}

test('both explicit graph profiles produce exact native recipe and ordered owned media',()=>{
 for(const profile of ['graph-v3','graph-cue-v3']){
  const f=fixture(profile),upload=f.upload(),parsed=parseStemUpload(upload);assert.equal(parsed.profile,profile);assert.deepEqual(parsed.manifest,f.manifest);assert.equal(parsed.sha256,sha256(upload));assert.equal(parsed.bytes,upload.length);assert.equal(parsed.sourceBytes,16*44);
  assert.deepEqual(parsed.recipe,{schema:'bugu.sme.scene-recipe/v1',generation:1,project_name:'UploadedProject',timing:{sample_rate_hz:48000,channels:1,loop_start:0,loop_end:384000,entry_frame:0,exit_frame:96000,fade_frames:6000,render_quantum:256},preview_preset:'two-cycles-v1',scenes:f.manifest.scenes.map((scene,i)=>({name:scene.name,stems:scene.stems.map((stem,j)=>({name:stem.name,path:`audio/source-${String(i*4+j).padStart(2,'0')}.wav`,license:stem.license}))}))});
  for(let i=0;i<16;i++){assert.deepEqual(parsed.sources[i].data,f.sources[i]);assert.equal(parsed.sources[i].path,parsed.recipe.scenes[Math.floor(i/4)].stems[i%4].path);assert.equal(parsed.sources[i].license,f.manifest.scenes[Math.floor(i/4)].stems[i%4].license);}
  upload.fill(0);for(let i=0;i<16;i++)assert.deepEqual(parsed.sources[i].data,f.sources[i]);
 }
});
test('duplicate display basenames and identical content are legal, with distinct generated paths',()=>{
 const f=fixture();for(let i=0;i<16;i++){f.sources[i]=f.sources[0];const stem=f.manifest.scenes[Math.floor(i/4)].stems[i%4];stem.filename='recording.wav';stem.sha256=sha256(f.sources[0]);}const p=parseStemUpload(f.upload());assert.equal(new Set(p.sources.map(x=>x.path)).size,16);assert.equal(new Set(p.sources.map(x=>x.sha256)).size,1);
});
test('rejects unsupported signature, manifest lengths, truncation, trailing data and upload overflow',()=>{
 const f=fixture(),bytes=f.upload(),badSignature=Buffer.from(bytes);badSignature[0]^=1;
 const zeroLength=Buffer.from(bytes);zeroLength.writeUInt32LE(0,8);const tooLong=Buffer.from(bytes);tooLong.writeUInt32LE(STEM_UPLOAD_LIMITS.manifestBytes+1,8);const missingManifest=Buffer.from(bytes);missingManifest.writeUInt32LE(bytes.length,8);
 for(const value of [new Uint8Array(bytes),Buffer.alloc(0),bytes.subarray(0,11),badSignature,zeroLength,tooLong,missingManifest,bytes.subarray(0,-1),Buffer.concat([bytes,Buffer.from('x')]),Buffer.alloc(STEM_UPLOAD_LIMITS.uploadBytes+1)])assert.throws(()=>parseStemUpload(value));
});
test('strict shape rejects extra or missing fields, unknown profiles and non-four-by-four assignments',()=>{
 const mutations=[m=>m.schema='bugu.sme.stem-upload/v2',m=>m.profile='recipe',m=>delete m.profile,m=>m.extra=true,m=>m.scenes=null,m=>m.scenes.pop(),m=>m.scenes.push(m.scenes[0]),m=>m.scenes[0].extra=true,m=>delete m.scenes[0].name,m=>m.scenes[0].stems.pop(),m=>m.scenes[0].stems.push(m.scenes[0].stems[0]),m=>m.scenes[0].stems[0].path='../payload.wav',m=>delete m.scenes[0].stems[0].license];
 for(const mutate of mutations){const f=fixture();mutate(f.manifest);assert.throws(()=>parseStemUpload(f.upload()));}
});
test('native identifiers reject duplicate assignments and unsafe, Unicode, numeric or oversized names',()=>{
 for(const value of ['',null,4,'1state','a/b','a\\b','a b','a\n','音源','A'.repeat(33)])for(const scope of ['scene','stem']){const f=fixture();if(scope==='scene')f.manifest.scenes[0].name=value;else first(f).name=value;assert.throws(()=>parseStemUpload(f.upload()));}
 const duplicateScene=fixture();duplicateScene.manifest.scenes[1].name=duplicateScene.manifest.scenes[0].name;assert.throws(()=>parseStemUpload(duplicateScene.upload()));const duplicateStem=fixture();duplicateStem.manifest.scenes[0].stems[1].name=first(duplicateStem).name;assert.throws(()=>parseStemUpload(duplicateStem.upload()));
 const boundary=fixture();boundary.manifest.scenes[0].name='A'+'_'.repeat(31);first(boundary).name='Z'+'-'.repeat(31);assert.doesNotThrow(()=>parseStemUpload(boundary.upload()));
});
test('filenames are bounded display-only WAV basenames, including well-formed Unicode',()=>{
 for(const value of ['',null,'../a.wav','a/b.wav','a\\b.wav','a\0.wav','a\u0085.wav','a.wav\n','a.mp3','.','..','a'.repeat(252)+'.wav','音'.repeat(84)+'.wav','\ud800.wav']){const f=fixture();first(f).filename=value;assert.throws(()=>parseStemUpload(f.upload()));}
 const f=fixture();first(f).filename='音'.repeat(83)+'ab.WaV';assert.equal(Buffer.byteLength(first(f).filename),255);assert.equal(parseStemUpload(f.upload()).sources[0].filename,first(f).filename);
});
test('each license is explicit, trimmed, well-formed, control-free and at most 1024 UTF-8 bytes',()=>{
 for(const value of ['',null,' ',' owner','owner ','owner\nclaim','owner\tclaim','owner\u007fclaim','owner\u0085claim','\ud800','x'.repeat(1025),'许'.repeat(342)]){const f=fixture();first(f).license=value;assert.throws(()=>parseStemUpload(f.upload()));}
 const f=fixture();first(f).license='许'.repeat(341)+'x';assert.equal(Buffer.byteLength(first(f).license),1024);assert.equal(parseStemUpload(f.upload()).recipe.scenes[0].stems[0].license,first(f).license);
});
test('byte counts and SHA-256 are exact and cannot reassign or alter content',()=>{
 for(const value of [0,-1,11,44.5,'44',null,Number.MAX_SAFE_INTEGER+1]){const f=fixture();first(f).bytes=value;assert.throws(()=>parseStemUpload(f.upload()));}
 for(const value of ['',null,'F'.repeat(64),'0'.repeat(64),'f'.repeat(63)]){const f=fixture();first(f).sha256=value;assert.throws(()=>parseStemUpload(f.upload()));}
 const f=fixture();f.sources[0][20]^=1;assert.throws(()=>parseStemUpload(f.upload()),/SHA-256/);const g=fixture();[g.sources[0],g.sources[1]]=[g.sources[1],g.sources[0]];assert.throws(()=>parseStemUpload(g.upload()),/SHA-256/);
});
test('only RIFF/WAVE envelope is admitted; native owns codec, channels, frames and quality',()=>{
 for(const mutate of [b=>b.write('RIFX'),b=>b.write('AIFF',8),b=>b[0]|=0x80,b=>b[8]|=0x80,b=>b.writeUInt32LE(b.length-9,4)]){const f=fixture();changeWave(f,mutate);assert.throws(()=>parseStemUpload(f.upload()),/RIFF\/WAVE/);}
 // Deliberately not decoded here: this test envelope is not a native-qualified WAV.
 const f=fixture('graph-v3',12);assert.doesNotThrow(()=>parseStemUpload(f.upload()));
});
test('strict JSON rejects duplicate or escaped keys, bad UTF-8, lone syntax, BOM and deep or wide structures',()=>{
 const f=fixture();for(const text of ['{"schema":1,"schema":2}','{"schema":1,"\\u0073chema":2}','{"scenes":[{"name":"a","name":"b"}]}','{"x":1,}','{"x":"\\q"}','{"x":"unterminated}', '{} {}','['.repeat(10)+'0'+']'.repeat(10),'['+'0,'.repeat(STEM_UPLOAD_LIMITS.jsonNodes)+'0]','{"x":01}','\ufeff{}'])assert.throws(()=>parseStemUpload(f.upload(Buffer.from(text))));
 for(const raw of [Buffer.from([0xff]),Buffer.from([0xc0,0xaf]),Buffer.from([0xed,0xa0,0x80])])assert.throws(()=>parseStemUpload(f.upload(raw)),/UTF-8/);
 assert.throws(()=>parseStemUpload(f.upload(Buffer.from('['.repeat(10)+'0'+']'.repeat(10)))),/nesting limit/);assert.throws(()=>parseStemUpload(f.upload(Buffer.from('['+'0,'.repeat(STEM_UPLOAD_LIMITS.jsonNodes)+'0]'))),/node limit/);
});
test('manifest byte cap is checked before decode, and exact cap whitespace is retained',async()=>{
 const f=fixture(),raw=Buffer.from(JSON.stringify(f.manifest)),padded=Buffer.concat([raw,Buffer.alloc(STEM_UPLOAD_LIMITS.manifestBytes-raw.length,0x20)]),p=parseStemUpload(f.upload(padded)),base=await mkdtemp(path.join(os.tmpdir(),'stem-manifest-')),dest=path.join(base,'inputs');await captureStemUpload(p,dest);assert.deepEqual(await readFile(path.join(dest,STEM_UPLOAD_FILES.manifest)),padded);
 assert.throws(()=>parseStemUpload(f.upload(Buffer.alloc(STEM_UPLOAD_LIMITS.manifestBytes+1,0xff))),/manifest byte limit/);
});
test('aggregate source cap accepts exactly 16 MiB and rejects one additional byte',()=>{
 const f=fixture('graph-v3',STEM_UPLOAD_LIMITS.sourceBytes/16),manifest=Buffer.from(JSON.stringify(f.manifest)),padded=Buffer.concat([manifest,Buffer.alloc(STEM_UPLOAD_LIMITS.manifestBytes-manifest.length,0x20)]),maximum=f.upload(padded);assert.equal(maximum.length,STEM_UPLOAD_LIMITS.uploadBytes);assert.equal(parseStemUpload(maximum).sourceBytes,STEM_UPLOAD_LIMITS.sourceBytes);
 f.sources[15]=wav(f.sources[15].length+1);const stem=f.manifest.scenes[3].stems[3];stem.bytes=f.sources[15].length;stem.sha256=sha256(f.sources[15]);assert.throws(()=>parseStemUpload(f.upload()),/aggregate limit/);
});
test('capture retains exact raw metadata, recipe and source bytes without trusting mutable public fields',async()=>{
 const f=fixture(),raw=Buffer.from(' \n'+JSON.stringify(f.manifest)+'\t'),bytes=f.upload(raw),p=parseStemUpload(bytes),recipe=JSON.stringify(p.recipe)+'\n',base=await mkdtemp(path.join(os.tmpdir(),'stem-capture-')),dest=path.join(base,'input');
 bytes.fill(0);p.sources[0].data.fill(0);p.sources[0].path='../outside.wav';p.sources[0].sha256='0'.repeat(64);p.manifest.scenes[0].stems[0].license='mutated';p.recipe.scenes[0].stems[0].path='../outside';p.sourceBytes=0;p.profile='recipe';
 await captureStemUpload(p,dest);assert.deepEqual((await readdir(dest)).sort(),['audio',STEM_UPLOAD_FILES.recipe,STEM_UPLOAD_FILES.manifest].sort());assert.deepEqual(await readFile(path.join(dest,STEM_UPLOAD_FILES.manifest)),raw);assert.equal(await readFile(path.join(dest,STEM_UPLOAD_FILES.recipe),'utf8'),recipe);assert.equal((await readdir(path.join(dest,'audio'))).length,16);
 for(let i=0;i<16;i++)assert.deepEqual(await readFile(path.join(dest,`audio/source-${String(i).padStart(2,'0')}.wav`)),f.sources[i]);assert.equal((await lstat(dest)).mode&0o777,0o700);assert.equal((await lstat(path.join(dest,STEM_UPLOAD_FILES.recipe))).mode&0o777,0o600);
 await assert.rejects(captureStemUpload({...p},path.join(base,'forged')),/validated/);await assert.rejects(lstat(path.join(base,'forged')),{code:'ENOENT'});
});
test('capture rejects existing or symlink destinations and retains owned partial output on cancellation',async()=>{
 const p=parseStemUpload(fixture().upload()),base=await mkdtemp(path.join(os.tmpdir(),'stem-safety-')),existing=path.join(base,'existing');await mkdir(existing);await writeFile(path.join(existing,'sentinel'),'keep');await symlink(existing,path.join(base,'link'));
 await assert.rejects(captureStemUpload(p,existing),{code:'EEXIST'});await assert.rejects(captureStemUpload(p,path.join(base,'link','child')),/Symlink/);await assert.rejects(captureStemUpload(p,path.join(base,'link')),{code:'EEXIST'});await assert.rejects(captureStemUpload(p,base+'/../escape'),/dot components/);
 let checks=0;const partial=path.join(base,'partial');await assert.rejects(captureStemUpload(p,partial,()=>{if(++checks===3)throw Error('cancel');}),/cancel/);assert.equal(await readFile(path.join(existing,'sentinel'),'utf8'),'keep');assert.ok((await readdir(partial)).includes(STEM_UPLOAD_FILES.manifest));await assert.rejects(lstat(path.join(partial,STEM_UPLOAD_FILES.recipe)),{code:'ENOENT'});
});
