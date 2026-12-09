/** Dedicated authored Map witness parser. Never expands the stem-upload JSON budget. */
import {ApiError,assert,fields,record} from './safety.ts';
// witnessBytes caps loop_ticks at128000 (384000 frames / minimum3 frames/tick).
// The authored platform max_table_records is4096. Each grid object costs7 JSON
// nodes (object +3 keys +3 numbers). Root keys/values and arrays fit in32 nodes.
// Bytes match the existing HTTP per-evidence read cap, below native8MiB total.
export const AUTHORED_WITNESS_LIMITS=Object.freeze({bytes:2*1024*1024,depth:4,ticks:128001,grid:4096,nodes:128001+2*4096*7+32});
const valid=(v:unknown,message:string)=>assert(v,'invalid_authored_witness',message,422);
export function authoredWitnessJson(bytes:Buffer):Record<string,unknown>{
 try{
  valid(bytes.length>0&&bytes.length<=AUTHORED_WITNESS_LIMITS.bytes,'Authored witness byte limit exceeded.');
  const text=new TextDecoder('utf-8',{fatal:true,ignoreBOM:true}).decode(bytes);let i=0,nodes=0;
  const node=()=>valid(++nodes<=AUTHORED_WITNESS_LIMITS.nodes,'Authored witness node limit exceeded.');
  const ws=()=>{while(/[\x20\t\r\n]/.test(text[i]||'!'))i++;};
  function string():string{const start=i++;while(i<text.length){if(text[i]==='\\'){i+=2;continue;}if(text[i++]==='"')return JSON.parse(text.slice(start,i));}throw Error('Unterminated string');}
  function value(depth:number):void{
   node();valid(depth<=AUTHORED_WITNESS_LIMITS.depth,'Authored witness depth exceeded.');ws();
   if(text[i]==='{'){
    i++;ws();const keys=new Set<string>();if(text[i]==='}'){i++;return;}
    for(;;){ws();valid(text[i]==='"','Invalid witness key.');node();const key=string();valid(!keys.has(key),'Duplicate witness key.');keys.add(key);ws();valid(text[i++]===':','Invalid witness object.');value(depth+1);ws();if(text[i]==='}'){i++;return;}valid(text[i++]===',','Invalid witness object.');}
   }else if(text[i]==='['){
    i++;ws();if(text[i]===']'){i++;return;}
    for(;;){value(depth+1);ws();if(text[i]===']'){i++;return;}valid(text[i++]===',','Invalid witness array.');}
   }else if(text[i]==='"')string();
   else{const m=/^(?:true|false|null|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?)/.exec(text.slice(i));valid(m,'Invalid witness value.');i+=m![0].length;}
  }
  value(0);ws();valid(i===text.length,'Trailing witness data.');
  const result=fields(JSON.parse(text),['schema','source_sha256','bank_sha256','timing_sha256','tempo_id','loop_ticks','loop_frames','tick_frames','beats','bars']);
  valid(Number.isSafeInteger(result.loop_ticks)&&Number(result.loop_ticks)>0&&Number(result.loop_ticks)<AUTHORED_WITNESS_LIMITS.ticks,'Witness tick bound.');
  valid(Number.isSafeInteger(result.loop_frames)&&Number(result.loop_frames)>0&&Number(result.loop_frames)<=384000,'Witness frame bound.');
  valid(Array.isArray(result.tick_frames)&&result.tick_frames.length===Number(result.loop_ticks)+1,'Complete witness ticks required.');
  for(const name of ['beats','bars']){
   const grid=result[name];valid(Array.isArray(grid)&&grid.length<=AUTHORED_WITNESS_LIMITS.grid,'Witness grid bound.');
   for(const raw of grid as unknown[]){const row=fields(record(raw),['tick','frame','ordinal']);for(const k of ['tick','frame','ordinal'])valid(Number.isSafeInteger(row[k])&&Number(row[k])>=0,'Witness grid integer.');valid(Number(row.tick)<=Number(result.loop_ticks)&&Number(row.frame)<=Number(result.loop_frames),'Witness grid range.');}
  }
  return result;
 }catch(e){if(e instanceof ApiError)throw e;throw new ApiError(422,'invalid_authored_witness','Malformed UTF-8 or JSON authored witness.');}
}
