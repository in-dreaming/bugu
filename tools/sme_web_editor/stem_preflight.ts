import {fixedMeterFacts,isFixedMeter} from './fixed_meter.ts';
import {constantTempoFacts,isConstantTempo} from './constant_tempo.ts';
/** Receipt guards for genuine read-only native preparation. No audio parsing here. */
import type {StemCheckResult} from './contracts.ts';
import type {ParsedStemUpload} from './stem_upload.ts';
import {assert,fields,hashString,record,sha256} from './safety.ts';
export const STEM_CHECK_RECEIPT='stem-check-receipt.json';
const NATIVE_SCHEMA='bugu.sme.stem-preflight/v1';
export function stemRecipeHash(upload:ParsedStemUpload):string {return sha256(JSON.stringify(upload.recipe)+'\n');}
function valid(ok:unknown,message:string):asserts ok {assert(ok,'invalid_stem_preflight',message,422);}
export function validateStemPreflightReceipt(value:unknown,upload:ParsedStemUpload):Record<string,unknown> {
 const r=fields(value,['schema','scope','published','runtime_executed','recipe_sha256','project_sha256','spec_sha256','script_sha256','source_count','source_bytes','sources'],['constant_tempo','fixed_meter']);
 const meter=upload.profile==='graph-fixed-meter-v3';
 const tempo=meter||upload.recipe.bpm===undefined?undefined:constantTempoFacts(upload.recipe.bpm);
 valid(meter?isFixedMeter(r.fixed_meter):r.fixed_meter===undefined,'Native stem check fixed meter differs from selected profile.');
 valid(tempo?isConstantTempo(r.constant_tempo)&&r.constant_tempo.bpm===tempo.bpm:r.constant_tempo===undefined,'Native stem check timing differs from selected immutable profile.');
 valid(r.schema===(meter?'bugu.sme.stem-preflight/fixed-meter-v1':tempo?'bugu.sme.stem-preflight/constant-tempo-v1':NATIVE_SCHEMA)&&r.scope===(meter?'fixed_meter_inputs_not_published':tempo?'constant_tempo_inputs_not_published':'fixed_scene_inputs_not_published')&&r.published===false&&r.runtime_executed===false,'Native stem check must explicitly exclude publication and runtime execution.');
 valid(hashString(r.recipe_sha256)===stemRecipeHash(upload)&&r.source_count===16&&r.source_bytes===upload.sourceBytes,'Native stem check differs from the exact captured recipe or media size.');
 for(const key of ['project_sha256','spec_sha256','script_sha256'])hashString(r[key]);
 valid(Array.isArray(r.sources)&&r.sources.length===16,'Native stem check must bind all sixteen sources.');
 for(const [index,value] of r.sources.entries()){
  const source=upload.sources[index],s=fields(value,['scene_index','stem_index','scene','stem','sound','original_path','path','bytes','sha256','sample_rate_hz','channels','source_frames']);
  valid(s.scene_index===Math.floor(index/4)&&s.stem_index===index%4&&s.scene===source.scene&&s.stem===source.stem&&s.sound===`sound-${index}-${source.stem}`&&s.original_path===source.path&&s.path===`audio/stem-${index}-${source.stem}.wav`&&s.bytes===source.bytes&&hashString(s.sha256)===source.sha256,'Native stem check moved or changed a selected source.');
  valid(s.sample_rate_hz===48000&&s.channels===1&&s.source_frames===(meter?fixedMeterFacts().loop_frames:tempo?.loop_frames??384000),'Native stem check does not prove the required fixed source profile.');
 }
 return r;
}
export function passedStemCheck(upload:ParsedStemUpload):StemCheckResult {
 return {schema:'bugu.sme.web-stem-check/v1',status:'passed',archiveSha256:upload.sha256,recipeSha256:stemRecipeHash(upload),sourceCount:16,sourceBytes:upload.sourceBytes};
}
export function parseStemCheckResult(value:unknown,upload:ParsedStemUpload):StemCheckResult {
 const r=fields(value,['schema','status','archiveSha256','recipeSha256','sourceCount','sourceBytes'],['issue']);
 valid(r.schema==='bugu.sme.web-stem-check/v1'&&(r.status==='passed'||r.status==='failed')&&hashString(r.archiveSha256)===upload.sha256&&hashString(r.recipeSha256)===stemRecipeHash(upload)&&r.sourceCount===16&&r.sourceBytes===upload.sourceBytes,'Stem check result lost its exact input identity.');
 if(r.status==='passed'){valid(r.issue===undefined,'Passed check cannot carry a rejected source.');return passedStemCheck(upload);}
 const issue=fields(r.issue,['code','message'],['field','sceneIndex','stemIndex']);
 valid(typeof issue.code==='string'&&/^[A-Za-z][A-Za-z0-9_.-]{0,127}$/.test(issue.code)&&typeof issue.message==='string'&&Buffer.byteLength(issue.message)<=2048&&!/[\x00-\x1f\x7f]/.test(issue.message),'Invalid stem rejection diagnostic.');
 if(issue.field!==undefined)valid(typeof issue.field==='string'&&issue.field.length>0&&issue.field.length<=256&&!/[\x00-\x1f\x7f]/.test(issue.field),'Invalid native diagnostic field.');
 const field=typeof issue.field==='string'?/^scenes\[([0-3])\]\.stems\[([0-3])\]\.path$/.exec(issue.field):null;
 if(field)valid(issue.sceneIndex===Number(field[1])&&issue.stemIndex===Number(field[2]),'Native source location differs from the displayed assignment.');
 else valid(issue.sceneIndex===undefined&&issue.stemIndex===undefined,'Global native failures cannot invent a source location.');
 return {...passedStemCheck(upload),status:'failed',issue:issue as StemCheckResult['issue']};
}
/** Recognize only the dedicated native check rejection. Process errors, malformed
 * diagnostics and unconfirmed custody are not rewritten as ordinary bad media. */
export function rejectedStemCheck(value:unknown,upload:ParsedStemUpload):StemCheckResult {
 const report=record(value);valid(report.schema_version===1&&report.command==='check-scene'&&report.success===false&&Array.isArray(report.outputs)&&report.outputs.length===0,'Expected an explicit native check rejection with no outputs.');
 valid(Array.isArray(report.diagnostics)&&report.diagnostics.length>=1&&report.diagnostics.length<=32,'Missing native check diagnostics.');
 const diagnostic=report.diagnostics.map(record).find(d=>d.code==='scene.StemPreflightRejected'&&d.severity==='error');valid(diagnostic,'No native stem rejection was returned.');
 const args=record(diagnostic.args);valid(typeof args.reason==='string'&&/^[A-Za-z][A-Za-z0-9_.-]{0,127}$/.test(args.reason),'Invalid native rejection reason.');
 valid(args.operation==='open','Only a completed read-only input rejection may be classified as rejected media.');
 const publication=record(args.publication);valid(publication.payload_published===false&&publication.container_retained===false&&publication.container_location==='none'&&publication.payload_cleanup==='not_needed','Native check reported publication custody.');
 valid(typeof args.field==='string'&&args.field.length<=256&&!/[\x00-\x1f\x7f]/.test(args.field),'Invalid native rejection field.');
 const slot=/^scenes\[([0-3])\]\.stems\[([0-3])\]\.path$/.exec(args.field);
 let message=`原生音源检查未通过：${args.reason}。需要 48 kHz、单声道、${upload.recipe.timing.loop_end} 帧的受支持 WAV；未开始发布。`;
 if(args.media!==undefined){const media=fields(args.media,['sample_rate_hz','channels','source_frames']);for(const key of ['sample_rate_hz','channels','source_frames'])valid(Number.isSafeInteger(media[key])&&Number(media[key])>=0,'Invalid native media facts.');message+=` 实际：${media.sample_rate_hz} Hz、${media.channels} 声道、${media.source_frames} 帧。`;}
 return parseStemCheckResult({...passedStemCheck(upload),status:'failed',issue:{code:args.reason,message,...(args.field?{field:args.field}:{}),...(slot?{sceneIndex:Number(slot[1]),stemIndex:Number(slot[2])}:{})}},upload);
}
