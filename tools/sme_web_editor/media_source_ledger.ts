/** Current media declarations, not verified licenses or preparation ancestry.
 * Call the filesystem validator after the pinned native V3 reader succeeds.
 * Archive validation is preflight only and never substitutes for that reader.
 */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {assert,fields,hashString,readBounded,safeExisting,sha256} from './safety.ts';
import type {DraftV3} from './contracts.ts';
export const MEDIA_LEDGER_NAME='media-source-ledger.json';
export const MEDIA_LEDGER_LIMIT=32*1024;
export type MediaLedgerEntry={sound:string;path:string;bytes:number;sha256:string;declaration:'existing_baseline'|'user_declared';original_filename?:string;license?:string};
export type MediaLedger={schema:'bugu.sme.media-source-ledger/v1';license_scope:'user_declarations_not_independently_verified';sources:MediaLedgerEntry[]};
function valid(ok:unknown,message:string):asserts ok {assert(ok,'invalid_media_ledger',message,409);}
// Reject duplicate keys (including escaped aliases), invalid UTF-8 and excess
// nesting before JSON.parse. Native strict parsing follows the same constraints.
export function strictMediaJson(bytes:Buffer):unknown {
 const text=new TextDecoder('utf-8',{fatal:true}).decode(bytes);let i=0,nodes=0;
 const ws=()=>{while(/[\x20\t\r\n]/.test(text[i]||'!'))i++;};
 function string():string {const start=i++;while(i<text.length){if(text[i]==='\\'){i+=2;continue;}if(text[i++]==='"')return JSON.parse(text.slice(start,i));}throw Error('Unterminated ledger JSON string');}
 function value(depth:number):void {valid(++nodes<=16384&&depth<=24,'Ledger JSON limit exceeded.');ws();if(text[i]==='{'){i++;ws();const keys=new Set<string>();if(text[i]==='}'){i++;return;}for(;;){ws();valid(text[i]==='"','Invalid JSON key.');const k=string();valid(!keys.has(k),'Duplicate JSON key.');keys.add(k);ws();valid(text[i++]===':','Invalid JSON object.');value(depth+1);ws();if(text[i]==='}'){i++;return;}valid(text[i++]===',','Invalid JSON object.');}}else if(text[i]==='['){i++;ws();if(text[i]===']'){i++;return;}for(;;){value(depth+1);ws();if(text[i]===']'){i++;return;}valid(text[i++]===',','Invalid JSON array.');}}else if(text[i]==='"')string();else{const m=/^(?:true|false|null|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?)/.exec(text.slice(i));valid(m,'Invalid JSON value.');i+=m[0].length;}}
 value(0);ws();valid(i===text.length,'Trailing JSON data.');return JSON.parse(text);
}
function textValid(value:unknown,max:number):value is string {return typeof value==='string'&&value.length>0&&Buffer.byteLength(value,'utf8')<=max&&!/[\x00-\x1f\x7f]/.test(value)&&Buffer.from(value,'utf8').toString('utf8')===value;}
function media(value:unknown):Record<string,unknown> {
 const m=fields(value,['sound','path','bytes','sha256']);
 valid(textValid(m.sound,255)&&textValid(m.path,1024)&&!/[\\:]/.test(m.path)&&m.path.split('/').every(p=>p!==''&&p!=='.'&&p!=='..'),'Invalid media target.');
 valid(Number.isSafeInteger(m.bytes)&&Number(m.bytes)>0&&Number(m.bytes)<=20*1024*1024,'Invalid media byte count.');hashString(m.sha256);return m;
}
export function parseCurrentMediaLedger(bytes:Buffer):MediaLedger {
 valid(bytes.length<=MEDIA_LEDGER_LIMIT,'Media ledger exceeds byte limit.');
 const ledger=fields(strictMediaJson(bytes),['schema','license_scope','sources']);
 valid(ledger.schema==='bugu.sme.media-source-ledger/v1'&&ledger.license_scope==='user_declarations_not_independently_verified'&&Array.isArray(ledger.sources)&&ledger.sources.length===16,'Unsupported media ledger.');
 const sounds=new Set<string>(),paths=new Set<string>();
 for(const value of ledger.sources){const e=fields(value,['sound','path','bytes','sha256','declaration'],['original_filename','license']);media({sound:e.sound,path:e.path,bytes:e.bytes,sha256:e.sha256});
  valid(!sounds.has(String(e.sound))&&!paths.has(String(e.path)),'Duplicate ledger target.');sounds.add(String(e.sound));paths.add(String(e.path));
  if(e.declaration==='existing_baseline')valid(!Object.hasOwn(e,'original_filename')&&!Object.hasOwn(e,'license'),'Baseline cannot claim a declaration.');
  else {valid(e.declaration==='user_declared'&&textValid(e.original_filename,255)&&!/[\\/]/.test(e.original_filename)&&!['.','..'].includes(e.original_filename)&&textValid(e.license,1024),'Invalid user declaration.');}
 }
 return ledger as MediaLedger;
}
/** Byte-only portable preflight. Authority must subsequently be verified natively. */
export function validateMediaLedgerInventory(bytes:Buffer|undefined,authority:Record<string,unknown>,get:(name:string)=>Buffer):void {
 const retained=authority.retained_files;valid(Array.isArray(retained),'Missing retained inventory.');
 const bindings=retained.filter(v=>v&&typeof v==='object'&&v.path===MEDIA_LEDGER_NAME);
 if(!bytes){valid(bindings.length===0,'Retained media ledger is missing.');return;}
 valid(bindings.length===1,'Media ledger missing or duplicated in authority.');const binding=fields(bindings[0],['path','bytes','sha256']);valid(binding.bytes===bytes.length&&binding.sha256===sha256(bytes),'Media ledger authority binding changed.');
 const ledger=parseCurrentMediaLedger(bytes);valid(Array.isArray(authority.sources)&&authority.sources.length===16,'Media ledger requires sixteen native sources.');
 const sources=new Map<string,Record<string,unknown>>(),paths=new Set<string>();for(const value of authority.sources){const m=media(value);valid(!sources.has(String(m.sound))&&!paths.has(String(m.path)),'Duplicate native media target.');sources.set(String(m.sound),m);paths.add(String(m.path));}
 for(const e of ledger.sources){const m=sources.get(e.sound);valid(m&&m.path===e.path&&m.bytes===e.bytes&&m.sha256===e.sha256,'Ledger differs from native media authority.');const actual=get(e.path);valid(actual.length===e.bytes&&sha256(actual)===e.sha256,'Ledger differs from current media bytes.');}
}
export async function validateCurrentMediaLedger(root:string,draft?:DraftV3):Promise<void> {
 await safeExisting(root,'directory');const file=path.join(root,MEDIA_LEDGER_NAME);let present=true;
 try {await fs.lstat(file);}catch(e){if((e as NodeJS.ErrnoException).code==='ENOENT')present=false;else throw e;}
 const authorityBytes=await readBounded(path.join(root,'source-provenance-v3.json'),256*1024);
 if(draft)valid(draft.authority_sha256===sha256(authorityBytes),'Native authority changed after reader validation.');
 const authority=fields(strictMediaJson(authorityBytes),['schema','scope','project_sha256','origin_source_sha256','policy_sha256','journal_sha256','saved_revision','generation','sources','retained_files','retained_directories']);
 const bytes=present?await readBounded(file,MEDIA_LEDGER_LIMIT):undefined,actual=new Map<string,Buffer>();
 if(bytes)for(const e of parseCurrentMediaLedger(bytes).sources)actual.set(e.path,await readBounded(path.join(root,e.path),20*1024*1024));
 validateMediaLedgerInventory(bytes,authority,name=>{const b=actual.get(name);valid(b,'Missing current media.');return b;});
}
