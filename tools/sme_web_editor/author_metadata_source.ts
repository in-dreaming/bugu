/** Narrow mirror of core/project.zig's single-line metadata envelope, not a TOML
 * interpreter. Unsupported/ambiguous syntax fails closed, never means absent. */
import {assert,sha256} from './safety.ts';
import type {DraftV3} from './contracts.ts';
import {parseFixedSidechainDefinition} from './fixed_sidechain_source.ts';
import {parseOverlayDefinition} from './stinger_source.ts';
export const SIDECHAIN_METADATA='bugu.fixed-sidechain.v1';
const trim=(s:string)=>s.replace(/^[ \t\r]+|[ \t\r]+$/g,'');
function requireSyntax(ok:unknown):asserts ok {assert(ok,'unsupported_metadata_source','Cannot prove the native author metadata envelope.',422);}
function withoutComment(line:string):string {
 let quote='',escaped=false;
 for(let i=0;i<line.length;i++){const c=line[i];if(quote){if(escaped)escaped=false;else if(quote==='"'&&c==='\\')escaped=true;else if(c===quote)quote='';}else if(c==='"'||c==="'")quote=c;else if(c==='#')return line.slice(0,i);}
 return line;
}
function stringValue(text:string):string {
 const quote=text[0];requireSyntax(quote==='"'||quote==="'");let out='';let i=1;
 while(i<text.length){let c=text[i++];if(c===quote){requireSyntax(i===text.length&&!out.includes('\0'));return out;}
  requireSyntax(c.charCodeAt(0)>=32||c==='\t');requireSyntax(c!=='\x7f');
  if(c==='\\'&&quote==='"'){requireSyntax(i<text.length);c=text[i++];const simple:Record<string,string>={b:'\b',t:'\t',n:'\n',f:'\f',r:'\r','"':'"','\\':'\\'};
   if(Object.hasOwn(simple,c)){out+=simple[c];continue;}
   requireSyntax(c==='u'||c==='U');const count=c==='u'?4:8,hex=text.slice(i,i+count);requireSyntax(hex.length===count&&/^[0-9a-fA-F]+$/.test(hex));i+=count;const cp=Number.parseInt(hex,16);requireSyntax(cp<=0x10ffff&&!(cp>=0xd800&&cp<=0xdfff));out+=String.fromCodePoint(cp);
  }else out+=c;
 }
 requireSyntax(false);
}
export function readAuthorMetadata(bytes:Buffer):Map<string,string> {
 requireSyntax(bytes.length>0&&bytes.length<=64*1024);const source=bytes.toString('utf8');requireSyntax(Buffer.from(source,'utf8').equals(bytes)&&!/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/.test(source)&&!/\r(?!\n)/.test(source));
 const entries=new Map<string,string>();let record:Record<string,string>|undefined;
 const finish=()=>{if(!record)return;requireSyntax(Object.keys(record).length===3&&record.optional==='true'&&record.id!==undefined&&record.value!==undefined&&record.id.length>0&&Buffer.byteLength(record.id)<=255&&!/[\x00-\x1f\x7f]/.test(record.id)&&!entries.has(record.id));entries.set(record.id,record.value);requireSyntax(entries.size<=256);record=undefined;};
 for(const raw of source.split('\n')){const line=trim(withoutComment(raw));if(!line)continue;
  if(line[0]==='['){finish();requireSyntax(/^\[\[[ \t]*[A-Za-z0-9_-]+[ \t]*\]\]$/.test(line));if(trim(line.slice(2,-2))==='author_metadata')record=Object.create(null);continue;}
  if(!record)continue;
  const eq=line.indexOf('=');requireSyntax(eq>0);const key=trim(line.slice(0,eq)),value=trim(line.slice(eq+1));requireSyntax((key==='id'||key==='value'||key==='optional')&&!Object.hasOwn(record,key));
  if(key==='optional'){requireSyntax(value==='true');record[key]=value;}else record[key]=stringValue(value);
 }
 finish();return entries;
}
/** Only for a no-actions native read (or a saved-only Build), never compare an
 * edited snapshot to base bytes: Undo can legitimately remove a declaration. */
export function validateSidechainBaseline(bytes:Buffer,draft:DraftV3):void {
 const metadata=readAuthorMetadata(bytes),definition=metadata.get(SIDECHAIN_METADATA);
 assert(draft.base_project_sha256===sha256(bytes)&&draft.draft_sha256===sha256(bytes)&&!draft.dirty,'preview_mismatch','Native baseline does not match retained source.',422);
 assert((definition!==undefined)===(draft.fixed_sidechain!==undefined),'preview_mismatch','Native tool omitted or invented fixed sidechain metadata.',422);
 if(definition===undefined)return;
 parseFixedSidechainDefinition(definition);const overlay=metadata.get('bugu.stinger-overlay.v1');parseOverlayDefinition(overlay);
 assert(draft.fixed_sidechain&&draft.stinger_overlay,'preview_mismatch','Native baseline omitted composition definitions.',422);
 assert(draft.fixed_sidechain?.definition===definition&&draft.fixed_sidechain.source_only===true&&draft.fixed_sidechain.runtime_qualified===false&&draft.fixed_sidechain.requires_explicit_sidechain_bundle===true&&draft.stinger_overlay?.definition===overlay&&draft.stinger_overlay.runtime_qualified===false&&draft.stinger_overlay.requires_explicit_overlay_bundle===true&&!draft.cue_timing,'preview_mismatch','Native baseline changed the exact composition definitions.',422);
}
