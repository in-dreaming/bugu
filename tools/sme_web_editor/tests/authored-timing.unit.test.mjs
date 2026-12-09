/** Synthetic wire/form checks only; not native timing or PCM qualification. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {parseAuthoredTimingInput,parseAuthoredTimingDraft,validateAuthoredTimingEdit,authoredTimingInput} from '../authored_timing.ts';
import {AuthoredTimingBuffer} from '../web/authored_timing_table.ts';
import {parseV3Command,v3CommandToAction,parseV3Plan,initialV3Plan} from '../graph_v3.ts';
const h=c=>c.repeat(64);
function timing(){return {schema:'bugu.sme.authored-timing-draft/v1',tempo_id:'tempo',ppq:960,meter:{numerator:4,denominator:4},loop_end_tick:11520,loop_frames:268800,regions:[{id:'r0',start_tick:0,end_tick:3840,milli_bpm:120000,start_frame:0,end_frame:96000},{id:'r1',start_tick:3840,end_tick:7680,milli_bpm:150000,start_frame:96000,end_frame:172800},{id:'r2',start_tick:7680,end_tick:11520,milli_bpm:120000,start_frame:172800,end_frame:268800}],exit_cues:['a','b'].map(state=>({id:state+'-exit',state,segment:state+'-seg',tick:9600,frame:220800})),transitions:[{id:'ab',from:'a',to:'b',fade_ticks:240,fade_frames:6000},{id:'ba',from:'b',to:'a',fade_ticks:240,fade_frames:6000}]};}
function edited(){const x=authoredTimingInput(timing());x.loop_end_tick=15360;x.regions[1].end_tick=11520;x.regions[1].milli_bpm=300000;x.regions[2].start_tick=11520;x.regions[2].end_tick=15360;x.exit_cues.forEach(c=>c.tick=13440);return x;}
test('complete authored table has no caller-supplied frames and explicitly couples loop and exits',()=>{
 const d=timing();assert.deepEqual(parseAuthoredTimingDraft(d),d);assert.deepEqual(validateAuthoredTimingEdit(edited(),d),edited());
 for(const mutate of [x=>x.regions[1].start_tick++,x=>x.loop_end_tick++,x=>x.regions[1].milli_bpm='300000',x=>x.regions[1].milli_bpm=NaN,x=>x.regions[1].id=x.regions[0].id,x=>x.regions[1].id='bad"id',x=>x.regions[1].start_frame=96000,x=>x.exit_cues.pop(),x=>x.transitions[0].id='unknown',x=>x.tempo_id='other']){const x=edited();mutate(x);assert.throws(()=>validateAuthoredTimingEdit(x,d));}
});
test('one-region constant table uses same schema; nine regions reject',()=>{const x=authoredTimingInput(timing());x.regions=[{id:'only',start_tick:0,end_tick:11520,milli_bpm:120000}];assert.deepEqual(parseAuthoredTimingInput(x),x);const y=structuredClone(x);y.regions=Array.from({length:9},(_,i)=>({id:'r'+i,start_tick:i*3840,end_tick:(i+1)*3840,milli_bpm:120000}));y.loop_end_tick=9*3840;assert.throws(()=>parseAuthoredTimingInput(y));});
test('new command binds full native action, rejects old role and leaves caller state untouched',()=>{
 const draft={authored_timing_edit:{schema:'bugu.sme.authored-timing-edit/v1'},authored_timing:timing(),document_revision:1,draft_sha256:h('a'),policy_sha256:h('b')};
 const command={type:'set-authored-timing',expectedSourceSha256:h('a'),expectedPolicySha256:h('b'),timing:edited()};assert.deepEqual(parseV3Command(command),command);
 const action=v3CommandToAction(command,draft),plan=initialV3Plan(h('a'),h('b'),h('c'),1);plan.actions.push(action);assert.deepEqual(parseV3Plan(plan),plan);
 const before=structuredClone(draft);assert.throws(()=>v3CommandToAction({...command,expectedSourceSha256:h('c')},draft));assert.deepEqual(draft,before);
 assert.throws(()=>v3CommandToAction(command,{...draft,authored_timing:undefined,authored_timing_edit:undefined}));assert.throws(()=>v3CommandToAction({type:'set-fixed-sidechain'},draft));
});
test('local pending form survives rejection and stale revision cannot apply',()=>{const d=timing(),b=new AuthoredTimingBuffer('session:revision1',d);b.value=edited();assert.equal(b.changed,true);assert.throws(()=>b.candidate('session:revision2'));assert.deepEqual(b.value,edited());assert.deepEqual(d,timing());b.value.exit_cues.pop();assert.throws(()=>b.candidate('session:revision1'));assert.equal(b.value.exit_cues.length,1);});
