/** Strict FD3 sidecar parser. All native u64 values stay decimal strings, never rounded Numbers. */
import assert from 'node:assert/strict';
export const VISIBILITY_SIDECAR_MAX_BYTES=128*1024;
const U64=(1n<<64n)-1n;
function exact(v,keys){assert.ok(v&&typeof v==='object'&&!Array.isArray(v));assert.deepEqual(Object.keys(v).sort(),keys.slice().sort());}
function uint(v){assert.equal(typeof v,'string');assert.match(v,/^(0|[1-9][0-9]*)$/);const n=BigInt(v);assert.ok(n<=U64);return n;}
function nullableUint(v){if(v!==null)uint(v);}
function label(v){assert.equal(typeof v,'string');assert.match(v,/^[A-Za-z0-9_.-]{0,32}$/);}
function losslessLine(line){
 let text='',quoted=false,escape=false;
 for(let i=0;i<line.length;i++){
  const c=line[i];if(quoted){text+=c;if(escape)escape=false;else if(c==='\\')escape=true;else if(c==='"')quoted=false;continue;}
  if(c==='"'){quoted=true;text+=c;continue;}
  if(c>='0'&&c<='9'){let end=i+1;while(end<line.length&&line[end]>='0'&&line[end]<='9')end++;const value=line.slice(i,end);assert.match(value,/^(0|[1-9][0-9]*)$/);text+='"'+value+'"';i=end-1;continue;}
  assert.notEqual(c,'-','Only unsigned integer numeric tokens are allowed');text+=c;
 }
 assert.equal(quoted,false);return JSON.parse(text);
}
function anchors(rows,pid){
 const header=rows[0],footer=rows.at(-1),records=rows.slice(1,-1);
 exact(header,['event','schema','version','pid','enabled','scope','post_window_limit']);assert.equal(header.event,'diagnostic_header');assert.equal(header.schema,'bugu.graph-live-diagnostic/v1');assert.equal(uint(header.version),1n);assert.equal(uint(header.pid),BigInt(pid));assert.equal(header.enabled,true);assert.equal(header.scope,'critical-only');
 // Final native contract must explicitly advertise no attempt-history window.
 assert.equal(uint(header.post_window_limit),0n);
 let previous=0n;for(const [i,r]of records.entries()){exact(r,['event','ordinal','sequence','kind','render','control','tick','data','reason']);assert.equal(r.event,'diagnostic_record');assert.equal(uint(r.ordinal),BigInt(i));const seq=uint(r.sequence);assert.ok(seq>previous);previous=seq;label(r.kind);label(r.reason);for(const k of ['render','control','tick'])uint(r[k]);assert.ok(Array.isArray(r.data)&&r.data.length===8);r.data.forEach(uint);}
 exact(footer,['event','record_count','export_complete','cleanup_complete','critical_overflow','history_overwritten','post_window_omitted','invalid_labels','truncated','freeze_reason','first_cue','first_plan']);assert.equal(footer.event,'diagnostic_footer');assert.equal(uint(footer.record_count),BigInt(records.length));assert.ok(records.length<=64);assert.equal(footer.export_complete,true);assert.equal(footer.cleanup_complete,true);assert.equal(footer.truncated,false);for(const k of ['critical_overflow','invalid_labels','history_overwritten','post_window_omitted'])assert.equal(uint(footer[k]),0n);assert.ok(['none','minimum_crossed_first_cue','plan_crossed_first_cue'].includes(footer.freeze_reason));nullableUint(footer.first_cue);nullableUint(footer.first_plan);
 return {header,records,footer};
}
export function parseVisibilitySidecar(raw,expectedPid){
 assert.ok(Buffer.isBuffer(raw)&&raw.length>0&&raw.length<=VISIBILITY_SIDECAR_MAX_BYTES);const text=raw.toString('utf8');assert.ok(Buffer.from(text).equals(raw));assert.ok(text.endsWith('\n'),'Missing final newline');const lines=text.slice(0,-1).split('\n');assert.ok(lines.length>=4&&lines.length<=264&&lines.every(x=>x.length));const rows=lines.map(losslessLine);
 const split=rows.findIndex(x=>x.event==='diagnostic_footer');assert.ok(split>=1,'Missing anchor footer');const anchor=anchors(rows.slice(0,split+1),expectedPid),rest=rows.slice(split+1);assert.ok(rest.length>=2);const header=rest[0],footer=rest.at(-1),records=rest.slice(1,-1);
 assert.equal(header.event,'header');assert.equal(header.schema,'bugu.graph-live-visibility/v2');assert.equal(uint(header.pid),BigInt(expectedPid));let cfg=null;
 if(header.config===null){exact(header,['event','schema','pid','config']);assert.equal(records.length,0);}else{exact(header,['event','schema','pid','scope','config']);assert.equal(header.scope,'selected-handle-window-with-baselines');cfg=header.config;exact(cfg,['slot','generation','layer','first_cue','required_end','window_start','window_end']);Object.values(cfg).forEach(uint);assert.ok(uint(cfg.slot)<=4294967295n);assert.ok(uint(cfg.window_start)<=uint(cfg.first_cue)&&uint(cfg.first_cue)<=uint(cfg.window_end));}
 const seen={control:0n,render:0n},counts={control:0,render:0},baselines={control:0,render:0},baselineKinds={control:new Set(),render:new Set()};
 for(const r of records){exact(r,['owner','local_seq','kind','frame','data','baseline']);assert.ok(['control','render'].includes(r.owner));assert.ok(cfg);const seq=uint(r.local_seq);assert.ok(seq>seen[r.owner],'Local sequence must increase only within its owner');seen[r.owner]=seq;const kind=Number(uint(r.kind));assert.ok((r.owner==='control'?[0,1,5]:[2,3,4]).includes(kind));const frame=uint(r.frame);assert.ok(Array.isArray(r.data)&&r.data.length===12);r.data.forEach(uint);const base=uint(r.baseline);assert.ok(base===0n||base===1n);if(base===1n){assert.ok((r.owner==='control'?[0,1]:[2,3]).includes(kind));assert.ok(frame<uint(cfg.window_start));assert.ok(!baselineKinds[r.owner].has(kind));baselineKinds[r.owner].add(kind);baselines[r.owner]++;}else{assert.ok(frame>=uint(cfg.window_start)&&frame<=uint(cfg.window_end));counts[r.owner]++;}}
 exact(footer,['event','record_count','control_count','render_count','control_baselines','render_baselines','control_baseline_replaced','render_baseline_replaced','control_pre_window_omitted','render_pre_window_omitted','control_window_omitted','render_window_omitted','control_overflow','render_overflow','truncated','export_complete','cleanup_complete']);assert.equal(footer.event,'footer');assert.equal(uint(footer.record_count),BigInt(records.length));assert.equal(footer.export_complete,true);assert.equal(footer.cleanup_complete,true);assert.equal(footer.truncated,false,'Overflow prevents causal interpretation');
 for(const owner of ['control','render']){assert.equal(uint(footer[owner+'_count']),BigInt(counts[owner]));assert.equal(uint(footer[owner+'_baselines']),BigInt(baselines[owner]));assert.ok(counts[owner]<=(owner==='control'?64:128)&&baselines[owner]<=2);assert.equal(uint(footer[owner+'_overflow']),0n);for(const suffix of ['baseline_replaced','pre_window_omitted','window_omitted'])uint(footer[owner+'_'+suffix]);}
 const tailFields=['slot','generation','layer','produced','visible','consumed','control_consumed','required_end','onset','observed_frame'];
 const tailReasons=['not_run','state','source_bounds','frame_cut','consumption_cut','coordinate','visible','final_race','ready'];
 const tailEvidence=records.filter(r=>r.owner==='control'&&r.kind==='5').map(r=>{
  const mask=uint(r.data[11]),reason=Number(uint(r.data[10]));assert.ok(reason<tailReasons.length);assert.equal(mask&~((1n<<10n)-1n|8192n),0n,'Unknown tail validity flags');
  const known=(mask&7n)===7n;const selection=known?(r.data[0]===cfg.slot&&r.data[1]===cfg.generation&&r.data[2]===cfg.layer?'selected':'nonselected'):'unknown';
  if(reason===7)assert.equal(mask&255n,0n,'Final race must not be assigned to the last inspected layer');
  const validData=Object.fromEntries(tailFields.flatMap((name,i)=>(mask&(1n<<BigInt(i)))!==0n?[[name,r.data[i]]]:[]));
  return {owner:r.owner,local_seq:r.local_seq,frame:r.frame,reason:tailReasons[reason],selection,validData,visibleIsAdditionalFailureSnapshot:(mask&8192n)!==0n,visibilityInterpretation:(mask&8192n)!==0n?'Extra real snapshot on failed branch, not the original guard comparison':'Only fields marked valid are observations; produced is an additional Control read',evidenceType:reason===8?'successful_source_tail_proof':reason===0?'not_run':'failed_source_tail_proof',scopeNote:reason===8?'Successful source-tail proof; this snapshot identifies the last inspected layer when known, not a failing layer. It does not by itself establish target readiness.':reason===0?'No tail proof outcome was recorded; do not infer success or failure.':selection==='selected'?'This failure identifies the configured layer/handle':selection==='nonselected'?'Actual failure belongs to another layer/handle; do not attribute it to selected-handle visibility':'Identity not observed; do not attribute this cut to the last inspected or selected layer'};
 });
 return {schema:'bugu.sme.visibility-sidecar-validated/v2',u64Encoding:'decimal strings',anchor,visibility:{header,records,footer,tailEvidence},retainedWindowExportComplete:true,crossOwnerTotalOrderEstablished:false,allOriginalHistoryComplete:false,scopeNote:'Only configured handle/layer window and retained baselines. Owner-local sequences establish no cross-thread total order. Omissions and baseline replacement are explicit scope limitations.'};
}
