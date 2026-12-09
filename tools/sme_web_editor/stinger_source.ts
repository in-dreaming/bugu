/** Explicit retained-source overlay contract. No source editor, upload or mixer. */
import {assert,fields,hashString} from './safety.ts';
export interface OverlayDefinition {schema:'bugu.sme.stinger-overlay-author/v1';stinger_id:string;source_path:string;audio_sha256:string;frames:number;sync:'immediate'|'next_beat'|'next_bar'}
export function overlayId(value:unknown):string {assert(typeof value==='string'&&/^[0-9a-f]{16}$/.test(value)&&value!=='0000000000000000','invalid_overlay','Stinger ID must be 16 lowercase hexadecimal digits and nonzero.');return value;}
export function overlaySync(value:unknown):OverlayDefinition['sync'] {assert(value==='immediate'||value==='next_beat'||value==='next_bar','invalid_overlay','Unsupported Stinger synchronization.');return value;}
export function triggerFrame(value:unknown):number {assert(Number.isSafeInteger(value)&&Number(value)>0&&Number(value)<1048576&&Number(value)%256===0,'invalid_overlay_trigger','Trigger frame must be a positive multiple of 256 below 1048576.');return Number(value);}
/** Flat JSON scanner preserves duplicate keys and rejects non-integer numeric lexemes. */
export function parseOverlayDefinition(input:unknown):OverlayDefinition {
 assert(typeof input==='string'&&Buffer.byteLength(input)>0&&Buffer.byteLength(input)<=4096,'invalid_overlay','Invalid Stinger definition size.');
 const token= /[\x20\t\r\n]*("(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*")[\x20\t\r\n]*:[\x20\t\r\n]*("(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"|0|[1-9][0-9]*)[\x20\t\r\n]*/y;
 let at=0;const data:Record<string,unknown>=Object.create(null);const ws=()=>{while(/[\x20\t\r\n]/.test(input[at]||'!'))at++;};
 ws();assert(input[at++]==='{','invalid_overlay','Expected Stinger JSON object.');
 for(let i=0;i<6;i++){token.lastIndex=at;const m=token.exec(input);assert(m,'invalid_overlay','Expected six typed Stinger fields.');at=token.lastIndex;const key=JSON.parse(m[1]);assert(!Object.hasOwn(data,key),'invalid_overlay','Duplicate Stinger field.');data[key]=JSON.parse(m[2]);assert(input[at++]===(i===5?'}':','),'invalid_overlay','Expected exactly six Stinger fields.');}
 ws();assert(at===input.length,'invalid_overlay','Unexpected Stinger definition content.');
 const d=fields(data,['schema','stinger_id','source_path','audio_sha256','frames','sync']);
 assert(d.schema==='bugu.sme.stinger-overlay-author/v1','invalid_overlay','Unsupported Stinger source schema.');
 assert(typeof d.source_path==='string'&&Buffer.byteLength(d.source_path)<=255&&d.source_path.endsWith('.wav')&&!d.source_path.startsWith('/')&&!/[\\:\x00-\x1f\x7f-\uffff]/.test(d.source_path)&&!d.source_path.split('/').some(p=>!p||p==='.'||p==='..'),'invalid_overlay','Expected a retained relative WAV path.');
 assert(Number.isSafeInteger(d.frames)&&Number(d.frames)>0&&Number(d.frames)<=48000,'invalid_overlay','Stinger must contain 1–48000 frames.');
 return {schema:d.schema,stinger_id:overlayId(d.stinger_id),source_path:d.source_path,audio_sha256:hashString(d.audio_sha256),frames:Number(d.frames),sync:overlaySync(d.sync)};
}
export function validateOverlayAudio(d:OverlayDefinition,wav:Buffer):void {
 assert(wav.length===44+d.frames*2&&wav.toString('ascii',0,4)==='RIFF'&&wav.readUInt32LE(4)===wav.length-8&&wav.toString('ascii',8,12)==='WAVE'&&wav.toString('ascii',12,16)==='fmt '&&wav.readUInt32LE(16)===16&&wav.readUInt16LE(20)===1&&wav.readUInt16LE(22)===1&&wav.readUInt32LE(24)===48000&&wav.readUInt32LE(28)===96000&&wav.readUInt16LE(32)===2&&wav.readUInt16LE(34)===16&&wav.toString('ascii',36,40)==='data'&&wav.readUInt32LE(40)===d.frames*2,'invalid_overlay_audio','Stinger must be canonical PCM16 mono 48 kHz WAV.');
}
