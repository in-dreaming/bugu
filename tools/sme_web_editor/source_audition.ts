/** Original-file audition, never a mix, rendered preview or Live admission. */
import path from 'node:path';
import {assert,readBounded,sha256} from './safety.ts';
import {readMediaCatalog} from './media_catalog.ts';
import type {DraftV3} from './contracts.ts';

export const SOURCE_AUDITION_LIMIT=1024*1024;
export function validateSourceAuditionWav(bytes:Buffer,frames=384000):void {
  assert([384000,368640,360000,320000,307200].includes(frames),'source_audition_unsupported','Unsupported immutable loop length.',422);
  // Deliberately narrower than the source waveform inspector. No decoder,
  // conversion, normalization or browser codec fallback is used here.
  assert(bytes.length===44+2*frames&&bytes.toString('latin1',0,4)==='RIFF'&&bytes.readUInt32LE(4)===36+2*frames&&
    bytes.toString('latin1',8,12)==='WAVE'&&bytes.toString('latin1',12,16)==='fmt '&&bytes.readUInt32LE(16)===16&&
    bytes.readUInt16LE(20)===1&&bytes.readUInt16LE(22)===1&&bytes.readUInt32LE(24)===48000&&bytes.readUInt32LE(28)===96000&&
    bytes.readUInt16LE(32)===2&&bytes.readUInt16LE(34)===16&&bytes.toString('latin1',36,40)==='data'&&bytes.readUInt32LE(40)===2*frames,
    'source_audition_unsupported','Original-source audition requires canonical mono 48 kHz PCM16 exact project-loop WAV; no conversion is performed.',422);
}
export async function readSourceAudition(root:string,draft:DraftV3,soundId:string,expectedFileSha256:string,check:()=>void=()=>{}):Promise<Buffer>{
  check();const catalog=await readMediaCatalog(root,draft,check),source=catalog.sources.find(row=>row.soundId===soundId);
  assert(source,'unknown_sound','Select a retained sound from the current verified media catalog.',404);
  assert(source.fileSha256===expectedFileSha256,'stale_source','The selected source file identity has changed.',409);
  assert(source.fileBytes<=SOURCE_AUDITION_LIMIT,'source_audition_unsupported','Original-source audition exceeds the one MiB limit.',422);
  check();const bytes=await readBounded(path.join(root,source.relativePath),SOURCE_AUDITION_LIMIT);check();
  assert(bytes.length===source.fileBytes&&sha256(bytes)===expectedFileSha256,'source_changed','The original source changed while being read.',409);
  validateSourceAuditionWav(bytes,draft.constant_tempo?.loop_frames??384000);return bytes;
}
