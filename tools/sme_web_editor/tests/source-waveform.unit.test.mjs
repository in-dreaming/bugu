import test from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import {createHash} from 'node:crypto';
import {readSourceEnvelope,WAVEFORM_LIMITS} from '../waveform.ts';
function wav(values,{bits=16,channels=1,rate=48000,float=false}={}){
 const stride=bits/8,data=Buffer.alloc(values.length*stride),b=Buffer.alloc(44+data.length+(data.length%2));
 for(let i=0;i<values.length;i++){const n=values[i],at=i*stride;if(float)b.writeFloatLE(n,44+at);else if(bits===8)b.writeUInt8(n,44+at);else b.writeIntLE(n,44+at,stride);}
 b.write('RIFF');b.writeUInt32LE(b.length-8,4);b.write('WAVEfmt ',8);b.writeUInt32LE(16,16);b.writeUInt16LE(float?3:1,20);b.writeUInt16LE(channels,22);b.writeUInt32LE(rate,24);b.writeUInt32LE(rate*channels*stride,28);b.writeUInt16LE(channels*stride,32);b.writeUInt16LE(bits,34);b.write('data',36);b.writeUInt32LE(data.length,40);return b;
}
async function fixture(t,bytes){const root=await fs.mkdtemp(path.join(os.tmpdir(),'bugu-source-wave-'));t.after(()=>fs.rm(root,{recursive:true,force:true}));const file=path.join(root,'source.wav');await fs.writeFile(file,bytes);return file;}
const read=(p,s=new AbortController().signal)=>readSourceEnvelope(p,s);
test('real PCM16 peaks cover every frame/channel and preserve full-file identity',async t=>{const values=[-32768,16384,0,32767,-8192,8192];const b=wav(values,{channels:2});const v=await read(await fixture(t,b));assert.equal(v.frames,3);assert.equal(v.channels,2);assert.equal(v.sampleRate,48000);assert.equal(v.sampleFormat,'pcm_s16le');assert.equal(v.fileSha256,createHash('sha256').update(b).digest('hex'));assert.deepEqual(v.peaks,[{min:-1,max:.5},{min:0,max:32767/32768},{min:-.25,max:.25}]);});
test('every supported integer width has exact signed/unsigned normalization',async t=>{for(const [bits,values,expected] of [[8,[0,128,255],[-1,0,127/128]],[24,[-8388608,0,8388607],[-1,0,8388607/8388608]],[32,[-2147483648,0,2147483647],[-1,0,2147483647/2147483648]]]){const v=await read(await fixture(t,wav(values,{bits})));assert.deepEqual(v.peaks,expected.map(n=>({min:n,max:n})));}});
test('float32 overrange is preserved, never clipped into a fake waveform',async t=>{const v=await read(await fixture(t,wav([-2.5,0,1.75],{bits:32,float:true})));assert.equal(v.sampleFormat,'float32le');assert.deepEqual(v.peaks,[{min:-2.5,max:-2.5},{min:0,max:0},{min:1.75,max:1.75}]);});
test('all samples contribute to bounded envelope including last partial bucket',async t=>{const values=Array.from({length:5003},(_,i)=>i===4999?-30000:i%32768),v=await read(await fixture(t,wav(values)));assert.equal(v.bucketFrames,5);assert.equal(v.peaks.length,1001);assert.equal(v.peaks[999].min,-30000/32768);assert.deepEqual(v.peaks.at(-1),{min:5000/32768,max:5002/32768});assert.ok(v.peaks.length<=1024);});
test('unknown RIFF chunk is hashed and skipped without treating bytes as PCM',async t=>{const base=wav([123,-123]);const extra=Buffer.from([74,85,78,75,3,0,0,0,255,0,123,0]);const b=Buffer.concat([base.subarray(0,12),extra,base.subarray(12)]);b.writeUInt32LE(b.length-8,4);const v=await read(await fixture(t,b));assert.deepEqual(v.peaks,[{min:123/32768,max:123/32768},{min:-123/32768,max:-123/32768}]);assert.equal(v.fileSha256,createHash('sha256').update(b).digest('hex'));});
test('malformed/truncated/duplicate/unsupported/nonfinite WAV fails closed',async t=>{
 const valid=wav([0,1]);const cases=[];
 let b=Buffer.from(valid);b.write('RIFX');cases.push(b);b=Buffer.from(valid);b.writeUInt32LE(0,4);cases.push(b);b=Buffer.from(valid);b.writeUInt16LE(3,22);cases.push(b);b=Buffer.from(valid);b.writeUInt32LE(1,28);cases.push(b);b=Buffer.from(valid);b.writeUInt16LE(65534,20);cases.push(b);b=Buffer.from(valid);b.writeUInt32LE(9999,40);cases.push(b);cases.push(wav([NaN],{bits:32,float:true}));cases.push(wav([Infinity],{bits:32,float:true}));
 b=Buffer.concat([valid,valid.subarray(36)]);b.writeUInt32LE(b.length-8,4);cases.push(b);
 for(const bytes of cases)await assert.rejects(read(await fixture(t,bytes)),e=>['invalid_waveform','unsupported_waveform','invalid_waveform_sample'].includes(e.code));
});
test('cancelled reads and symlinks cannot return an envelope',async t=>{const p=await fixture(t,wav([0,1]));const a=new AbortController();a.abort();await assert.rejects(read(p,a.signal),e=>e.code==='waveform_cancelled');const link=p+'.link';await fs.symlink(p,link);await assert.rejects(read(link),e=>e.code==='unsafe_path');});
test('existing source size cap is enforced before sample allocation',async t=>{const p=await fixture(t,wav([0,1]));await fs.truncate(p,WAVEFORM_LIMITS.fileBytes+1);await assert.rejects(read(p),e=>e.code==='waveform_file_limit');});

test('FourCC high bits cannot alias RIFF WAVE fmt or data',async t=>{for(const index of [0,8,12,36]){const b=wav([0,1]);b[index]|=0x80;await assert.rejects(read(await fixture(t,b)),e=>['invalid_waveform','unsupported_waveform'].includes(e.code));}});
test('in-flight cancellation releases reader and next request can complete',async t=>{
 const values=Array.from({length:400000},(_,i)=>(i%65536)-32768);const p=await fixture(t,wav(values));const a=new AbortController();const pending=read(p,a.signal);const timer=setTimeout(()=>a.abort(),2);try{await assert.rejects(pending,e=>e.code==='waveform_cancelled');}finally{clearTimeout(timer);}const next=await read(p);assert.equal(next.frames,values.length);assert.equal(next.peaks.length,1024);
 // No file descriptor for this temporary source remains after either outcome.
 if(process.platform==='linux'){const links=await fs.readdir('/proc/self/fd');for(const name of links){let target;try{target=await fs.readlink('/proc/self/fd/'+name);}catch{continue;}assert.notEqual(target,p);}}
});
