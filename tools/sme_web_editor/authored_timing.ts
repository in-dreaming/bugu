/** Wire validation only. Native source Map remains the frame authority. No tempo-to-frame arithmetic here. */
export interface AuthoredRegion {id:string;start_tick:number;end_tick:number;milli_bpm:number}
export interface AuthoredTimingInput {tempo_id:string;loop_end_tick:number;regions:AuthoredRegion[];exit_cues:{id:string;tick:number}[];transitions:{id:string;fade_ticks:number}[]}
export interface AuthoredTimingDraft extends AuthoredTimingInput {
 schema:'bugu.sme.authored-timing-draft/v1';ppq:960;meter:{numerator:4;denominator:4};loop_frames:number;
 regions:(AuthoredRegion & {start_frame:number;end_frame:number})[];
 exit_cues:{id:string;state:string;segment:string;tick:number;frame:number}[];
 transitions:{id:string;from:string;to:string;fade_ticks:number;fade_frames:number}[];
}
export class AuthoredTimingError extends Error {readonly code='invalid_authored_timing';readonly status=400;}
function requireValue(ok:unknown,message:string):asserts ok {if(!ok)throw new AuthoredTimingError(`Invalid authored timing: ${message}`);}
function object(v:unknown,keys:string[]):Record<string,unknown>{requireValue(v!==null&&typeof v==='object'&&!Array.isArray(v),'object required');const r=v as Record<string,unknown>;requireValue(Object.keys(r).length===keys.length&&keys.every(k=>Object.hasOwn(r,k)),'exact fields required');return r;}
function integer(v:unknown,min=0,max=Number.MAX_SAFE_INTEGER):number {requireValue(typeof v==='number'&&Number.isSafeInteger(v)&&v>=min&&v<=max,'integer out of range');return v;}
function id(v:unknown):string {requireValue(typeof v==='string'&&new TextEncoder().encode(v).length>=1&&new TextEncoder().encode(v).length<=255&&!/[\x00-\x1f\x7f]/.test(v),'author ID required');return v;}
function regionId(v:unknown):string {const value=id(v);requireValue(/^[A-Za-z][A-Za-z0-9_-]{0,254}$/.test(value),'region ID syntax');return value;}
function list<T extends {id:string}>(v:unknown,min:number,max:number,parse:(v:unknown)=>T):T[]{requireValue(Array.isArray(v)&&v.length>=min&&v.length<=max,'list length');const out=v.map(parse);requireValue(new Set(out.map(x=>x.id)).size===out.length,'duplicate IDs');return out;}
const inputKeys=['tempo_id','loop_end_tick','regions','exit_cues','transitions'];
export function parseAuthoredTimingInput(value:unknown):AuthoredTimingInput {
 const r=object(value,inputKeys);
 const result:AuthoredTimingInput={tempo_id:id(r.tempo_id),loop_end_tick:integer(r.loop_end_tick,3840),regions:list(r.regions,1,8,v=>{const x=object(v,['id','start_tick','end_tick','milli_bpm']);return {id:regionId(x.id),start_tick:integer(x.start_tick),end_tick:integer(x.end_tick,3840),milli_bpm:integer(x.milli_bpm,1000,1000000)};}),exit_cues:list(r.exit_cues,2,8,v=>{const x=object(v,['id','tick']);return {id:id(x.id),tick:integer(x.tick,1)};}),transitions:list(r.transitions,1,8,v=>{const x=object(v,['id','fade_ticks']);return {id:id(x.id),fade_ticks:integer(x.fade_ticks,1)};})};
 let end=0;for(const region of result.regions){requireValue(region.start_tick===end&&region.end_tick>region.start_tick&&region.start_tick%3840===0&&region.end_tick%3840===0,'contiguous whole-bar regions required');end=region.end_tick;}
 requireValue(end===result.loop_end_tick,'explicit loop end must match table');
 requireValue(result.regions[0].milli_bpm===result.regions.at(-1)!.milli_bpm,'first and final tempo must match');
 const final=result.regions.at(-1)!;requireValue(result.exit_cues.every(c=>c.tick>final.start_tick&&c.tick<end),'exit must be inside final region');
 return result;
}
export function authoredTimingInput(d:AuthoredTimingDraft):AuthoredTimingInput {return {tempo_id:d.tempo_id,loop_end_tick:d.loop_end_tick,regions:d.regions.map(({id,start_tick,end_tick,milli_bpm})=>({id,start_tick,end_tick,milli_bpm})),exit_cues:d.exit_cues.map(({id,tick})=>({id,tick})),transitions:d.transitions.map(({id,fade_ticks})=>({id,fade_ticks}))};}
export function parseAuthoredTimingDraft(value:unknown):AuthoredTimingDraft {
 const r=object(value,[...inputKeys,'schema','ppq','meter','loop_frames']);requireValue(r.schema==='bugu.sme.authored-timing-draft/v1'&&r.ppq===960,'schema/PPQ');const meter=object(r.meter,['numerator','denominator']);requireValue(meter.numerator===4&&meter.denominator===4,'fixed 4/4 required');
 const regions=list(r.regions,1,8,v=>{const x=object(v,['id','start_tick','end_tick','milli_bpm','start_frame','end_frame']);return {id:regionId(x.id),start_tick:integer(x.start_tick),end_tick:integer(x.end_tick),milli_bpm:integer(x.milli_bpm),start_frame:integer(x.start_frame),end_frame:integer(x.end_frame,1)};});
 const exit_cues=list(r.exit_cues,2,8,v=>{const x=object(v,['id','state','segment','tick','frame']);return {id:id(x.id),state:id(x.state),segment:id(x.segment),tick:integer(x.tick),frame:integer(x.frame)};});
 const transitions=list(r.transitions,1,8,v=>{const x=object(v,['id','from','to','fade_ticks','fade_frames']);requireValue(x.fade_frames===6000,'unsupported fade');return {id:id(x.id),from:id(x.from),to:id(x.to),fade_ticks:integer(x.fade_ticks,1),fade_frames:6000};});
 const d:AuthoredTimingDraft={schema:'bugu.sme.authored-timing-draft/v1',ppq:960,meter:{numerator:4,denominator:4},tempo_id:id(r.tempo_id),loop_end_tick:integer(r.loop_end_tick),loop_frames:integer(r.loop_frames,1,384000),regions,exit_cues,transitions};parseAuthoredTimingInput(authoredTimingInput(d));let end=0;for(const region of regions){requireValue(region.start_frame===end&&region.end_frame>region.start_frame,'native frame continuity');end=region.end_frame;}requireValue(end===d.loop_frames,'native loop frames');requireValue(exit_cues.every(c=>c.frame>=regions.at(-1)!.start_frame&&c.frame+6000<=d.loop_frames),'native exit tail');return d;
}
export function validateAuthoredTimingEdit(value:unknown,current:AuthoredTimingDraft):AuthoredTimingInput {
 const next=parseAuthoredTimingInput(value);requireValue(next.tempo_id===current.tempo_id,'tempo identity changed');
 for(const key of ['exit_cues','transitions'] as const){const expected=new Set(current[key].map(x=>x.id));requireValue(next[key].length===expected.size&&next[key].every(x=>expected.has(x.id)),'complete existing cue/edge identity sets required');}return next;
}
