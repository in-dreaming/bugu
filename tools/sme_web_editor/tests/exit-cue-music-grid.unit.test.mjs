// Pure arithmetic/profile qualification, not native runtime or browser evidence.
import test from 'node:test';
import assert from 'node:assert/strict';
import {isExitCueMusicProfile,exitCueTickToMusic,musicToExitCueTick,proposeMusicGridExitCue,exitCueMusicGridLines,EXIT_CUE_MUSIC} from '../web/exit_cue_music_grid.ts';
const frames=384000;
function draft(){return {schema:'bugu.sme.web-draft/v3',states:['a','b'].map(id=>({id,segment_id:'segment-'+id})),cue_timing:{schema:'bugu.sme.exit-cue-timing/v1',sample_rate:48000,ppq:960,bpm:120,frames_per_tick:25,min_tick:2880,max_tick:4608,states:['a','b'].map(state=>({state,segment:'segment-'+state,cue:'cue-'+state,tick:3840,frame:96000}))}};}
test('exact native Cue profile only, not tempo or composition inference',()=>{
 assert.equal(isExitCueMusicProfile(draft()),true);
 const mutations=[d=>d.schema='bugu.sme.web-draft/v2',d=>delete d.cue_timing,d=>d.cue_timing=null,d=>d.cue_timing.schema+='x',d=>d.cue_timing.bpm=125,d=>d.cue_timing.ppq=480,d=>d.cue_timing.sample_rate=44100,d=>d.cue_timing.frames_per_tick=24,d=>d.cue_timing.min_tick=0,d=>d.cue_timing.max_tick=5000,d=>d.cue_timing.meter_numerator=3,d=>d.cue_timing.meter_denominator=8,d=>d.constant_tempo={},d=>d.constant_tempo_stinger_edit={},d=>d.stinger_overlay=null,d=>d.fixed_sidechain=undefined,d=>d.states.pop(),d=>d.states.push(d.states[0]),d=>d.cue_timing.states[1]=d.cue_timing.states[0],d=>d.cue_timing.states[0].frame++,d=>d.cue_timing.states[0].tick=2879,d=>d.cue_timing.states[0].segment='unknown',d=>d.cue_timing.states[0].cue='',d=>d.cue_timing.states[0].extra=true];
 for(const change of mutations){const d=draft();change(d);assert.equal(isExitCueMusicProfile(d),false,change.toString());}for(const d of [null,[],{},120,'120'])assert.equal(isExitCueMusicProfile(d),false);
});
test('all 1729 legal ticks roundtrip with exact one-based bars/beats and zero-based within-beat ticks',()=>{
 for(let tick=2880;tick<=4608;tick++){const p=exitCueTickToMusic(tick);assert.equal(musicToExitCueTick(p),tick);assert.equal((p.bar-1)*3840+(p.beat-1)*960+p.tickWithinBeat,tick);}
 assert.deepEqual(exitCueTickToMusic(2880),{bar:1,beat:4,tickWithinBeat:0});assert.deepEqual(exitCueTickToMusic(3840),{bar:2,beat:1,tickWithinBeat:0});assert.deepEqual(exitCueTickToMusic(4608),{bar:2,beat:1,tickWithinBeat:768});
 // Manual coordinates remain exact despite not lying on any subdivision grid.
 assert.equal(musicToExitCueTick({bar:1,beat:4,tickWithinBeat:1}),2881);
});
test('manual coordinates reject carry, fractional, unsafe and out-of-range values without clamping',()=>{
 for(const tick of [2879,4609,-1,0,NaN,Infinity,Number.MAX_SAFE_INTEGER,Number.MAX_SAFE_INTEGER+1,3840.5,'3840'])assert.throws(()=>exitCueTickToMusic(tick));
 for(const p of [null,{},[],{bar:0,beat:4,tickWithinBeat:0},{bar:3,beat:1,tickWithinBeat:0},{bar:1,beat:5,tickWithinBeat:0},{bar:1,beat:4,tickWithinBeat:960},{bar:2,beat:1,tickWithinBeat:769},{bar:1,beat:3,tickWithinBeat:959},{bar:1,beat:4,tickWithinBeat:0,extra:1}])assert.throws(()=>musicToExitCueTick(p));
 for(const key of ['bar','beat','tickWithinBeat'])for(const value of [-1,NaN,Infinity,0.5,Number.MAX_SAFE_INTEGER,'1'])assert.throws(()=>musicToExitCueTick({...exitCueTickToMusic(3840),[key]:value}));
});
test('snap matches independent BigInt nearest-distance oracle for every frame around the legal interval',()=>{
 for(const [mode,step] of [['tick',1],['quarter',960],['eighth',480],['sixteenth',240]])for(let frame=71000;frame<=116200;frame++){
  const width=BigInt(step*25),f=BigInt(frame),lo=(f/width)*width,hi=lo+width,expectedFrame=f-lo<hi-f?lo:hi,expectedTick=Number(expectedFrame/25n);
  if(expectedTick<2880||expectedTick>4608){assert.throws(()=>proposeMusicGridExitCue(frame,frames,mode));continue;}
  const p=proposeMusicGridExitCue(frame,frames,mode);assert.equal(p.tick,expectedTick);assert.equal(p.frame,Number(expectedFrame));assert.equal(p.sourceFrame,frame);assert.equal(p.deltaFrames,p.frame-frame);assert.deepEqual(p.music,exitCueTickToMusic(expectedTick));
 }
});
test('tick midpoint is odd, subdivision exact ties go later, and rounding is single-stage',()=>{
 assert.equal(proposeMusicGridExitCue(96012,frames,'tick').tick,3840);assert.equal(proposeMusicGridExitCue(96013,frames,'tick').tick,3841);
 for(const [mode,step] of [['quarter',960],['eighth',480],['sixteenth',240]]){const midpoint=(2880+step/2)*25;assert.equal(proposeMusicGridExitCue(midpoint-1,frames,mode).tick,2880);assert.equal(proposeMusicGridExitCue(midpoint,frames,mode).tick,2880+step);}
 // 74999 is just below a sixteenth midpoint. First rounding to tick would
 // turn it into 75000 and incorrectly select 3120 instead of 2880.
 assert.equal(proposeMusicGridExitCue(74999,frames,'sixteenth').tick,2880);
});
test('grid out-of-range proposals reject instead of clamping, including legal raw endpoint 4608',()=>{
 assert.equal(proposeMusicGridExitCue(72000,frames,'tick').tick,2880);assert.equal(proposeMusicGridExitCue(115200,frames,'tick').tick,4608);
 for(const mode of ['quarter','eighth'])assert.throws(()=>proposeMusicGridExitCue(115200,frames,mode));assert.equal(proposeMusicGridExitCue(115200,frames,'sixteenth').tick,4560);assert.throws(()=>proposeMusicGridExitCue(117000,frames,'sixteenth'));
 assert.throws(()=>proposeMusicGridExitCue(96013,96013,'tick'));
 for(const bad of [-1,NaN,Infinity,0.5,Number.MAX_SAFE_INTEGER,Number.MAX_SAFE_INTEGER+1,'96000'])assert.throws(()=>proposeMusicGridExitCue(bad,frames,'tick'));
 for(const size of [0,-1,NaN,Infinity,1.5,EXIT_CUE_MUSIC.maxSourceFrames+1,Number.MAX_SAFE_INTEGER])assert.throws(()=>proposeMusicGridExitCue(96000,size,'tick'));
 for(const mode of ['bar','triplet','toString','__proto__',null,1])assert.throws(()=>proposeMusicGridExitCue(96000,frames,mode));
});
test('full-source music ruler is exact, bounded, never alters snap precision, and does not imply editability',()=>{
 for(const mode of ['tick','quarter','eighth','sixteenth'])for(const sourceFrames of [1,72000,115200,384000,EXIT_CUE_MUSIC.maxSourceFrames]){
  const lines=exitCueMusicGridLines(sourceFrames,mode);assert.ok(lines.length>=1&&lines.length<=512);assert.equal(lines[0].tick,0);
  for(const [i,line] of lines.entries()){assert.equal(line.frame,line.tick*25);assert.ok(line.frame<=sourceFrames);assert.equal(line.isBar,line.tick%3840===0);assert.equal((line.bar-1)*3840+(line.beat-1)*960+line.tickWithinBeat,line.tick);if(i)assert.ok(lines[i-1].tick<line.tick);}
 }
 assert.equal(exitCueMusicGridLines(frames,'tick').length,17);assert.equal(exitCueMusicGridLines(frames,'sixteenth').length,65);
 assert.deepEqual(exitCueMusicGridLines(frames,'tick'),exitCueMusicGridLines(frames,'quarter'));
 for(const size of [0,-1,NaN,Infinity,Number.MAX_SAFE_INTEGER])assert.throws(()=>exitCueMusicGridLines(size,'tick'));assert.throws(()=>exitCueMusicGridLines(frames,'bad'));
});
