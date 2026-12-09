/** Independent fixed 6/8 identity. Never extends constant-tempo/v1 admission. */
export interface FixedMeter {schema:'bugu.sme.fixed-meter/v1';bpm:120;bpm_unit:'quarter';sample_rate:48000;ppq:960;meter_numerator:6;meter_denominator:8;beat_groups:[3,3];bar_ticks:2880;loop_ticks:11520;bar_frames:72000;loop_frames:288000;fade_ticks:240;fade_frames:6000}
export function fixedMeterFacts():FixedMeter {return {schema:'bugu.sme.fixed-meter/v1',bpm:120,bpm_unit:'quarter',sample_rate:48000,ppq:960,meter_numerator:6,meter_denominator:8,beat_groups:[3,3],bar_ticks:2880,loop_ticks:11520,bar_frames:72000,loop_frames:288000,fade_ticks:240,fade_frames:6000};}
export function isFixedMeter(value:unknown):value is FixedMeter {
 if(!value||typeof value!=='object'||Array.isArray(value))return false;const v=value as Record<string,unknown>,expected=fixedMeterFacts();
 return Object.keys(v).length===Object.keys(expected).length&&Object.entries(expected).every(([key,x])=>Object.hasOwn(v,key)&&(key==='beat_groups'?Array.isArray(v[key])&&v[key].length===2&&v[key][0]===3&&v[key][1]===3:v[key]===x));
}
export function sameFixedMeter(a:unknown,b:unknown):boolean {return isFixedMeter(a)&&isFixedMeter(b);}
