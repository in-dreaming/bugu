import {authoredTimingInput,validateAuthoredTimingEdit,type AuthoredTimingDraft,type AuthoredTimingInput} from '../authored_timing.ts';
/** Local form state is deliberately not a native Document or history stack. */
export class AuthoredTimingBuffer {
 pending=false;error='';
 readonly identity:string;readonly original:AuthoredTimingDraft;value:AuthoredTimingInput;
 constructor(identity:string,draft:AuthoredTimingDraft){this.identity=identity;this.original=structuredClone(draft);this.value=authoredTimingInput(draft);}
 get changed():boolean{return JSON.stringify(this.value)!==JSON.stringify(authoredTimingInput(this.original));}
 candidate(identity:string):AuthoredTimingInput {if(identity!==this.identity)throw new Error('Project revision changed. Discard this unapplied table and reload.');return validateAuthoredTimingEdit(this.value,this.original);}
}
/** Render the entire table/cue/fade payload, never infer or silently move authored values. */
export function renderAuthoredTimingTable(root:HTMLElement,buffer:AuthoredTimingBuffer,identity:()=>string,apply:(value:AuthoredTimingInput)=>Promise<void>,disabled=false):void {
 disabled=disabled||buffer.pending;
 root.replaceChildren();const heading=document.createElement('h3');heading.textContent='Authored timing · fixed 4/4';root.append(heading);
 const note=document.createElement('p');note.textContent='No implicit stretch, crop, cue movement or fade retiming. Apply the complete table as one undo unit. Save As and reopen before Build audio preview. Stinger and sidechain are read-only.';root.append(note);
 const message=document.createElement('p');message.setAttribute('role','status');message.textContent=buffer.error;
 const diff=document.createElement('pre');diff.setAttribute('aria-label','Complete explicit timing diff');
 const update=()=>{diff.textContent=JSON.stringify({before:authoredTimingInput(buffer.original),after:buffer.value},null,2);};
 function table(title:string,rows:Record<string,string|number>[],keys:string[],change:(index:number,key:string,value:string)=>void):void {
  const caption=document.createElement('h4');caption.textContent=title;root.append(caption);const t=document.createElement('table'),head=document.createElement('tr');for(const key of keys){const th=document.createElement('th');th.textContent=key;head.append(th);}t.append(head);
  rows.forEach((row,index)=>{const tr=document.createElement('tr');for(const key of keys){const td=document.createElement('td'),input=document.createElement('input');input.value=String(row[key]);input.setAttribute('aria-label',`${title} ${index+1} ${key}`);input.disabled=disabled||key==='id'&&title!=='Regions';input.addEventListener('input',()=>{if(buffer.pending||disabled)return;change(index,key,input.value);update();});td.append(input);tr.append(td);}t.append(tr);});root.append(t);
 }
 const loop=document.createElement('input');loop.value=String(buffer.value.loop_end_tick);loop.disabled=disabled;loop.setAttribute('aria-label','Explicit loop end tick');loop.addEventListener('input',()=>{if(buffer.pending||disabled)return;buffer.value.loop_end_tick=Number(loop.value);update();});root.append(loop);
 table('Regions',buffer.value.regions.map(x=>({...x})),['id','start_tick','end_tick','milli_bpm'],(i,k,v)=>{const row=buffer.value.regions[i];if(k==='id')row.id=v;else if(k==='start_tick')row.start_tick=Number(v);else if(k==='end_tick')row.end_tick=Number(v);else row.milli_bpm=Number(v);});
 for(const [label,action] of [['Add region',()=>{buffer.value.regions.push({id:'new-region',start_tick:buffer.value.loop_end_tick,end_tick:buffer.value.loop_end_tick+3840,milli_bpm:120000});}],['Remove last region',()=>{buffer.value.regions.pop();}]] as const){const b=document.createElement('button');b.type='button';b.textContent=label;b.disabled=disabled||(label==='Add region'?buffer.value.regions.length>=8:buffer.value.regions.length<=1);b.addEventListener('click',()=>{if(buffer.pending||disabled)return;action();renderAuthoredTimingTable(root,buffer,identity,apply,disabled);});root.append(b);}
 table('Exit cues',buffer.value.exit_cues.map(x=>({...x})),['id','tick'],(i,_k,v)=>{buffer.value.exit_cues[i].tick=Number(v);});
 table('Transitions',buffer.value.transitions.map(x=>({...x})),['id','fade_ticks'],(i,_k,v)=>{buffer.value.transitions[i].fade_ticks=Number(v);});
 const native=document.createElement('pre');native.textContent=JSON.stringify({nativeLoopFrames:buffer.original.loop_frames,exits:buffer.original.exit_cues,transitions:buffer.original.transitions},null,2);native.setAttribute('aria-label','Current native source mapping, not pending-table prediction');root.append(native,diff,message);update();
 const submit=document.createElement('button');submit.type='button';submit.textContent='Apply complete timing table';submit.disabled=disabled;submit.addEventListener('click',async()=>{if(buffer.pending||disabled)return;try{const owner=identity();const candidate=buffer.candidate(owner);if(!buffer.changed)throw new Error('Change the table before applying.');buffer.pending=true;for(const control of root.querySelectorAll<HTMLInputElement|HTMLButtonElement>('input,button'))control.disabled=true;await apply(candidate);if(identity()!==owner)return;}catch(error){buffer.error=error instanceof Error?error.message:String(error);message.textContent=buffer.error;}finally{buffer.pending=false;if(identity()===buffer.identity)renderAuthoredTimingTable(root,buffer,identity,apply,disabled);}});root.append(submit);
}
