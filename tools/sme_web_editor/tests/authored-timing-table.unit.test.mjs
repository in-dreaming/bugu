/** Actual component rendering against a minimal event DOM, not Chromium qualification. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {AuthoredTimingBuffer,renderAuthoredTimingTable} from '../web/authored_timing_table.ts';
class Element {
 constructor(tag){this.tag=tag;this.children=[];this.events={};this.disabled=false;}
 append(...children){this.children.push(...children);}replaceChildren(){this.children=[];}
 setAttribute(){}addEventListener(name,fn){this.events[name]=fn;}
 querySelectorAll(selector){return this.children.flatMap(c=>[...(selector.split(',').includes(c.tag)?[c]:[]),...c.querySelectorAll(selector)]);}
}
const draft=()=>({schema:'bugu.sme.authored-timing-draft/v1',tempo_id:'tempo',ppq:960,meter:{numerator:4,denominator:4},loop_end_tick:11520,loop_frames:288000,regions:[{id:'r',start_tick:0,end_tick:11520,milli_bpm:120000,start_frame:0,end_frame:288000}],exit_cues:['a','b'].map(state=>({id:state,state,segment:state,tick:9600,frame:240000})),transitions:[{id:'ab',from:'a',to:'b',fade_ticks:240,fade_frames:6000}]});
test('pending render locks every control, rejects duplicate and preserves failed table',async()=>{
 const previous=globalThis.document;globalThis.document={createElement:tag=>new Element(tag)};
 try{const root=new Element('div'),buffer=new AuthoredTimingBuffer('one',draft());buffer.value.exit_cues.forEach(c=>c.tick=9500);let calls=0,reject;const apply=()=>{calls++;return new Promise((_r,j)=>reject=j);};
 renderAuthoredTimingTable(root,buffer,()=> 'one',apply);const submit=root.querySelectorAll('button').at(-1);const first=submit.events.click();assert.equal(buffer.pending,true);assert(root.querySelectorAll('input,button').every(c=>c.disabled));await submit.events.click();assert.equal(calls,1);assert.equal(buffer.pending,true);
 renderAuthoredTimingTable(root,buffer,()=> 'one',apply);assert(root.querySelectorAll('input,button').every(c=>c.disabled));await root.querySelectorAll('button').at(-1).events.click();assert.equal(calls,1);reject(new Error('native rejected'));await first;assert.equal(buffer.pending,false);assert.equal(buffer.value.exit_cues[0].tick,9500);assert.equal(buffer.error,'native rejected');
 }finally{globalThis.document=previous;}
});
test('late apply completion cannot remount old identity',async()=>{
 const previous=globalThis.document;globalThis.document={createElement:tag=>new Element(tag)};
 try{const root=new Element('div'),buffer=new AuthoredTimingBuffer('one',draft());buffer.value.exit_cues[0].tick=9500;let identity='one',resolve;renderAuthoredTimingTable(root,buffer,()=>identity,()=>new Promise(r=>resolve=r));const pending=root.querySelectorAll('button').at(-1).events.click();identity='two';root.replaceChildren();resolve();await pending;assert.equal(root.children.length,0);assert.equal(buffer.pending,false);}finally{globalThis.document=previous;}
});
