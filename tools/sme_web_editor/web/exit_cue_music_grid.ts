/** Pure local coordinates for the existing exit-Cue profile, not a tempo engine.
 * Arithmetic helpers confer no authoring permission. Callers must additionally
 * bind the native draft, selected source, session/revision and explicit Apply. */
export type ExitCueSnapMode = 'tick' | 'quarter' | 'eighth' | 'sixteenth';
export interface ExitCueMusicPosition { bar:number; beat:number; tickWithinBeat:number }
export interface MusicGridExitCueProposal { sourceFrame:number; tick:number; frame:number; deltaFrames:number; music:ExitCueMusicPosition }
export interface ExitCueMusicGridLine extends ExitCueMusicPosition { tick:number; frame:number; isBar:boolean }
export const EXIT_CUE_MUSIC = Object.freeze({ppq:960,beatsPerBar:4,ticksPerBar:3840,framesPerTick:25,minTick:2880,maxTick:4608,maxSourceFrames:20*1024*1024,maxGridLines:512});
const steps:Readonly<Record<ExitCueSnapMode,number>>=Object.freeze({tick:1,quarter:960,eighth:480,sixteenth:240});
const object=(v:unknown):v is Record<string,unknown>=>typeof v==='object'&&v!==null&&!Array.isArray(v);
const integer=(v:unknown,min:number,max:number):v is number=>Number.isSafeInteger(v)&&Number(v)>=min&&Number(v)<=max;
const text=(v:unknown):v is string=>typeof v==='string'&&v.length>0&&v.length<=4096&&!/[\u0000-\u001f\u007f]/.test(v);
const exact=(v:Record<string,unknown>,keys:string[])=>Object.keys(v).length===keys.length&&keys.every(k=>Object.hasOwn(v,k));
/** The v1 Cue profile implies 4/4 through its native exact-source validator.
 * Never infer it from BPM alone, nor accept a new meter/timing field silently. */
export function isExitCueMusicProfile(draft:unknown):boolean {
 if(!object(draft)||draft.schema!=='bugu.sme.web-draft/v3'||!Array.isArray(draft.states)||draft.states.length<2||draft.states.length>8||Object.keys(draft).some(k=>k.startsWith('constant_tempo')||k.startsWith('fixed_meter'))||Object.hasOwn(draft,'stinger_overlay')||Object.hasOwn(draft,'fixed_sidechain'))return false;
 const t=draft.cue_timing;
 if(!object(t)||!exact(t,['schema','sample_rate','ppq','bpm','frames_per_tick','min_tick','max_tick','states'])||t.schema!=='bugu.sme.exit-cue-timing/v1'||t.sample_rate!==48000||t.ppq!==960||t.bpm!==120||t.frames_per_tick!==25||t.min_tick!==2880||t.max_tick!==4608||!Array.isArray(t.states)||t.states.length!==draft.states.length)return false;
 const stateIds=new Set<string>(),segments=new Set<string>(),cues=new Set<string>();
 for(const q of t.states){
  if(!object(q)||!exact(q,['state','segment','cue','tick','frame'])||!text(q.state)||!text(q.segment)||!text(q.cue)||stateIds.has(q.state)||segments.has(q.segment)||cues.has(q.cue)||!integer(q.tick,2880,4608)||q.frame!==q.tick*25||draft.states.filter(s=>object(s)&&s.id===q.state&&s.segment_id===q.segment).length!==1)return false;
  stateIds.add(q.state);segments.add(q.segment);cues.add(q.cue);
 }
 return true;
}
function musicPosition(tick:number):ExitCueMusicPosition {return {bar:Math.floor(tick/3840)+1,beat:Math.floor(tick%3840/960)+1,tickWithinBeat:tick%960};}
function requireExit(tick:number):void {if(!integer(tick,2880,4608))throw Error('出口 Cue 必须为 2880–4608 范围内的整数 tick；不会夹取到边界。');}
function requireFrames(frames:number):void {if(!integer(frames,1,EXIT_CUE_MUSIC.maxSourceFrames))throw Error('无效或超限的原始源长度。');}
function stepFor(mode:ExitCueSnapMode):number {if(typeof mode!=='string'||!Object.hasOwn(steps,mode))throw Error('无效音乐网格。');return steps[mode];}
export function exitCueTickToMusic(tick:number):ExitCueMusicPosition {requireExit(tick);return musicPosition(tick);}
/** Exact manual input; no grid snapping and no normalization/carry of invalid fields. */
export function musicToExitCueTick(position:ExitCueMusicPosition):number {
 if(!object(position)||!exact(position,['bar','beat','tickWithinBeat'])||!integer(position.bar,1,2)||!integer(position.beat,1,4)||!integer(position.tickWithinBeat,0,959))throw Error('请输入小节、拍（从 1 开始）与拍内 tick（0–959）。');
 const tick=(position.bar-1)*3840+(position.beat-1)*960+position.tickWithinBeat;requireExit(tick);return tick;
}
/** Round directly in integer source frames, at absolute tick-zero origin.
 * Remainder >= ceil(gridFrames/2) selects the later point: exact ties go later.
 * A 25-frame tick has no integer midpoint, so 12 stays and 13 advances. */
export function proposeMusicGridExitCue(frame:number,sourceFrames:number,mode:ExitCueSnapMode):MusicGridExitCueProposal {
 requireFrames(sourceFrames);if(!integer(frame,0,sourceFrames))throw Error('请选择源范围内的整数样本。');
 const step=stepFor(mode),gridFrames=step*25,quotient=Math.floor(frame/gridFrames),remainder=frame%gridFrames;
 const tick=(quotient+(remainder>=Math.ceil(gridFrames/2)?1:0))*step;requireExit(tick);const snapped=tick*25;
 if(snapped>sourceFrames)throw Error('吸附后的 Cue 超出当前源长度；不会夹取到边界。');
 return {sourceFrame:frame,tick,frame:snapped,deltaFrames:snapped-frame,music:musicPosition(tick)};
}
/** Full-source visual reference only. Tick snapping draws beat marks, not one
 * line per tick. Long sources thin by an integer grid multiple to <=512 lines;
 * visual thinning never changes the proposal's grid precision. */
export function exitCueMusicGridLines(sourceFrames:number,mode:ExitCueSnapMode):ExitCueMusicGridLine[] {
 requireFrames(sourceFrames);const selected=stepFor(mode),base=mode==='tick'?960:selected,total=Math.floor(sourceFrames/(base*25))+1,stride=base*Math.ceil(total/EXIT_CUE_MUSIC.maxGridLines),lines:ExitCueMusicGridLine[]=[];
 for(let tick=0;tick*25<=sourceFrames;tick+=stride)lines.push({tick,frame:tick*25,...musicPosition(tick),isBar:tick%3840===0});
 return lines;
}
