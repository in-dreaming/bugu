/** Exact admitted native profile facts, not a tempo compiler or tick converter. */
export type ConstantTempoBpm=120|125|128|144|150;
export const CONSTANT_TEMPO_FRAMES=Object.freeze({120:{bar_frames:96000,loop_frames:384000},125:{bar_frames:92160,loop_frames:368640},128:{bar_frames:90000,loop_frames:360000},144:{bar_frames:80000,loop_frames:320000},150:{bar_frames:76800,loop_frames:307200}});
export interface ConstantTempo {schema:'bugu.sme.constant-tempo/v1';bpm:ConstantTempoBpm;sample_rate:48000;ppq:960;meter_numerator:4;meter_denominator:4;bar_ticks:3840;loop_ticks:15360;bar_frames:number;loop_frames:number;fade_ticks:number;fade_frames:6000}
export function isConstantTempoBpm(value:unknown):value is ConstantTempoBpm {return typeof value==='number'&&Number.isInteger(value)&&Object.hasOwn(CONSTANT_TEMPO_FRAMES,value);}
export function constantTempoFacts(bpm:ConstantTempoBpm):ConstantTempo {
 if(!isConstantTempoBpm(bpm))throw Error('Unsupported constant tempo BPM');
 return {schema:'bugu.sme.constant-tempo/v1',bpm,sample_rate:48000,ppq:960,meter_numerator:4,meter_denominator:4,bar_ticks:3840,loop_ticks:15360,...CONSTANT_TEMPO_FRAMES[bpm],fade_ticks:2*bpm,fade_frames:6000};
}
export function isConstantTempo(value:unknown):value is ConstantTempo {
 if(!value||typeof value!=='object'||Array.isArray(value))return false;
 const v=value as Record<string,unknown>;if(!isConstantTempoBpm(v.bpm))return false;
 const exact=constantTempoFacts(v.bpm);return Object.keys(v).length===Object.keys(exact).length&&Object.entries(exact).every(([key,x])=>Object.hasOwn(v,key)&&v[key]===x);
}

/** Compare canonical facts independently of JSON object prototype or key order. */
export function sameConstantTempo(a:unknown,b:unknown):boolean {return isConstantTempo(a)&&isConstantTempo(b)&&a.bpm===b.bpm;}
