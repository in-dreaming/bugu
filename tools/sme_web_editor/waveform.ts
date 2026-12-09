/** Read-only source envelope. No browser decoder, resampling, gain, cue or mix inference. */
import {constants} from 'node:fs';
import * as fs from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {assert,safeExisting} from './safety.ts';
export const WAVEFORM_LIMITS=Object.freeze({fileBytes:20*1024*1024,buckets:1024,readBytes:64*1024,chunks:1024,timeoutMs:30_000});
export interface SourceEnvelope {fileSha256:string;fileBytes:number;sampleRate:number;channels:number;frames:number;sampleFormat:string;bucketFrames:number;peaks:{min:number;max:number}[]}
export async function readSourceEnvelope(file:string,signal:AbortSignal):Promise<SourceEnvelope>{
 const check=()=>assert(!signal.aborted,'waveform_cancelled','Source waveform reading was cancelled.',409);
 check();await safeExisting(file,'file');check();const handle=await fs.open(file,constants.O_RDONLY|constants.O_NOFOLLOW|constants.O_NONBLOCK);
 try{
  const before=await handle.stat({bigint:true});assert(before.isFile()&&before.size>=44n&&before.size<=BigInt(WAVEFORM_LIMITS.fileBytes),'waveform_file_limit','Source WAV must fit the existing 20 MiB input bound.',422);const size=Number(before.size);
  async function readAt(length:number,position:number):Promise<Buffer>{check();assert(position>=0&&length>=0&&position+length<=size,'invalid_waveform','Truncated WAV chunk.',422);const out=Buffer.alloc(length);let n=0;while(n<length){check();const r=await handle.read(out,n,length-n,position+n);assert(r.bytesRead>0,'source_changed','Audio changed while reading.',409);n+=r.bytesRead;}return out;}
  const header=await readAt(12,0);assert(header.toString('latin1',0,4)==='RIFF'&&header.toString('latin1',8,12)==='WAVE'&&header.readUInt32LE(4)+8===size,'unsupported_waveform','Only complete little-endian RIFF WAV sources are supported.',422);
  let fmt:Buffer|null=null,dataOffset=-1,dataBytes=0,offset=12,chunks=0;
  while(offset<size){assert(++chunks<=WAVEFORM_LIMITS.chunks,'waveform_chunk_limit','Too many WAV chunks.',422);const h=await readAt(8,offset);const tag=h.toString('latin1',0,4),length=h.readUInt32LE(4),end=offset+8+length,next=end+(length%2);assert(next<=size,'invalid_waveform','WAV chunk extends past the file.',422);
   if(tag==='fmt '){assert(fmt===null&&length>=16&&length<=40,'invalid_waveform','Invalid or duplicate WAV format.',422);fmt=await readAt(length,offset+8);}
   if(tag==='data'){assert(dataOffset<0&&length>0,'invalid_waveform','Invalid or duplicate WAV data.',422);dataOffset=offset+8;dataBytes=length;}
   offset=next;
  }
  assert(fmt!==null&&dataOffset>=0,'invalid_waveform','WAV format and sample data are required.',422);
  const format=fmt.readUInt16LE(0),channels=fmt.readUInt16LE(2),sampleRate=fmt.readUInt32LE(4),byteRate=fmt.readUInt32LE(8),align=fmt.readUInt16LE(12),bits=fmt.readUInt16LE(14);
  assert((format===1&&[8,16,24,32].includes(bits))||(format===3&&bits===32),'unsupported_waveform','Supported source display formats: PCM 8/16/24/32 or IEEE float32 WAV.',422);
  assert((fmt.length===16)||(fmt.length===18&&fmt.readUInt16LE(16)===0),'unsupported_waveform','Extended WAV format is not supported by this read-only display.',422);
  assert(channels>=1&&channels<=2&&sampleRate>=8000&&sampleRate<=192000&&align===channels*(bits/8)&&byteRate===sampleRate*align&&dataBytes%align===0,'invalid_waveform','Invalid or unsupported source channel/frame format.',422);
  const frames=dataBytes/align,bucketFrames=Math.ceil(frames/WAVEFORM_LIMITS.buckets),count=Math.ceil(frames/bucketFrames);assert(frames>0&&Number.isSafeInteger(frames),'invalid_waveform','No complete source frames.',422);
  const peaks=Array.from({length:count},()=>({min:Infinity,max:-Infinity}));const stride=bits/8,chunkFrames=Math.floor(WAVEFORM_LIMITS.readBytes/align);
  for(let first=0;first<frames;){check();const n=Math.min(chunkFrames,frames-first),bytes=await readAt(n*align,dataOffset+first*align);
   for(let j=0;j<n;j++){const bucket=peaks[Math.floor((first+j)/bucketFrames)];for(let c=0;c<channels;c++){const at=j*align+c*stride;const value=format===3?bytes.readFloatLE(at):bits===8?(bytes.readUInt8(at)-128)/128:bits===16?bytes.readInt16LE(at)/32768:bits===24?bytes.readIntLE(at,3)/8388608:bytes.readInt32LE(at)/2147483648;assert(Number.isFinite(value),'invalid_waveform_sample','Non-finite source PCM cannot be displayed.',422);bucket.min=Math.min(bucket.min,value);bucket.max=Math.max(bucket.max,value);}}
   first+=n;
  }
  const digest=createHash('sha256');for(let at=0;at<size;){const n=Math.min(WAVEFORM_LIMITS.readBytes,size-at);digest.update(await readAt(n,at));at+=n;}
  const after=await handle.stat({bigint:true});await safeExisting(file,'file');const named=await fs.lstat(file,{bigint:true});check();assert(before.dev===after.dev&&before.ino===after.ino&&before.size===after.size&&before.mtimeNs===after.mtimeNs&&before.ctimeNs===after.ctimeNs&&named.dev===after.dev&&named.ino===after.ino,'source_changed','Source audio changed while reading.',409);
  return {fileSha256:digest.digest('hex'),fileBytes:size,sampleRate,channels,frames,sampleFormat:format===3?'float32le':bits===8?'pcm_u8':`pcm_s${bits}le`,bucketFrames,peaks};
 }finally{await handle.close();}
}
