import {readAuthorMetadata,validateSidechainBaseline,SIDECHAIN_METADATA} from '../author_metadata_source.ts';
/** Source-only synthetic wire guards. Not executed and never native/DSP evidence. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {parseFixedSidechainDefinition,rejectFixedSidechainBuild} from '../fixed_sidechain_source.ts';
import {parseCommand,commandToPlanAction,validateDraft} from '../server.ts';
import {initialV3Plan,parseV3Plan,v3CommandToAction,v3RecoveryBinding,validateV3Bundle,validateOverlaySceneBundle,validateV3Runtime,validateOverlaySceneRuntime,validateV3SaveReceipt,validateV3Reopened,isV3PublishedReceipt,V3_SAVE_RECEIPT,SIDECHAIN_SAVE_RECEIPT} from '../graph_v3.ts';
import {validateStingerBundle,validateStingerRuntime} from '../stinger_bundle.ts';
import {sha256} from '../safety.ts';
import {apiError} from './test-helpers.mjs';
const h=c=>c.repeat(64);
const definition=JSON.stringify({schema:'bugu.sme.fixed-sidechain-author/v1',profile:'v3_stinger_fixed_bus_sidechain_v1',music_gain_db:-12,sidechain_enabled:true});
const overlay=JSON.stringify({schema:'bugu.sme.stinger-overlay-author/v1',stinger_id:'0000000000000101',source_path:'audio/stinger.wav',audio_sha256:h('0'),frames:1,sync:'next_beat'});
function fixture(composed=true){
 const plan=initialV3Plan(h('a'),h('b'),h('c'),7),planHash=sha256(JSON.stringify(plan)+'\n');
 const raw={schema:'bugu.sme.web-draft/v3',base_project_sha256:h('a'),draft_sha256:h('a'),policy_sha256:h('b'),authority_sha256:h('c'),plan_sha256:planHash,document_revision:7,saved_revision:7,dirty:false,source_dirty:false,history_dirty:false,can_undo:true,can_redo:false,published:false,validation_status:'not_run',generation:2,
 states:['one','two'].map(id=>({id,name:id,segment_id:`segment-${id}`,layers:[{id:`layer-${id}`,name:id,sound_id:`sound-${id}`,sound_name:id,path:`audio/${id}.wav`,gain_db:0}]})),edges:[{id:'forward',from:'one',to:'two'},{id:'back',from:'two',to:'one'}],initial_state:'one',route:{state_ids:['one','two','one'],edge_ids:['forward','back']},script_sha256:h('d'),provenance_sha256:h('e'),route_binding_sha256:h('f')};
 if(composed){raw.stinger_overlay={definition:overlay,runtime_qualified:false,requires_explicit_overlay_bundle:true};raw.fixed_sidechain={definition,source_only:true,runtime_qualified:false,requires_explicit_sidechain_bundle:true};}
 return {raw,plan,planHash};
}
const command=()=>({type:'set-fixed-sidechain',expectedDefinition:definition,musicGainDb:-18,sidechainEnabled:false,expectedSourceSha256:h('a'),expectedPolicySha256:h('b')});
test('sidechain parser accepts exact signed integer boundaries and rejects numeric lexical coercion',()=>{
 for(const [literal,expected] of [['-60',-60],['-1',-1],['0',0],['-0',0]])assert.equal(parseFixedSidechainDefinition(definition.replace('-12',literal)).music_gain_db,expected);
 assert.equal(parseFixedSidechainDefinition(definition.padEnd(1024,' ')).sidechain_enabled,true);
 for(const literal of ['-61','1','-128','128','-12.0','-1e1','0e0','-60.00000000000000001','0.00000000000000001','9007199254740993','-9007199254740993','"-12"','null','true','[]','{}','+0','01','-01'])assert.throws(()=>parseFixedSidechainDefinition(definition.replace('-12',literal)));
 assert.throws(()=>parseFixedSidechainDefinition(definition.padEnd(1025,' ')));
});
test('sidechain parser rejects duplicate escaped duplicate missing unknown wrong types and trailing values',()=>{
 for(const text of ['', '[]','null',definition+'{}',definition+'\0',definition.slice(0,-1)+',"music_gain_db":-12}',definition.replace('"profile":','"schema":"bugu.sme.fixed-sidechain-author/v1","profile":'),definition.replace('"profile":','"\\u0073chema":"bugu.sme.fixed-sidechain-author/v1","profile":'),definition.replace(',"music_gain_db":-12',''),definition.replace('music_gain_db','threshold_db'),definition.replace('sidechain_enabled','bus_id'),definition.replace(':true',':1'),definition.replace(':true',':"true"'),definition.replace('author/v1','author/v2'),definition.replace('sidechain_v1','sidechain_v2')])assert.throws(()=>parseFixedSidechainDefinition(text));
 assert.deepEqual(parseFixedSidechainDefinition(' \n'+definition+'\t'),parseFixedSidechainDefinition(definition));
});
test('sidechain command edits only an existing guarded definition and preserves audio declaration',()=>{
 const f=fixture();validateDraft(f.raw,f.plan,f.planHash);
 const c=parseCommand(command()),action=v3CommandToAction(c,f.raw);
 assert.equal(action.operation,'set_fixed_sidechain');assert.equal(action.expected_revision,7);
 assert.deepEqual(parseFixedSidechainDefinition(action.set_fixed_sidechain.definition),{...parseFixedSidechainDefinition(definition),music_gain_db:-18,sidechain_enabled:false});
 assert.equal(f.raw.stinger_overlay.definition,overlay);
 for(const patch of [{musicGainDb:-61},{musicGainDb:0.1},{musicGainDb:'-12'},{sidechainEnabled:0},{definition},{busId:1}])assert.throws(()=>parseCommand({...command(),...patch}));
 for(const patch of [{expectedSourceSha256:h('9')},{expectedPolicySha256:h('9')},{expectedDefinition:' '+definition}])assert.throws(()=>v3CommandToAction({...c,...patch},f.raw));
 assert.throws(()=>v3CommandToAction({...c,musicGainDb:-12,sidechainEnabled:true},f.raw),apiError('unchanged_sidechain'));
 for(const key of ['fixed_sidechain','stinger_overlay']){const raw=structuredClone(f.raw);delete raw[key];assert.throws(()=>v3CommandToAction(c,raw));}
 assert.throws(()=>v3CommandToAction(c,{...f.raw,cue_timing:{}}));
 assert.throws(()=>commandToPlanAction(c,7),apiError('unsupported_command',409));
});
test('sidechain plan and snapshot require exact payload and source-only flags',()=>{
 const f=fixture(),action=v3CommandToAction(command(),f.raw),plan={...f.plan,actions:[action]};
 assert.deepEqual(parseV3Plan(plan),plan);
 for(const payload of [null,{}, {definition:'{}'}, {definition,threshold:1}])assert.throws(()=>parseV3Plan({...plan,actions:[{...action,set_fixed_sidechain:payload}]}));
 assert.throws(()=>parseV3Plan({...plan,actions:[{...action,operation:'undo'}]}));
 for(const patch of [{source_only:false},{runtime_qualified:true},{requires_explicit_sidechain_bundle:false},{unknown:true},{definition:'{}'}]){const raw=structuredClone(f.raw);Object.assign(raw.fixed_sidechain,patch);assert.throws(()=>validateDraft(raw,f.plan,f.planHash));}
 for(const key of ['stinger_overlay','fixed_sidechain']){const raw=structuredClone(f.raw);if(key==='stinger_overlay'){delete raw[key];assert.throws(()=>validateDraft(raw,f.plan,f.planHash));}else{raw[key]=null;assert.throws(()=>validateDraft(raw,f.plan,f.planHash));}}
});
test('ordinary recovery graph hash remains byte-compatible and sidechain definition changes bind recovery',()=>{
 for(const variant of ['plain','overlay','layout']){
  const {raw}=fixture(false);
  if(variant==='overlay')raw.stinger_overlay={definition:overlay,runtime_qualified:false,requires_explicit_overlay_bundle:true};
  if(variant==='layout')raw.author_layout={schema:'bugu.sme.canvas-layout/v1',positions:[{state:'one',x:1,y:2}]};
  const legacy={states:raw.states,edges:raw.edges,initial_state:raw.initial_state,route:raw.route,...(raw.cue_timing?{cue_timing:raw.cue_timing}:{}),...(raw.stinger_overlay?{stinger_overlay:raw.stinger_overlay}:{}),...(raw.author_layout?.positions.length?{author_layout:raw.author_layout}:{})};
  assert.equal(v3RecoveryBinding(raw).graphHash,sha256(JSON.stringify(legacy)));
 }
 const {raw}=fixture(),before=v3RecoveryBinding(raw);for(const altered of [definition.replace('-12','-18'),definition.replace(':true',':false')]){raw.fixed_sidechain.definition=altered;assert.notEqual(v3RecoveryBinding(raw).graphHash,before.graphHash);}raw.fixed_sidechain.definition=' '+definition;
 assert.notEqual(v3RecoveryBinding(raw).graphHash,before.graphHash);
 delete raw.fixed_sidechain;assert.notEqual(v3RecoveryBinding(raw).graphHash,before.graphHash);
});
test('all old scene and Stinger media validators reject sidechain before interpreting receipts',()=>{
 for(const enabled of [true,false]){
  const {raw}=fixture();raw.fixed_sidechain.definition=definition.replace(':true',`:${enabled}`);
  for(const call of [()=>rejectFixedSidechainBuild(raw),()=>validateV3Bundle({},raw,{}),()=>validateOverlaySceneBundle(raw,{}),()=>validateV3Runtime({},raw,{},Buffer.alloc(0)),()=>validateOverlaySceneRuntime({},raw,{},Buffer.alloc(0)),()=>validateStingerBundle({},raw,{},{},256,Buffer.alloc(0),Buffer.alloc(0)),()=>validateStingerRuntime({},raw,{},Buffer.alloc(0))])assert.throws(call,apiError('unsupported_sidechain_build',409));
 }
});
function receiptFor(raw,composed=raw.fixed_sidechain!==undefined){return {schema:composed?SIDECHAIN_SAVE_RECEIPT:V3_SAVE_RECEIPT,original_modified:false,draft_saved:true,project_published:true,before_project_sha256:h('a'),after_project_sha256:raw.draft_sha256,policy_sha256:raw.policy_sha256,plan_sha256:h('8'),final_revision:raw.document_revision,generation:raw.generation+1,...(composed?{compile_validation:'fixed_sidechain_inner',runtime_qualified:false}:{})};}
test('Save receipt schemas are mutually exclusive and bind every source policy plan revision generation field',()=>{
 for(const composed of [false,true]){
  const {raw}=fixture(composed),receipt=receiptFor(raw);validateV3SaveReceipt(receipt,raw,h('a'),h('8'));
  assert.throws(()=>validateV3SaveReceipt(receiptFor(raw,!composed),raw,h('a'),h('8')));
  for(const patch of [{before_project_sha256:h('9')},{after_project_sha256:h('9')},{policy_sha256:h('9')},{plan_sha256:h('9')},{final_revision:8},{generation:4},{project_published:false},{original_modified:true},{draft_saved:false},{extra:true}])assert.throws(()=>validateV3SaveReceipt({...receipt,...patch},raw,h('a'),h('8')));
  if(composed)for(const patch of [{runtime_qualified:true},{runtime_qualified:null},{compile_validation:'ordinary_v3'}])assert.throws(()=>validateV3SaveReceipt({...receipt,...patch},raw,h('a'),h('8')));
  else assert.throws(()=>validateV3SaveReceipt({...receipt,runtime_qualified:false},raw,h('a'),h('8')));
 }
});
test('published sidechain receipt remains observed even when later semantics must fail',()=>{
 const {raw}=fixture(),wrong={...receiptFor(raw),runtime_qualified:true};
 assert.equal(isV3PublishedReceipt(wrong),true);assert.throws(()=>validateV3SaveReceipt(wrong,raw,h('a'),h('8')));
 assert.equal(isV3PublishedReceipt(receiptFor(raw,false)),true);assert.throws(()=>validateV3SaveReceipt(receiptFor(raw,false),raw,h('a'),h('8')));
 assert.equal(isV3PublishedReceipt({...wrong,project_published:false}),false);
 assert.equal(isV3PublishedReceipt({...wrong,schema:'unknown'}),false);
});
test('reopened sidechain retains exact definitions flags and native history without runtime claims',()=>{
 const {raw}=fixture(),reopened={...structuredClone(raw),generation:raw.generation+1};validateV3Reopened(reopened,raw);
 for(const patch of [{fixed_sidechain:undefined},{stinger_overlay:undefined},{generation:2},{draft_sha256:h('9')},{saved_revision:8},{policy_sha256:h('9')},{can_undo:false}])assert.throws(()=>validateV3Reopened({...reopened,...patch},raw));
 for(const patch of [{definition:' '+definition},{source_only:false},{runtime_qualified:true},{requires_explicit_sidechain_bundle:false}])assert.throws(()=>validateV3Reopened({...reopened,fixed_sidechain:{...reopened.fixed_sidechain,...patch}},raw));
 assert.throws(()=>validateV3Reopened({...reopened,stinger_overlay:{...reopened.stinger_overlay,definition:' '+overlay}},raw));
});

test('native metadata scanner handles comments and decoded ids without an absence fallback',()=>{
 const entry=(id,value)=>`[[ author_metadata ]]\nid = ${id}\noptional = true\nvalue = ${JSON.stringify(value)}\n`;
 const source=Buffer.from(`# [[author_metadata]]\n[[states]]\nid = 'state#one' # comment\n${entry('"bugu\\u002efixed-sidechain\\U0000002ev1"',definition)}${entry("'bugu.stinger-overlay.v1'",overlay)}${entry("'unknown\\literal'",'a#b"c\\d')}`);
 const entries=readAuthorMetadata(source);assert.equal(entries.get(SIDECHAIN_METADATA),definition);assert.equal(entries.get('unknown\\literal'),'a#b"c\\d');
 for(const bad of [source.toString()+entry('"bugu.fixed-sidechain.v1"',definition),entry('"bugu\\uD800fixed"',definition),entry('"bugu\\U00110000fixed"',definition),entry('"bugu\\qfixed"',definition),entry('"bugu.fixed-sidechain.v1"',definition).replace('optional = true','optional = false'),entry('"bugu.fixed-sidechain.v1"',definition).replace('id =','"id" ='),entry('"bugu.fixed-sidechain.v1"',definition).replace('[[ author_metadata ]]','[[ "author_metadata" ]]'),entry('"bugu.fixed-sidechain.v1"',definition).replace('optional = true\n',''),entry('"bugu.fixed-sidechain.v1"',definition)+'\0','# comment\r[[states]]',`[[author_metadata]]\nid = '''multiline'''\noptional = true\nvalue = 'x'`])assert.throws(()=>readAuthorMetadata(Buffer.from(bad)));
 assert.throws(()=>readAuthorMetadata(Buffer.from([0xff])));
 assert.equal(readAuthorMetadata(Buffer.from("[[states]]\nid = 'ordinary'\n# bugu.fixed-sidechain.v1\n")).size,0);
});
test('no-actions source baseline rejects old native omission and binds exact source and definitions',()=>{
 const source=Buffer.from(`[[author_metadata]]\nid = 'bugu.fixed-sidechain.v1'\noptional = true\nvalue = ${JSON.stringify(definition)}\n[[author_metadata]]\nid = 'bugu.stinger-overlay.v1'\noptional = true\nvalue = ${JSON.stringify(overlay)}\n`);
 const {raw}=fixture();raw.base_project_sha256=raw.draft_sha256=sha256(source);assert.doesNotThrow(()=>validateSidechainBaseline(source,raw));
 for(const edit of [d=>delete d.fixed_sidechain,d=>d.fixed_sidechain.definition=definition.replace('-12','-18'),d=>delete d.stinger_overlay,d=>d.draft_sha256=h('a'),d=>d.dirty=true,d=>d.fixed_sidechain.runtime_qualified=true,d=>d.fixed_sidechain.source_only=false,d=>d.fixed_sidechain.requires_explicit_sidechain_bundle=false]){const d=structuredClone(raw);edit(d);assert.throws(()=>validateSidechainBaseline(source,d));}
 const plain=Buffer.from("[[states]]\nid = 'ordinary'\n");const d=fixture(false).raw;d.base_project_sha256=d.draft_sha256=sha256(plain);assert.doesNotThrow(()=>validateSidechainBaseline(plain,d));d.fixed_sidechain=raw.fixed_sidechain;assert.throws(()=>validateSidechainBaseline(plain,d));
});
