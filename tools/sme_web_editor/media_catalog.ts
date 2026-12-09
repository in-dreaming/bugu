/** Read-only current media facts. Native preview owns authored identities;
 * historical provenance is deliberately not a current license declaration. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {assert,fields,hashString,readBounded,sha256} from './safety.ts';
import {MEDIA_LEDGER_NAME,MEDIA_LEDGER_LIMIT,parseCurrentMediaLedger,strictMediaJson,validateMediaLedgerInventory} from './media_source_ledger.ts';
import {supportsConstantTempoStingerEdit} from './graph_v3.ts';
import type {DraftV3,MediaCatalog,MediaCatalogSource} from './contracts.ts';

/** Read-only music inventory. Overlay audio is an independent retained asset,
 * never a seventeenth assignable sound or a music-ledger declaration. Inputs
 * come from the pinned native reader; this does not authorize any edit. */
export function supportsMediaCatalog(draft:DraftV3):boolean {
  return draft.schema==='bugu.sme.web-draft/v3'&&draft.fixed_meter===undefined&&draft.fixed_meter_edit===undefined&&!draft.fixed_sidechain&&
    (draft.stinger_overlay!==undefined?Boolean(draft.stinger_overlay)&&supportsConstantTempoStingerEdit(draft):draft.constant_tempo_stinger_edit===undefined&&draft.constant_tempo_stinger_arrangement===undefined);
}
export async function readMediaCatalog(root:string,draft:DraftV3,check:()=>void=()=>{}):Promise<Pick<MediaCatalog,'ledgerSha256'|'sources'>> {
  assert(supportsMediaCatalog(draft),'media_catalog_unsupported','Only ordinary, exit-Cue and explicitly versioned constant-tempo Stinger V3 music catalogs are supported.',409);
  check();
  const authorityBytes=await readBounded(path.join(root,'source-provenance-v3.json'),256*1024);
  assert(sha256(authorityBytes)===draft.authority_sha256,'media_catalog_changed','Native media authority changed.',409);
  const authority=fields(strictMediaJson(authorityBytes),['schema','scope','project_sha256','origin_source_sha256','policy_sha256','journal_sha256','saved_revision','generation','sources','retained_files','retained_directories']);
  assert(authority.schema==='bugu.sme.graph-project/v3'&&authority.project_sha256===draft.base_project_sha256&&authority.policy_sha256===draft.policy_sha256&&authority.saved_revision===draft.saved_revision,'media_catalog_changed','Media authority differs from the native draft.',409);
  assert(Array.isArray(authority.sources)&&authority.sources.length===16,'invalid_media_catalog','Expected sixteen retained sources.',409);
  let ledgerBytes:Buffer|undefined;
  try {await fs.lstat(path.join(root,MEDIA_LEDGER_NAME));ledgerBytes=await readBounded(path.join(root,MEDIA_LEDGER_NAME),MEDIA_LEDGER_LIMIT);}catch(e){if((e as NodeJS.ErrnoException).code!=='ENOENT')throw e;}
  const ledger=ledgerBytes?parseCurrentMediaLedger(ledgerBytes):undefined;
  const declared=new Map(ledger?.sources.map(row=>[row.sound,row]));
  const sounds=new Set<string>(),paths=new Set<string>(),files=new Map<string,Buffer>();
  const sources:MediaCatalogSource[]=[];
  for(const item of authority.sources) {
    check();const row=fields(item,['sound','path','bytes','sha256']);
    assert(typeof row.sound==='string'&&Buffer.byteLength(row.sound)>0&&Buffer.byteLength(row.sound)<=255&&!/[\x00-\x1f\x7f]/.test(row.sound)&&!sounds.has(row.sound),'invalid_media_catalog','Invalid or duplicate sound.',409);
    assert(typeof row.path==='string'&&row.path.length>0&&Buffer.byteLength(row.path)<=1024&&!/[\\:\x00-\x1f\x7f]/.test(row.path)&&row.path.split('/').every(part=>part!==''&&part!=='.'&&part!=='..')&&!paths.has(row.path),'invalid_media_catalog','Invalid or duplicate media path.',409);
    assert(Number.isSafeInteger(row.bytes)&&Number(row.bytes)>0&&Number(row.bytes)<=20*1024*1024,'invalid_media_catalog','Invalid source size.',409);hashString(row.sha256);
    const actual=await readBounded(path.join(root,row.path),20*1024*1024);check();
    assert(actual.length===row.bytes&&sha256(actual)===row.sha256,'media_catalog_changed','Current media differs from native authority.',409);
    sounds.add(row.sound);paths.add(row.path);files.set(row.path,actual);
    const assignments=draft.states.flatMap(state=>state.layers.filter(layer=>layer.sound_id===row.sound).map(layer=>{
      assert(layer.path===row.path,'invalid_media_catalog','Native layer path differs from retained source.',409);
      return {stateId:state.id,stateName:state.name,segmentId:state.segment_id,layerId:layer.id,layerName:layer.name,gainDb:layer.gain_db};
    }));
    const entry=declared.get(row.sound);
    sources.push({soundId:row.sound,relativePath:row.path,fileBytes:Number(row.bytes),fileSha256:String(row.sha256),assignments,
      declaration:entry?.declaration||'not_recorded',...(entry?.declaration==='user_declared'?{originalFilename:entry.original_filename!,license:entry.license!}:{})});
  }
  validateMediaLedgerInventory(ledgerBytes,authority,name=>{const bytes=files.get(name);assert(bytes,'invalid_media_catalog','Missing media.',409);return bytes;});
  const assigned=draft.states.flatMap(state=>state.layers.map(layer=>layer.sound_id));
  assert(assigned.every(id=>sounds.has(id)),'invalid_media_catalog','Draft sound coverage differs from native catalog.',409);
  if(draft.layer_membership_edit){const unused=draft.layer_membership_edit.available_sound_ids;assert(new Set([...assigned,...unused]).size===16&&unused.every(id=>sounds.has(id)),'invalid_media_catalog','Native unassigned sound pool differs from the catalog.',409);}
  check();return {ledgerSha256:ledgerBytes?sha256(ledgerBytes):null,sources};
}
