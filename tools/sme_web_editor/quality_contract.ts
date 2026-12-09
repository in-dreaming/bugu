import {isConstantTempo,type ConstantTempo} from './constant_tempo.ts';
/** Browser-safe, bounded projection. Numbers are stored native observations, not a new scan. */
import type {MediaCatalogSource} from './contracts.ts';
export interface QualityMetric {state:'measured'|'unavailable'|'silence'|'insufficient_duration'|'not_requested';value:number|null}
export interface QualityStageReview {
 available:boolean;stage:'normalized'|'decoded_encoded';verdict:'pass'|'warn'|'fail'|null;
 samplePeakDbfs:QualityMetric;truePeakDbtp:QualityMetric;rms:QualityMetric;dc:QualityMetric;lufs:QualityMetric;
 loop:{state:QualityMetric['state'];start:number|null;end:number|null;seamExcess:number|null;slopeExcess:number|null;dcDifference:number|null};
 completedMeasurements:number;warnings:number;failures:number;
}
export interface BuildQualitySound {
 soundId:string;nativeSoundId:string;relativePath:string;sourceSha256:string;sourceBytes:number;sourceQuality:'not_reported';assignments:MediaCatalogSource['assignments'];
 storage:'resident'|'streaming';authoredStorageDecision:null;frames:number;channels:number;normalizedSha256:string;mediaSha256:string;blobBytes:number;chunkCount:number;seekEntryCount:number;
 codec:{kind:string;version:number;preSkip:number;endTrim:number};
 import:{available:boolean;sourceSampleRate:number|null;targetSampleRate:number|null;srcAlgorithm:number|null;srcVersion:number|null;bypass:boolean|null;verdict:string|null};
 normalized:QualityStageReview;encoded:QualityStageReview;
}
export interface BuildQualityReview {
 constantTempo?:ConstantTempo;
 schema:'bugu.sme.build-quality/v1';sessionId:string;revision:number;sourceSha256:string;policySha256:string;authoritySha256:string;artifactId:string;artifactSha256:string;bundleSha256:string;bankSha256:string;bankContentHash:string;bankBytes:number;routeBindingSha256:string;rawReportSha256:string;inspectorSha256:string;ledgerSha256:string|null;profileId:string;bankGeneration:number;sourceGeneration:number;
 scope:'stored_provenance_checked';mediaValidated:false;runtimePreviewed:false;storedMediaProvenanceChecked:true;
 profileBudget:Record<string,number>;summary:{sources:number;assignedSources:number;unassignedSources:number;warningStages:number;failureStages:number;unavailableStages:number};sounds:BuildQualitySound[];
}
/** Untrusted wire/recovery boundary. No Node dependencies. */
export function isBuildQualityReview(value:unknown):value is BuildQualityReview {
 try {
 const v=value as BuildQualityReview;const check=(x:unknown)=>{if(!x)throw Error('Invalid quality projection');};
 const keysOnly=(x:unknown,keys:string)=>{check(x&&typeof x==='object'&&!Array.isArray(x)&&Object.keys(x).sort().join()===keys.split(' ').sort().join());};
 const text=(x:unknown,max=1024)=>typeof x==='string'&&x.length>0&&x.length<=max&&!/[\x00-\x1f\x7f]/.test(x);
 const hash=(x:unknown)=>typeof x==='string'&&/^[0-9a-f]{64}$/.test(x);
 const integer=(x:unknown,max=Number.MAX_SAFE_INTEGER)=>typeof x==='number'&&Number.isSafeInteger(x)&&x>=0&&x<=max;
 const finite=(x:unknown)=>typeof x==='number'&&Number.isFinite(x)&&Math.abs(x)<=1e12;
 keysOnly(v,'schema sessionId revision sourceSha256 policySha256 authoritySha256 artifactId artifactSha256 bundleSha256 bankSha256 bankContentHash bankBytes routeBindingSha256 rawReportSha256 inspectorSha256 ledgerSha256 profileId bankGeneration sourceGeneration scope mediaValidated runtimePreviewed storedMediaProvenanceChecked profileBudget summary sounds'+(v.constantTempo===undefined?'':' constantTempo'));
 check(v.constantTempo===undefined||isConstantTempo(v.constantTempo));
 check(v&&new TextEncoder().encode(JSON.stringify(v,null,2)+'\n').length<=80*1024&&v.schema==='bugu.sme.build-quality/v1'&&v.scope==='stored_provenance_checked'&&v.mediaValidated===false&&v.runtimePreviewed===false&&v.storedMediaProvenanceChecked===true);
 check(text(v.sessionId,255)&&text(v.artifactId,255)&&integer(v.revision)&&integer(v.bankGeneration)&&integer(v.sourceGeneration)&&integer(v.bankBytes,16*1024*1024)&&v.bankBytes>=96&&/^[a-f0-9]{16}$/.test(v.profileId));
 for(const key of ['sourceSha256','policySha256','authoritySha256','artifactSha256','bundleSha256','bankSha256','bankContentHash','routeBindingSha256','rawReportSha256','inspectorSha256'] as const)check(hash(v[key]));check(v.ledgerSha256===null||hash(v.ledgerSha256));
 const keys=['resident_limit_bytes','max_bank_bytes','max_blob_bytes','max_chunk_bytes','max_table_records','max_grid_entries'];check(v.profileBudget&&Object.keys(v.profileBudget).sort().join()===keys.sort().join());for(const x of Object.values(v.profileBudget))check(integer(x,1073741824)&&x>0);check(v.bankBytes<=v.profileBudget.max_bank_bytes);
 const metric=(m:QualityMetric)=>{keysOnly(m,'state value');check(m&&['measured','unavailable','silence','insufficient_duration','not_requested'].includes(m.state)&&(m.state==='measured'?finite(m.value):m.value===null));};
 const stage=(s:QualityStageReview,kind:string)=>{keysOnly(s,'available stage verdict samplePeakDbfs truePeakDbtp rms dc lufs loop completedMeasurements warnings failures');keysOnly(s.loop,'state start end seamExcess slopeExcess dcDifference');check(s&&s.stage===kind&&typeof s.available==='boolean'&&integer(s.completedMeasurements,63)&&integer(s.warnings,511)&&integer(s.failures,511));check(s.verdict===(s.available?(s.failures?'fail':s.warnings?'warn':'pass'):null));for(const k of ['samplePeakDbfs','truePeakDbtp','rms','dc','lufs'] as const)metric(s[k]);check(s.loop&&['measured','unavailable','not_requested','insufficient_duration'].includes(s.loop.state));check((s.loop.start===null&&s.loop.end===null)||(integer(s.loop.start,v.constantTempo?.loop_frames??384000)&&integer(s.loop.end,v.constantTempo?.loop_frames??384000)&&s.loop.start!<s.loop.end!));for(const k of ['seamExcess','slopeExcess','dcDifference'] as const)check(s.loop.state==='measured'?finite(s.loop[k]):s.loop[k]===null);if(!s.available)check(s.completedMeasurements===0&&s.warnings===0&&s.failures===0&&['samplePeakDbfs','truePeakDbtp','rms','dc','lufs'].every(k=>(s as any)[k].state==='unavailable')&&s.loop.state==='unavailable');};
 check(Array.isArray(v.sounds)&&v.sounds.length===16);const ids=new Set(),native=new Set(),paths=new Set(),layers=new Set();
 for(const s of v.sounds){keysOnly(s,'soundId nativeSoundId relativePath sourceSha256 sourceBytes sourceQuality assignments storage authoredStorageDecision frames channels normalizedSha256 mediaSha256 blobBytes chunkCount seekEntryCount codec import normalized encoded');keysOnly(s.codec,'kind version preSkip endTrim');keysOnly(s.import,'available sourceSampleRate targetSampleRate srcAlgorithm srcVersion bypass verdict');check(text(s.soundId,255)&&/^[a-f0-9]{16}$/.test(s.nativeSoundId)&&text(s.relativePath)&&!/[\\:]/.test(s.relativePath)&&s.relativePath.split('/').every(p=>p&&p!=='.'&&p!=='..')&&!ids.has(s.soundId)&&!native.has(s.nativeSoundId)&&!paths.has(s.relativePath));ids.add(s.soundId);native.add(s.nativeSoundId);paths.add(s.relativePath);check(hash(s.sourceSha256)&&hash(s.normalizedSha256)&&hash(s.mediaSha256)&&integer(s.sourceBytes,20*1024*1024)&&s.sourceBytes>0&&s.sourceQuality==='not_reported'&&s.authoredStorageDecision===null&&['resident','streaming'].includes(s.storage)&&s.frames===(v.constantTempo?.loop_frames??384000)&&s.channels===1&&integer(s.blobBytes,v.profileBudget.max_blob_bytes)&&integer(s.chunkCount,4096)&&integer(s.seekEntryCount,1048576));
 check(Array.isArray(s.assignments)&&s.assignments.length<=16);for(const a of s.assignments){keysOnly(a,'stateId stateName segmentId layerId layerName gainDb');check(a&&['stateId','stateName','segmentId','layerId','layerName'].every(k=>text((a as any)[k],255))&&finite(a.gainDb)&&a.gainDb>=-60&&a.gainDb<=0&&!layers.has(a.layerId));layers.add(a.layerId);}
 check(s.codec&&['ogg_opus','pcm_f32le'].includes(s.codec.kind)&&s.codec.version===1&&integer(s.codec.preSkip,0xffffffff)&&integer(s.codec.endTrim,0xffffffff));check(s.import&&typeof s.import.available==='boolean');if(s.import.available)check(integer(s.import.sourceSampleRate,384000)&&s.import.sourceSampleRate!>=8000&&s.import.targetSampleRate===48000&&integer(s.import.srcAlgorithm,0xffffffff)&&integer(s.import.srcVersion)&&typeof s.import.bypass==='boolean'&&['pass','warn','fail'].includes(s.import.verdict!));else check(['sourceSampleRate','targetSampleRate','srcAlgorithm','srcVersion','bypass','verdict'].every(k=>(s.import as any)[k]===null));stage(s.normalized,'normalized');stage(s.encoded,'decoded_encoded');}
 check(layers.size<=16);const stages=v.sounds.flatMap(s=>[s.normalized,s.encoded]);const summary={sources:16,assignedSources:v.sounds.filter(s=>s.assignments.length).length,unassignedSources:v.sounds.filter(s=>!s.assignments.length).length,warningStages:stages.filter(s=>s.verdict==='warn').length,failureStages:stages.filter(s=>s.verdict==='fail').length,unavailableStages:stages.filter(s=>!s.available).length};keysOnly(v.summary,'sources assignedSources unassignedSources warningStages failureStages unavailableStages');check(v.summary&&Object.entries(summary).every(([k,n])=>(v.summary as any)[k]===n));return true;
 }catch{return false;}
}
