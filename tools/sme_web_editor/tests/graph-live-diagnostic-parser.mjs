/** Strict FD3 sidecar parser. All native u64 values stay decimal strings, never rounded Numbers. */
import assert from 'node:assert/strict';
export const SIDECAR_MAX_BYTES=128*1024;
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
export function parseDiagnosticSidecar(raw,expectedPid){
 assert.ok(Buffer.isBuffer(raw)&&raw.length>0&&raw.length<=SIDECAR_MAX_BYTES,'Sidecar size bound');
 const text=raw.toString('utf8');assert.ok(Buffer.from(text).equals(raw),'Exact UTF-8');assert.ok(text.endsWith('\n'),'Sidecar truncated final line');
 const lines=text.slice(0,-1).split('\n');assert.ok(lines.length>=2&&lines.length<=226);assert.ok(lines.every(x=>x.length>0));
 const rows=lines.map(losslessLine),header=rows[0],footer=rows.at(-1),records=rows.slice(1,-1);
 exact(header,['event','schema','version','pid','enabled','scope','post_window_limit']);
 assert.equal(header.event,'diagnostic_header');assert.equal(header.schema,'bugu.graph-live-diagnostic/v1');assert.equal(uint(header.version),1n);assert.equal(uint(header.pid),BigInt(expectedPid));assert.equal(header.enabled,true);assert.equal(header.scope,'critical-and-first-cue-window');assert.equal(uint(header.post_window_limit),32n);
 let previous=0n;
 for(const [i,r]of records.entries()){
  exact(r,['event','ordinal','sequence','kind','render','control','tick','data','reason']);assert.equal(r.event,'diagnostic_record');assert.equal(uint(r.ordinal),BigInt(i));const sequence=uint(r.sequence);assert.ok(sequence>previous,'Original sequence must increase; gaps are allowed for bounded windows');previous=sequence;label(r.kind);label(r.reason);for(const key of ['render','control','tick'])uint(r[key]);assert.ok(Array.isArray(r.data)&&r.data.length===8);r.data.forEach(uint);
 }
 exact(footer,['event','record_count','export_complete','cleanup_complete','critical_overflow','history_overwritten','post_window_omitted','invalid_labels','truncated','freeze_reason','first_cue','first_plan']);
 assert.equal(footer.event,'diagnostic_footer');assert.equal(uint(footer.record_count),BigInt(records.length));assert.equal(footer.export_complete,true,'Incomplete export');assert.equal(footer.cleanup_complete,true,'Cleanup not confirmed');
 for(const k of ['critical_overflow','history_overwritten','post_window_omitted','invalid_labels'])uint(footer[k]);
 assert.equal(footer.truncated,false,'Truncated critical evidence');assert.equal(uint(footer.critical_overflow),0n,'Critical records dropped');assert.equal(uint(footer.invalid_labels),0n,'Invalid diagnostic labels dropped');
 assert.ok(['none','minimum_crossed_first_cue','plan_crossed_first_cue'].includes(footer.freeze_reason));nullableUint(footer.first_cue);nullableUint(footer.first_plan);
 return {schema:'bugu.sme.graph-live-diagnostic-validated/v1',u64Encoding:'decimal strings',header,records,footer,retainedWindowExportComplete:true,allOriginalHistoryComplete:false,scopeNote:'Critical facts plus bounded first-cue window only; history_overwritten and post_window_omitted are disclosed normal scope limits, not truncation.'};
}
