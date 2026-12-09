import {fixedMeterFacts} from './fixed_meter.ts';
import {constantTempoFacts,isConstantTempoBpm,type ConstantTempoBpm} from './constant_tempo.ts';
/** Bounded sixteen-source intake. Native create-scene remains the media/quality authority. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {ApiError,absolute,assert,fields,hashString,readBounded,safeExisting,scanTree,sha256,writeFresh} from './safety.ts';

export const STEM_UPLOAD_LIMITS=Object.freeze({manifestBytes:64*1024,sourceBytes:16*1024*1024,uploadBytes:16*1024*1024+64*1024+12,jsonDepth:8,jsonNodes:2048});
export const STEM_UPLOAD_FILES=Object.freeze({recipe:'recipe.json',manifest:'stem-upload-manifest.json'});
export type StemUploadProfile='graph-v3'|'graph-cue-v3'|'graph-constant-tempo-v3'|'graph-fixed-meter-v3';
export type StemUploadManifest={schema:'bugu.sme.stem-upload/v1'|'bugu.sme.stem-upload/constant-tempo-v1'|'bugu.sme.stem-upload/fixed-meter-v1';profile:StemUploadProfile;bpm?:ConstantTempoBpm;bpm_unit?:'quarter';meter_numerator?:6;meter_denominator?:8;beat_groups?:[3,3];scenes:{name:string;stems:{name:string;filename:string;bytes:number;sha256:string;license:string}[]}[]};
export type StemUploadRecipe={schema:'bugu.sme.scene-recipe/v1'|'bugu.sme.scene-recipe/constant-tempo-v1'|'bugu.sme.scene-recipe/fixed-meter-v1';profile?:'bounded-directed-constant-tempo/v1'|'bounded-directed-fixed-meter/v1';bpm?:ConstantTempoBpm;bpm_unit?:'quarter';meter_numerator?:6;meter_denominator?:8;beat_groups?:[3,3];generation:1;project_name:'UploadedProject';timing:{sample_rate_hz:48000;channels:1;loop_start:0;loop_end:number;entry_frame:0;exit_frame:number;fade_frames:6000;render_quantum:256};preview_preset:'two-cycles-v1';scenes:{name:string;stems:{name:string;path:string;license:string}[]}[]};
export type StemUploadSource={path:string;data:Buffer;bytes:number;sha256:string;scene:string;stem:string;filename:string;license:string};
export type ParsedStemUpload={profile:StemUploadProfile;manifest:StemUploadManifest;recipe:StemUploadRecipe;sources:StemUploadSource[];sha256:string;bytes:number;sourceBytes:number};
type CapturedFile={path:string;data:Buffer;sha256:string};
const snapshots=new WeakMap<ParsedStemUpload,{files:CapturedFile[];bytes:number}>();
function valid(ok:unknown,message:string):asserts ok {assert(ok,'invalid_stem_upload',message);}

/** Bound depth/nodes and reject duplicate keys, including escaped aliases, before JSON.parse. */
export function manifestJson(bytes:Buffer):unknown {
 try {
  const text=new TextDecoder('utf-8',{fatal:true,ignoreBOM:true}).decode(bytes);let i=0,nodes=0;
  const node=()=>valid(++nodes<=STEM_UPLOAD_LIMITS.jsonNodes,'Stem manifest JSON node limit exceeded.');
  const ws=()=>{while(/[\x20\t\r\n]/.test(text[i]||'!'))i++;};
  function string():string {const start=i++;while(i<text.length){if(text[i]==='\\'){i+=2;continue;}if(text[i++]==='"')return JSON.parse(text.slice(start,i));}throw Error('Unterminated JSON string');}
  function value(depth:number):void {
   node();valid(depth<=STEM_UPLOAD_LIMITS.jsonDepth,'Stem manifest JSON nesting limit exceeded.');ws();
   if(text[i]==='{'){
    i++;ws();const keys=new Set<string>();if(text[i]==='}'){i++;return;}
    for(;;){ws();valid(text[i]==='"','Invalid manifest JSON key.');node();const key=string();valid(!keys.has(key),'Duplicate manifest JSON key.');keys.add(key);ws();valid(text[i++]===':','Invalid manifest JSON object.');value(depth+1);ws();if(text[i]==='}'){i++;return;}valid(text[i++]===',','Invalid manifest JSON object.');}
   }else if(text[i]==='['){
    i++;ws();if(text[i]===']'){i++;return;}
    for(;;){value(depth+1);ws();if(text[i]===']'){i++;return;}valid(text[i++]===',','Invalid manifest JSON array.');}
   }else if(text[i]==='"')string();
   else {const m=/^(?:true|false|null|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?)/.exec(text.slice(i));valid(m,'Invalid manifest JSON value.');i+=m[0].length;}
  }
  value(0);ws();valid(i===text.length,'Trailing manifest JSON data.');return JSON.parse(text);
 }catch(error){if(error instanceof ApiError)throw error;throw new ApiError(400,'invalid_stem_upload','Malformed UTF-8 or JSON stem manifest.');}
}
function identifier(value:unknown):string {valid(typeof value==='string'&&/^[A-Za-z][A-Za-z0-9_-]{0,31}$/.test(value),'Scene and stem names must be ASCII identifiers of at most 32 characters.');return value;}
function textField(value:unknown,limit:number):value is string {return typeof value==='string'&&value.length>0&&Buffer.byteLength(value,'utf8')<=limit&&!/\p{Cc}/u.test(value)&&Buffer.from(value,'utf8').toString('utf8')===value;}

/** BUGUSTM1 + uint32LE manifest length + UTF-8 manifest + exact scene/stem-order bytes. */
export function parseStemUpload(bytes:Buffer):ParsedStemUpload {
 valid(Buffer.isBuffer(bytes)&&bytes.length>=12&&bytes.length<=STEM_UPLOAD_LIMITS.uploadBytes,'Stem upload byte limit exceeded.');
 valid(bytes.subarray(0,8).equals(Buffer.from('BUGUSTM1','ascii')),'Unsupported stem upload signature.');
 const manifestLength=bytes.readUInt32LE(8);valid(manifestLength>0&&manifestLength<=STEM_UPLOAD_LIMITS.manifestBytes,'Stem manifest byte limit exceeded.');
 valid(12+manifestLength<=bytes.length,'Stem manifest was truncated.');
 const manifestBytes=bytes.subarray(12,12+manifestLength),m=fields(manifestJson(manifestBytes),['schema','profile','scenes'],['bpm','bpm_unit','meter_numerator','meter_denominator','beat_groups']);
 const tempo=m.profile==='graph-constant-tempo-v3',meter=m.profile==='graph-fixed-meter-v3';
 const meterFields=['bpm_unit','meter_numerator','meter_denominator','beat_groups'];
 valid(meter?m.schema==='bugu.sme.stem-upload/fixed-meter-v1'&&m.bpm===120&&m.bpm_unit==='quarter'&&m.meter_numerator===6&&m.meter_denominator===8&&Array.isArray(m.beat_groups)&&m.beat_groups.length===2&&m.beat_groups.every(n=>n===3):meterFields.every(k=>!Object.hasOwn(m,k)),'Unsupported fixed meter or legacy profile extension.');
 valid(meter|| (tempo?m.schema==='bugu.sme.stem-upload/constant-tempo-v1'&&isConstantTempoBpm(m.bpm):m.schema==='bugu.sme.stem-upload/v1'&&(m.profile==='graph-v3'||m.profile==='graph-cue-v3')&&!Object.hasOwn(m,'bpm')),'Unsupported stem creation profile or BPM.');
 const timing=meter?fixedMeterFacts():tempo?constantTempoFacts(m.bpm as ConstantTempoBpm):null;
 const meterWire=meter?{bpm_unit:'quarter' as const,meter_numerator:6 as const,meter_denominator:8 as const,beat_groups:[3,3] as [3,3]}:{};
 valid(Array.isArray(m.scenes)&&m.scenes.length===4,'Exactly four scenes are required.');
 const sceneNames=new Set<string>(),sources:StemUploadSource[]=[];let cursor=12+manifestLength,sourceBytes=0;
 const scenes:StemUploadManifest['scenes']=m.scenes.map(value=>{
  const scene=fields(value,['name','stems']),name=identifier(scene.name);valid(!sceneNames.has(name),'Duplicate scene name.');sceneNames.add(name);
  valid(Array.isArray(scene.stems)&&scene.stems.length===4,'Exactly four stems per scene are required.');const stemNames=new Set<string>();
  const stems=scene.stems.map(value=>{
   const stem=fields(value,['name','filename','bytes','sha256','license']),stemName=identifier(stem.name);valid(!stemNames.has(stemName),'Duplicate stem name within a scene.');stemNames.add(stemName);
   valid(textField(stem.filename,255)&&!/^[.]{1,2}$/.test(stem.filename)&&!/[\\/]/.test(stem.filename)&&/\.wav$/i.test(stem.filename),'A bounded, control-free WAV source basename is required.');
   valid(textField(stem.license,1024)&&stem.license===stem.license.trim(),'A nonempty, trimmed, control-free license declaration is required for every source.');
   valid(Number.isSafeInteger(stem.bytes)&&Number(stem.bytes)>=12,'A positive WAV source byte count is required.');const size=Number(stem.bytes),hash=hashString(stem.sha256);
   sourceBytes+=size;valid(sourceBytes<=STEM_UPLOAD_LIMITS.sourceBytes,'Source media exceeds the 16 MiB aggregate limit.');valid(cursor+size<=bytes.length,'Stem source bytes were truncated.');
   const source=bytes.subarray(cursor,cursor+size);valid(sha256(source)===hash,'Stem source SHA-256 mismatch.');
   // Only the RIFF container envelope is checked here. No decoding, format repair or resampling.
   valid(source.subarray(0,4).equals(Buffer.from('RIFF'))&&source.subarray(8,12).equals(Buffer.from('WAVE'))&&source.readUInt32LE(4)===size-8,'Source must have an exact RIFF/WAVE envelope.');
   sources.push({path:`audio/source-${String(sources.length).padStart(2,'0')}.wav`,data:Buffer.from(source),bytes:size,sha256:hash,scene:name,stem:stemName,filename:stem.filename,license:stem.license});cursor+=size;
   return {name:stemName,filename:stem.filename,bytes:size,sha256:hash,license:stem.license};
  });return {name,stems};
 });
 valid(cursor===bytes.length,'Trailing stem upload bytes are forbidden.');
 const manifest:StemUploadManifest={schema:m.schema as StemUploadManifest['schema'],profile:m.profile as StemUploadProfile,...(timing?{bpm:timing.bpm}:{}),...meterWire,scenes};
 const recipe:StemUploadRecipe={schema:meter?'bugu.sme.scene-recipe/fixed-meter-v1':timing?'bugu.sme.scene-recipe/constant-tempo-v1':'bugu.sme.scene-recipe/v1',...(meter?{profile:'bounded-directed-fixed-meter/v1' as const,bpm:120 as const,...meterWire}:timing?{profile:'bounded-directed-constant-tempo/v1' as const,bpm:timing.bpm}:{}),generation:1,project_name:'UploadedProject',timing:{sample_rate_hz:48000,channels:1,loop_start:0,loop_end:timing?.loop_frames??384000,entry_frame:0,exit_frame:timing?.bar_frames??96000,fade_frames:6000,render_quantum:256},preview_preset:'two-cycles-v1',scenes:scenes.map((scene,i)=>({name:scene.name,stems:scene.stems.map((stem,j)=>({name:stem.name,path:sources[i*4+j].path,license:stem.license}))}))};
 const recipeBytes=Buffer.from(JSON.stringify(recipe)+'\n');valid(recipeBytes.length<=STEM_UPLOAD_LIMITS.manifestBytes,'Generated recipe exceeds the native byte limit.');
 const result:ParsedStemUpload={profile:manifest.profile,manifest,recipe,sources,sha256:sha256(bytes),bytes:bytes.length,sourceBytes};
 // Private, owned bytes prevent input/public-buffer or metadata mutation from changing capture.
 const files=[{path:STEM_UPLOAD_FILES.manifest,data:Buffer.from(manifestBytes)},{path:STEM_UPLOAD_FILES.recipe,data:recipeBytes},...sources.map(source=>({path:source.path,data:Buffer.from(source.data)}))].map(file=>({...file,sha256:sha256(file.data)}));
 snapshots.set(result,{files,bytes:files.reduce((sum,file)=>sum+file.data.length,0)});return result;
}

/** Create a fresh owned input root; never overwrite/delete. Partial captures remain on failure. */
export async function captureStemUpload(parsed:ParsedStemUpload,freshOutput:string,check=()=>{}):Promise<void> {
 const snapshot=snapshots.get(parsed);valid(snapshot,'Only a validated stem upload can be captured.');const root=absolute(freshOutput);
 check();await safeExisting(path.dirname(root),'directory');await fs.mkdir(root,{mode:0o700});await fs.mkdir(path.join(root,'audio'),{mode:0o700});
 for(const file of snapshot.files){check();await writeFresh(path.join(root,file.path),file.data);}
 for(const file of snapshot.files){check();valid(sha256(await readBounded(path.join(root,file.path),file.data.length))===file.sha256,'Captured stem input failed integrity verification.');}
 const tree=await scanTree(root,snapshot.bytes);valid(tree.bytes===snapshot.bytes&&tree.files===snapshot.files.length,'Captured stem input inventory mismatch.');check();
}
