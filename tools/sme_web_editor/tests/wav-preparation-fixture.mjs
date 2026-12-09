/** SYNTHETIC trusted-native protocol fixture. Never evidence of native DSP correctness. */
import path from 'node:path';
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import {mkdir,writeFile,readFile,realpath} from 'node:fs/promises';
import {fileURLToPath} from 'node:url';
import {sha256} from '../safety.ts';
import {fixtureDirectory} from './test-helpers.mjs';
export function canonicalWav(frames=384000){const wav=Buffer.alloc(frames*2+44);wav.write('RIFF');wav.writeUInt32LE(frames*2+36,4);wav.write('WAVEfmt ',8);wav.writeUInt32LE(16,16);wav.writeUInt16LE(1,20);wav.writeUInt16LE(1,22);wav.writeUInt32LE(48000,24);wav.writeUInt32LE(96000,28);wav.writeUInt16LE(2,32);wav.writeUInt16LE(16,34);wav.write('data',36);wav.writeUInt32LE(frames*2,40);return wav;}
export function preparationFixture(patch={}){
 const original=canonicalWav(),request={schema:'bugu.sme.wav-preparation-request/v1',profile:'mono48k-eight-second/v1',filename:'original.wav',license:'Synthetic unit fixture only',original_bytes:original.length,original_sha256:sha256(original),start_frame_48k:0,channel_policy:'mono_or_stereo_mean/v1',quantization:'pcm16_symmetric32767_rne/v1',acknowledged:true,...patch};const requestBytes=Buffer.from(JSON.stringify(request)),header=Buffer.alloc(12);header.write('BUGUWAV1');header.writeUInt32LE(requestBytes.length,8);return {original,request,requestBytes,upload:Buffer.concat([header,requestBytes,original])};
}
export function nativeFixture(requestBytes,original){const request=JSON.parse(requestBytes),tempo=request.schema==='bugu.sme.wav-preparation-request/constant-tempo-v1',frames=tempo?({120:384000,125:368640,128:360000,144:320000,150:307200})[request.bpm]:384000,start=request.start_frame_48k,end=start+frames,wav=canonicalWav(frames),hash='a'.repeat(64),manifest=Buffer.from(JSON.stringify({schema:tempo?'bugu.sme.wav-preparation-manifest/constant-tempo-v1':'bugu.sme.wav-preparation-manifest/v1',profile:request.profile,request_sha256:sha256(requestBytes),request_bytes:requestBytes.length,request,original:{filename:request.filename,license:request.license,rights_verified:false,bytes:original.length,sha256:sha256(original),container:'riff-wave-le',encoding:'pcm_integer',bits_per_sample:16,valid_bits_per_sample:16,sample_rate_hz:48000,channels:1,channel_mask:4,frames:384000,fact_present:false,metadata_policy:'fmt_data_optional_exact_fact_only/v1'},normalized:{sample_rate_hz:48000,channels:1,channel_mask:4,frames:384000,samples:384000,interleaved_f32le_sha256:hash,src_algorithm:'SBC1',src_algorithm_id:1396851505,src_version:1,src_kernel_sha256:hash,src_bypass:true},selection:{start_frame:start,end_frame:end,frames,excluded_prefix:{start_frame:0,end_frame:start,frames:start},excluded_suffix:{start_frame:end,end_frame:384000,frames:384000-end},channel_operation:'mono_copy_f32/v1',mono_f32le_sha256:hash},prepared:{filename:'prepared.wav',bytes:wav.length,sha256:sha256(wav),container:'canonical_riff_wave_pcm16/v1',sample_rate_hz:48000,channels:1,channel_mask:4,frames,bits_per_sample:16,pcm16le_bytes:frames*2,pcm16le_sha256:sha256(wav.subarray(44)),decoded_f32le_sha256:hash,quantization:request.quantization},scope:{lossless:false,original_retained_separately:true,preparation_provenance:'separate_package_not_project_portable_zip',musical_quality_gates_passed:false,clipping:false,gain:false,dither:false,padding:false,automatic_silence_trim:false}}));
 return {wav,manifest,result(action){return Buffer.from(JSON.stringify({schema:tempo?'bugu.sme.wav-preparation-result/constant-tempo-v1':'bugu.sme.wav-preparation-result/v1',action,verified:true,request_sha256:sha256(requestBytes),original_sha256:sha256(original),prepared_sha256:sha256(wav),manifest_sha256:sha256(manifest),request_bytes:requestBytes.length,original_bytes:original.length,prepared_bytes:wav.length,manifest_bytes:manifest.length,prepared_frames:frames})+'\n');}};
}
export async function nativeHarness(mode='valid'){
 const root=path.resolve(await fixtureDirectory('wav-preparation-http')),callsFile=path.join(root,'calls.jsonl'),modeFile=path.join(root,'mode.txt');await writeFile(modeFile,mode);await writeFile(callsFile,'');
 const script=path.join(root,'synthetic.mjs');await writeFile(script,`import fs from 'node:fs/promises';import path from 'node:path';import {nativeFixture} from ${JSON.stringify(fileURLToPath(import.meta.url))};
const [action,requestPath,flag,output]=process.argv.slice(2),mode=await fs.readFile(${JSON.stringify(modeFile)},'utf8');
await fs.appendFile(${JSON.stringify(callsFile)},JSON.stringify({action,requestPath,flag,output,cwd:process.cwd(),home:process.env.HOME,tmp:process.env.TMPDIR})+'\\n');
if(mode==='slow')await new Promise(r=>setTimeout(r,350));
if(mode==='timeout')await new Promise(r=>setTimeout(r,30000));
if(mode==='verify-failure'&&action==='verify')process.exit(31);
const request=await fs.readFile(requestPath),original=await fs.readFile(path.join(path.dirname(requestPath),'original.wav')),f=nativeFixture(request,original);
if(action==='prepare'){await fs.mkdir(output);await fs.writeFile(path.join(output,'prepared.wav'),f.wav);await fs.writeFile(path.join(output,'manifest.json'),f.manifest);if(mode==='extra-output')await fs.writeFile(path.join(output,'extra'),'no');if(mode==='input-tamper')await fs.appendFile(requestPath,' ');}
if(action==='verify'&&mode==='packaging-failure')await fs.mkdir(path.join(process.cwd(),'preparation.zip'));
if(action==='verify'&&mode==='receipt-failure')await fs.mkdir(path.join(process.cwd(),'preparation-receipt.json'));
if(mode==='bad-result')process.stdout.write('{}');else process.stdout.write(f.result(action));
`);
 const launcher=path.join(root,'synthetic-native'),source=launcher+'.c';await writeFile(source,`#include <unistd.h>\n#include <stdlib.h>\nint main(int argc,char **argv){char **a=calloc(argc+2,sizeof(char*));a[0]=${JSON.stringify(await realpath(process.execPath))};a[1]=${JSON.stringify(script)};for(int i=1;i<argc;i++)a[i+1]=argv[i];execv(a[0],a);return 127;}\n`);const result=await promisify(execFile)('cc',[source,'-O0','-o',launcher]);await writeFile(launcher+'.compile.log',result.stdout+result.stderr);
 return {root,pin:{path:launcher,sha256:sha256(await readFile(launcher))},modeFile,callsFile,async calls(){return (await readFile(callsFile,'utf8')).trim().split('\n').filter(Boolean).map(JSON.parse);}};
}
