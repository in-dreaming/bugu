import {parseAuthoredTimingInput,parseAuthoredTimingDraft,validateAuthoredTimingEdit} from './authored_timing.ts';
import {isFixedMeter,sameFixedMeter} from './fixed_meter.ts';
import {sameConstantTempo,isConstantTempo,isConstantTempoBpm,type ConstantTempoBpm} from './constant_tempo.ts';
import {manifestJson} from './stem_upload.ts';
import {isDeepStrictEqual} from 'node:util';
import {parseFixedSidechainDefinition,musicGainDb,sidechainEnabled,rejectFixedSidechainBuild} from './fixed_sidechain_source.ts';
import {parseOverlayDefinition,overlayId,overlaySync} from './stinger_source.ts';
/** Strict, explicit V3 wire guards. The pinned native owner interprets/replays source. */
import path from 'node:path';
import { LIMITS } from './contracts.ts';
import type { Command, DraftV3, PlanV3, RetargetCommand, V3EditCommand, V3PlanAction } from './contracts.ts';
import { assert, fields, hashString, positive, record, sha256 } from './safety.ts';
export const V3_PLAN = 'bugu.sme.scene-edit/v3' as const;
export const V3_DRAFT = 'bugu.sme.web-draft/v3' as const;
type GraphStateForCue={id:string;segment_id:string};
function authored(value: unknown): string { assert(typeof value==='string'&&Buffer.byteLength(value)>0&&Buffer.byteLength(value)<=255&&!/[\x00-\x1f\x7f]/.test(value),'invalid_identity','Invalid authored identity.');return value; }
function actionId(value:unknown):string {const id=authored(value);assert(Buffer.byteLength(id)<=128,'invalid_identity','V3 command IDs cannot exceed 128 UTF-8 bytes.');return id;}
/** Explicit variants retain exact field inventories and duplicate-key rejection. */
export function parseV3Policy(text:string):void {assert(parseV3PolicyFacts(text).mode==='ordinary','invalid_v3_policy','Explicit profile requires its aware entry point.');}
export function parseSupportedV3Policy(text:string):boolean {return parseV3PolicyFacts(text).mode==='cue';}
export function parseV3PolicyFacts(text:string):{mode:'ordinary'|'cue'|'constant'|'meter'|'authored';bpm?:ConstantTempoBpm} {
 assert(Buffer.byteLength(text)>0&&Buffer.byteLength(text)<=16*1024,'invalid_v3_policy','Invalid V3 author policy.');
 let p:Record<string,unknown>;try{p=record(manifestJson(Buffer.from(text)));}catch{assert(false,'invalid_v3_policy','Invalid or duplicate V3 author policy.');}
 if(p.schema==='bugu.sme.authored-scene-policy/v1'){fields(p,['schema','max_regions','max_source_frames']);assert(Number.isSafeInteger(p.max_regions)&&Number(p.max_regions)>=1&&Number(p.max_regions)<=8&&Number.isSafeInteger(p.max_source_frames)&&Number(p.max_source_frames)>=1&&Number(p.max_source_frames)<=384000,'invalid_v3_policy','Invalid authored timing limits.');return {mode:'authored'};}
 const meter=p.profile==='bounded-directed-fixed-meter/v1';
 const constant=p.profile==='bounded-directed-constant-tempo/v1';
 const keys=meter?['schema','profile','generator','default_route','bpm','bpm_unit','meter_numerator','meter_denominator','beat_groups']:constant?['schema','profile','generator','default_route','bpm']:['schema','profile','generator','default_route'];
 assert(Object.keys(p).sort().join()===keys.sort().join(),'invalid_v3_policy','Unsupported V3 author policy fields.');
 const cue=p.profile==='bounded-directed-cue-exit/v1'&&p.generator==='bugu.sme.graph-cue-preview/v1';
 const ordinary=p.profile==='bounded-directed-scene/v1'&&p.generator==='bugu.sme.graph-preview/v1';
 assert(p.schema==='bugu.sme.scene-author/v3'&&p.default_route==='lowest-edge-id/v1'&&(ordinary||cue||(meter&&p.generator==='bugu.sme.graph-fixed-meter-preview/v1'&&p.bpm===120&&p.bpm_unit==='quarter'&&p.meter_numerator===6&&p.meter_denominator===8&&isDeepStrictEqual(p.beat_groups,[3,3]))||(constant&&p.generator==='bugu.sme.graph-constant-tempo-preview/v1'&&isConstantTempoBpm(p.bpm))),'invalid_v3_policy','Unsupported V3 author policy.');
 return meter?{mode:'meter'}:constant?{mode:'constant',bpm:p.bpm as ConstantTempoBpm}:{mode:cue?'cue':'ordinary'};
}
export function assertV3PolicyTiming(text:string,draft:DraftV3):ReturnType<typeof parseV3PolicyFacts> {
 const policy=parseV3PolicyFacts(text);
 assert((policy.mode==='authored')===supportsAuthoredTimingEdit(draft),'preview_mismatch','Authored policy and isolated role disagree.',422);
 assert((policy.mode==='meter')===(draft.fixed_meter!==undefined)&&(policy.mode!=='meter'||isFixedMeter(draft.fixed_meter))&&(policy.mode==='cue')===(draft.cue_timing!==undefined)&&(policy.mode==='constant')===(draft.constant_tempo!==undefined)&&(policy.mode!=='constant'||isConstantTempo(draft.constant_tempo)&&draft.constant_tempo.bpm===policy.bpm),'preview_mismatch','Native profile timing and exact policy disagree.',422);
 return policy;
}
export function parseRetarget(value:unknown):RetargetCommand {
  const r=fields(value,['type','edgeId','expectedFrom','expectedTo','newFrom','newTo','expectedSourceSha256','expectedPolicySha256']);
  assert(r.type==='retarget','invalid_command','Expected a V3 retarget command.');
  const c:RetargetCommand={type:'retarget',edgeId:actionId(r.edgeId),expectedFrom:actionId(r.expectedFrom),expectedTo:actionId(r.expectedTo),newFrom:actionId(r.newFrom),newTo:actionId(r.newTo),expectedSourceSha256:hashString(r.expectedSourceSha256),expectedPolicySha256:hashString(r.expectedPolicySha256)};
  assert(c.newFrom!==c.newTo&&(c.newFrom!==c.expectedFrom||c.newTo!==c.expectedTo),'invalid_retarget','Choose changed, different edge endpoints.');return c;
}
function newStateId(value:unknown):string {
  const id=actionId(value);assert(/^[A-Za-z][A-Za-z0-9_-]{0,31}$/.test(id),'invalid_state_id','New state IDs must start with an ASCII letter and contain 1–32 letters, digits, underscores or hyphens.');return id;
}
function newEdgeId(value:unknown):string {
  const id=actionId(value);actionId(id+'-path');return id;
}
function coordinate(value:unknown):number { assert(Number.isSafeInteger(value)&&Number(value)>=0&&Number(value)<=4096,'invalid_position','Canvas coordinates must be integers from 0 to 4096.'); return Number(value); }
function cueTick(value:unknown):number { assert(Number.isSafeInteger(value)&&Number(value)>=2880&&Number(value)<=4608,'invalid_cue_tick','Exit Cue tick must be an integer from 2880 to 4608.');return Number(value); }
function layerGain(value:unknown):number { assert(Number.isSafeInteger(value)&&Number(value)>=-60&&Number(value)<=0,'invalid_layer_gain','Track gain must be an integer from -60 to 0 dB.');return Number(value); }
function membershipId(value:unknown):string { const id=authored(value);assert(Buffer.from(id,'utf8').toString('utf8')===id,'invalid_identity','Track membership identities must contain valid Unicode scalar values.');return id; }
function membershipActionId(value:unknown):string { return actionId(membershipId(value)); }
function newLayerId(value:unknown):string { const id=membershipActionId(value);assert(!/[\u0080-\u009f]/.test(id),'invalid_identity','New track IDs cannot contain C1 control characters.');return id; }
function layerCount(value:unknown):number { assert(Number.isSafeInteger(value)&&Number(value)>=1&&Number(value)<=4,'invalid_layer_count','Track count must be an integer from 1 to 4.');return Number(value); }
export function parseV3Command(value:unknown):V3EditCommand {
  const r=record(value);
  if(r.type==='retarget')return parseRetarget(r);
  const common=['type','expectedSourceSha256','expectedPolicySha256'];
  const binding={expectedSourceSha256:hashString(r.expectedSourceSha256),expectedPolicySha256:hashString(r.expectedPolicySha256)};
  if(r.type==='set-authored-timing'){fields(r,[...common,'timing']);return {type:r.type,...binding,timing:parseAuthoredTimingInput(r.timing)};}
  if(r.type==='add-layer'||r.type==='remove-layer'){
    fields(r,[...common,'stateId','segmentId','layerId','expectedLayerCount',...(r.type==='add-layer'?['soundId']:['expectedSoundId','expectedGainDb'])]);
    const target={...binding,stateId:actionId(r.stateId),segmentId:actionId(r.segmentId),layerId:membershipActionId(r.layerId),expectedLayerCount:layerCount(r.expectedLayerCount)};
    if(r.type==='add-layer'){assert(target.expectedLayerCount<4,'graph_limit','A state cannot contain more than four tracks.');return {type:r.type,...target,layerId:newLayerId(r.layerId),soundId:membershipActionId(r.soundId)};}
    assert(target.expectedLayerCount>1,'graph_limit','A state must retain at least one track.');
    return {type:r.type,...target,expectedSoundId:membershipActionId(r.expectedSoundId),expectedGainDb:layerGain(r.expectedGainDb)};
  }
  if(r.type==='swap-layer-sounds'){
    fields(r,[...common,'stateAId','segmentAId','layerAId','expectedSoundAId','stateBId','segmentBId','layerBId','expectedSoundBId']);
    const c={type:r.type,...binding,stateAId:actionId(r.stateAId),segmentAId:actionId(r.segmentAId),layerAId:actionId(r.layerAId),expectedSoundAId:actionId(r.expectedSoundAId),stateBId:actionId(r.stateBId),segmentBId:actionId(r.segmentBId),layerBId:actionId(r.layerBId),expectedSoundBId:actionId(r.expectedSoundBId)} as const;
    assert(c.stateAId!==c.stateBId&&c.layerAId!==c.layerBId&&c.expectedSoundAId!==c.expectedSoundBId,'invalid_sound_swap','Choose distinct tracks and sounds in different states.');return c;
  }
  if(r.type==='set-initial-state'){
    fields(r,[...common,'expectedInitialStateId','initialStateId']);
    const c={type:r.type,...binding,expectedInitialStateId:actionId(r.expectedInitialStateId),initialStateId:actionId(r.initialStateId)} as const;
    assert(c.expectedInitialStateId!==c.initialStateId,'unchanged_initial_state','Choose a different initial state.');return c;
  }
  if(r.type==='set-layer-gain'){
    fields(r,[...common,'stateId','segmentId','layerId','expectedGainDb','gainDb']);
    const c={type:r.type,...binding,stateId:actionId(r.stateId),segmentId:actionId(r.segmentId),layerId:actionId(r.layerId),expectedGainDb:layerGain(r.expectedGainDb),gainDb:layerGain(r.gainDb)} as const;
    assert(c.expectedGainDb!==c.gainDb,'unchanged_layer_gain','Change the track gain before applying.');return c;
  }
  if(r.type==='set-fixed-sidechain'){
    fields(r,[...common,'expectedDefinition','musicGainDb','sidechainEnabled']);parseFixedSidechainDefinition(r.expectedDefinition);
    return {type:r.type,...binding,expectedDefinition:r.expectedDefinition as string,musicGainDb:musicGainDb(r.musicGainDb),sidechainEnabled:sidechainEnabled(r.sidechainEnabled)};
  }
  if(r.type==='set-stinger-overlay'){
    fields(r,[...common,'expectedDefinition','stingerId','sync']);parseOverlayDefinition(r.expectedDefinition);
    return {type:r.type,...binding,expectedDefinition:r.expectedDefinition as string,stingerId:overlayId(r.stingerId),sync:overlaySync(r.sync)};
  }
  if(r.type==='set-exit-cue'){
    fields(r,[...common,'stateId','segmentId','cueId','expectedTick','tick']);
    return {type:r.type,...binding,stateId:actionId(r.stateId),segmentId:actionId(r.segmentId),cueId:actionId(r.cueId),expectedTick:cueTick(r.expectedTick),tick:cueTick(r.tick)};
  }
  if(r.type==='set-node-position'){
    fields(r,[...common,'stateId','x','y']);
    return {type:r.type,...binding,stateId:actionId(r.stateId),x:coordinate(r.x),y:coordinate(r.y)};
  }
  if(r.type==='split-state'){
    fields(r,[...common,'stateId','layerId','newStateId','newEdgeId']);
    return {type:r.type,...binding,stateId:actionId(r.stateId),layerId:actionId(r.layerId),newStateId:newStateId(r.newStateId),newEdgeId:newEdgeId(r.newEdgeId)};
  }
  if(r.type==='merge-state'){
    fields(r,[...common,'stateId','expectedPredecessorId','expectedEdgeId']);
    const c:V3EditCommand={type:r.type,...binding,stateId:actionId(r.stateId),expectedPredecessorId:actionId(r.expectedPredecessorId),expectedEdgeId:actionId(r.expectedEdgeId)};
    assert(c.stateId!==c.expectedPredecessorId,'invalid_merge','A state cannot merge into itself.');return c;
  }
  if(r.type==='add-edge'){
    fields(r,[...common,'edgeId','fromId','toId']);
    const c:V3EditCommand={type:r.type,...binding,edgeId:newEdgeId(r.edgeId),fromId:actionId(r.fromId),toId:actionId(r.toId)};
    assert(c.fromId!==c.toId,'invalid_edge','Self-edges are not supported.');return c;
  }
  fields(r,[...common,'edgeId','expectedFrom','expectedTo']);
  assert(r.type==='remove-edge','invalid_command','Unsupported V3 command.');
  const c:V3EditCommand={type:r.type,...binding,edgeId:actionId(r.edgeId),expectedFrom:actionId(r.expectedFrom),expectedTo:actionId(r.expectedTo)};
  assert(c.expectedFrom!==c.expectedTo,'invalid_edge','Self-edges are not supported.');return c;
}
/** A conservative metadata guard, not an alternate source editor or native authority. */
function graphReachable(states:Iterable<string>,edges:Iterable<{from:string;to:string}>,initial:string):boolean {
  const ids=new Set(states),all=[...edges],seen=new Set([initial]);
  for(let i=0;i<ids.size;i++)for(const e of all)if(seen.has(e.from))seen.add(e.to);
  return ids.has(initial)&&[...ids].every(id=>seen.has(id));
}
function guardGraph(states:DraftV3['states'],edges:DraftV3['edges'],initial:string):void {
  assert(states.length>=2&&states.length<=8&&edges.length>=1&&edges.length<=8,'graph_limit','V3 requires 2–8 states and 1–8 edges.');
  const stateIds=new Set(states.map(s=>s.id)),pairs=new Set<string>();
  assert(states.every(s=>s.layers.length>=1&&s.layers.length<=4)&&states.reduce((n,s)=>n+s.layers.length,0)<=16,'graph_limit','V3 requires 1–4 tracks per state and at most 16 total.');
  for(const e of edges){const pair=JSON.stringify([e.from,e.to]);assert(stateIds.has(e.from)&&stateIds.has(e.to)&&e.from!==e.to&&!pairs.has(pair),'invalid_edge','Edges must use different existing states without duplicate endpoint pairs.');pairs.add(pair);}
  assert(graphReachable(stateIds,edges,initial),'unreachable_graph','Every state must remain reachable from the initial state.');
}
function reserveVisibleIds(draft:DraftV3,created:string[]):void {
  const existing=new Set(draft.states.flatMap(s=>[s.id,s.segment_id,...s.layers.flatMap(l=>[l.id,l.sound_id])]).concat(draft.edges.map(e=>e.id),draft.layer_membership_edit?.available_sound_ids??[],draft.cue_timing?.states.map(c=>c.cue)??[]));
  assert(new Set(created).size===created.length&&created.every(id=>!existing.has(id)),'identity_collision','New and generated IDs must be distinct and unused. The native source owner also checks hidden identities.');
}
/** This additive native capability never infers permission from timing alone. */
export function supportsConstantTempoStingerSidechainEdit(draft:DraftV3):boolean {const cap=draft.constant_tempo_stinger_sidechain_edit;return isConstantTempo(draft.constant_tempo)&&cap!==undefined&&cap!==null&&Object.keys(cap).length===1&&cap.schema==='bugu.sme.constant-tempo-stinger-sidechain-edit/v1'&&draft.stinger_overlay!==undefined&&draft.fixed_sidechain!==undefined&&!draft.cue_timing&&!draft.fixed_meter&&!draft.constant_tempo_stinger_edit&&!draft.constant_tempo_stinger_arrangement;}
export function supportsConstantTempoStingerEdit(draft:DraftV3):boolean {
  const cap=draft.constant_tempo_stinger_edit;
  return isConstantTempo(draft.constant_tempo)&&cap!==undefined&&cap!==null&&Object.keys(cap).length===1&&Object.hasOwn(cap,'schema')&&cap.schema==='bugu.sme.constant-tempo-stinger-edit/v1'&&draft.stinger_overlay!==undefined&&!draft.cue_timing&&!draft.fixed_sidechain;
}
export function supportsConstantTempoStingerArrangement(draft:DraftV3):boolean {
  const cap=draft.constant_tempo_stinger_arrangement;
  return supportsConstantTempoStingerEdit(draft)&&cap!==undefined&&cap!==null&&Object.keys(cap).length===1&&Object.hasOwn(cap,'schema')&&cap.schema==='bugu.sme.constant-tempo-stinger-arrangement/v1';
}
export function supportsConstantTempoEdit(draft:DraftV3):boolean {
  const cap=draft.constant_tempo_edit;
  return isConstantTempo(draft.constant_tempo)&&cap!==undefined&&cap!==null&&Object.keys(cap).length===1&&Object.hasOwn(cap,'schema')&&cap.schema==='bugu.sme.constant-tempo-edit/v1'&&!draft.cue_timing&&!draft.stinger_overlay&&!draft.fixed_sidechain;
}
export function supportsFixedMeterEdit(draft:DraftV3):boolean {const cap=draft.fixed_meter_edit;return isFixedMeter(draft.fixed_meter)&&cap!==undefined&&cap!==null&&Object.keys(cap).length===1&&Object.hasOwn(cap,'schema')&&cap.schema==='bugu.sme.fixed-meter-edit/v1'&&!draft.constant_tempo&&!draft.cue_timing&&!draft.stinger_overlay&&!draft.fixed_sidechain;}
export function supportsAuthoredTimingEdit(draft:DraftV3):boolean {return draft.authored_timing_edit?.schema==='bugu.sme.authored-timing-edit/v1'&&Object.keys(draft.authored_timing_edit).length===1&&draft.authored_timing!==undefined&&!Object.keys(draft).some(k=>k.startsWith('constant_tempo')||k.startsWith('fixed_meter')||['cue_timing','layer_membership_edit','layer_sound_swap','initial_state_edit','layer_gain_edit'].includes(k));}
export function assertConstantTempoCommand(command:Command,draft:DraftV3):void {
  if(draft.authored_timing!==undefined||draft.authored_timing_edit!==undefined){assert(supportsAuthoredTimingEdit(draft)&&['set-authored-timing','set-node-position','undo','redo'].includes(command.type),'unsupported_command','Authored timing supports only its complete timing table, layout and undo/redo.',409);return;}
  assert(command.type!=='set-authored-timing','unsupported_command','This author role does not support authored timing edits.',409);
  if(draft.fixed_meter!==undefined||draft.fixed_meter_edit!==undefined){assert(supportsFixedMeterEdit(draft)&&['set-layer-gain','undo','redo','retarget','split-state','merge-state','add-edge','remove-edge','set-node-position','set-initial-state','swap-layer-sounds','add-layer','remove-layer'].includes(command.type),'unsupported_command','Fixed-meter only supports its explicit graph arrangement operations.',409);return;}
  if(supportsConstantTempoStingerSidechainEdit(draft)){assert(['set-node-position','set-fixed-sidechain','undo','redo'].includes(command.type),'unsupported_command','This explicit sidechain role supports only layout, fixed sidechain and undo/redo.',409);return;}
  if(!draft.constant_tempo)return;
  const basic=['set-layer-gain','undo','redo',...(supportsConstantTempoStingerEdit(draft)?['set-stinger-overlay']:[])];
  const arrangement=['retarget','split-state','merge-state','add-edge','remove-edge','set-node-position','set-initial-state','swap-layer-sounds','add-layer','remove-layer'];
  assert(basic.includes(command.type)||((supportsConstantTempoEdit(draft)||supportsConstantTempoStingerArrangement(draft))&&arrangement.includes(command.type)),'unsupported_command','This native constant-tempo capability does not support the requested edit.',409);
}
export function v3CommandToAction(command:Command,draft:DraftV3):V3PlanAction {
  assertConstantTempoCommand(command,draft);
  assert(command.type==='set-authored-timing'||command.type==='set-initial-state'||command.type==='add-layer'||command.type==='remove-layer'||command.type==='swap-layer-sounds'||command.type==='set-layer-gain'||command.type==='set-fixed-sidechain'||command.type==='set-stinger-overlay'||command.type==='set-exit-cue'||command.type==='set-node-position'||command.type==='retarget'||command.type==='split-state'||command.type==='merge-state'||command.type==='add-edge'||command.type==='remove-edge'||command.type==='undo'||command.type==='redo','unsupported_command','V3 supports bounded graph edits, undo and redo.',409);
  const base={expected_revision:draft.document_revision,expected_source_sha256:draft.draft_sha256};
  if(command.type==='undo'||command.type==='redo')return {operation:command.type,...base};
  const c=parseV3Command(command);
  assert(c.expectedSourceSha256===draft.draft_sha256&&c.expectedPolicySha256===draft.policy_sha256,'stale_graph','The graph or policy changed. Refresh before editing.',409);
  if(c.type==='set-authored-timing'){assert(supportsAuthoredTimingEdit(draft)&&draft.authored_timing,'unsupported_command','Authored timing role required.',409);return {operation:'set_authored_timing',...base,set_authored_timing:validateAuthoredTimingEdit(c.timing,draft.authored_timing)};}
  if(c.type==='add-layer'||c.type==='remove-layer'){
    assert(draft.layer_membership_edit&&(!draft.stinger_overlay||supportsConstantTempoStingerArrangement(draft))&&!draft.fixed_sidechain,'unsupported_command','This native tool or profile does not support V3 track membership editing.',409);
    validateMembershipCapability(draft.layer_membership_edit,draft.states);
    const state=draft.states.find(s=>s.id===c.stateId);
    assert(state&&state.segment_id===c.segmentId&&state.layers.length===c.expectedLayerCount,'stale_layer','The selected state, segment or track count changed. Refresh before editing.',409);
    if(c.type==='add-layer'){
      assert(draft.layer_membership_edit.available_sound_ids.includes(c.soundId),'unavailable_sound','Choose an unassigned retained sound.',409);
      reserveVisibleIds(draft,[c.layerId]);
      assert(draft.states.reduce((n,s)=>n+s.layers.length,0)<16,'graph_limit','The graph cannot contain more than sixteen tracks.');
      return {operation:'add_layer',...base,add_layer:{state:c.stateId,segment:c.segmentId,layer:c.layerId,sound:c.soundId,expected_layer_count:c.expectedLayerCount}};
    }
    const layer=state.layers.find(l=>l.id===c.layerId);
    assert(layer&&layer.sound_id===c.expectedSoundId,'stale_layer_sound','The selected track or sound changed. Refresh before editing.',409);
    assert(layer.gain_db===c.expectedGainDb,'stale_layer_gain','The selected track gain changed. Refresh before editing.',409);
    return {operation:'remove_layer',...base,remove_layer:{state:c.stateId,segment:c.segmentId,layer:c.layerId,expected_sound:c.expectedSoundId,expected_gain_db:c.expectedGainDb,expected_layer_count:c.expectedLayerCount}};
  }
  if(c.type==='swap-layer-sounds'){
    assert(draft.layer_sound_swap?.schema==='bugu.sme.layer-sound-swap/v1'&&draft.layer_sound_swap.different_states===true&&(!draft.stinger_overlay||supportsConstantTempoStingerArrangement(draft))&&!draft.fixed_sidechain,'unsupported_command','This native tool or profile does not support V3 sound swaps.',409);
    for(const [stateId,segmentId,layerId,soundId] of [[c.stateAId,c.segmentAId,c.layerAId,c.expectedSoundAId],[c.stateBId,c.segmentBId,c.layerBId,c.expectedSoundBId]]){
      const state=draft.states.find(s=>s.id===stateId),layer=state?.layers.find(l=>l.id===layerId);
      assert(state&&state.segment_id===segmentId&&layer,'stale_layer','The selected track membership changed. Refresh before editing.',409);
      assert(layer.sound_id===soundId,'stale_layer_sound','The selected sound changed. Refresh before editing.',409);
    }
    return {operation:'swap_layer_sounds',...base,swap_layer_sounds:{state_a:c.stateAId,segment_a:c.segmentAId,layer_a:c.layerAId,expected_sound_a:c.expectedSoundAId,state_b:c.stateBId,segment_b:c.segmentBId,layer_b:c.layerBId,expected_sound_b:c.expectedSoundBId}};
  }
  if(c.type==='set-initial-state'){
    assert(draft.initial_state_edit?.schema==='bugu.sme.initial-state-edit/v1'&&(!draft.stinger_overlay||supportsConstantTempoStingerArrangement(draft))&&!draft.fixed_sidechain,'unsupported_command','This native tool or profile does not support initial state editing.',409);
    assert(c.expectedInitialStateId===draft.initial_state,'stale_initial_state','The initial state changed. Refresh before editing.',409);
    assert(draft.states.some(state=>state.id===c.initialStateId),'invalid_initial_state','Choose an existing state.');
    guardGraph(draft.states,draft.edges,c.initialStateId);
    return {operation:'set_initial_state',...base,set_initial_state:{expected_initial_state:c.expectedInitialStateId,initial_state:c.initialStateId}};
  }
  if(c.type==='set-layer-gain'){
    assert(draft.layer_gain_edit?.schema==='bugu.sme.layer-gain-edit/v1'&&draft.layer_gain_edit.min_db===-60&&draft.layer_gain_edit.max_db===0&&draft.layer_gain_edit.step_db===1&&(!draft.stinger_overlay||supportsConstantTempoStingerEdit(draft))&&!draft.fixed_sidechain,'unsupported_command','This native tool does not support V3 track gain editing.',409);
    const state=draft.states.find(s=>s.id===c.stateId),layer=state?.layers.find(l=>l.id===c.layerId);
    assert(state&&state.segment_id===c.segmentId&&layer,'stale_layer','The track is no longer in the selected state and segment.',409);
    assert(layer.gain_db===c.expectedGainDb,'stale_layer_gain','The track gain changed. Refresh before editing.',409);
    return {operation:'set_layer_gain',...base,set_layer_gain:{state:c.stateId,segment:c.segmentId,layer:c.layerId,expected_gain_db:c.expectedGainDb,gain_db:c.gainDb}};
  }
  if(c.type==='set-fixed-sidechain'){
    assert(draft.fixed_sidechain&&draft.stinger_overlay&&!draft.cue_timing,'unsupported_sidechain','Only an existing fixed V3 sidechain with retained Stinger can be edited.',409);
    assert(c.expectedDefinition===draft.fixed_sidechain.definition,'stale_sidechain','The sidechain definition changed.',409);
    const old=parseFixedSidechainDefinition(c.expectedDefinition);parseOverlayDefinition(draft.stinger_overlay.definition);
    assert(old.music_gain_db!==c.musicGainDb||old.sidechain_enabled!==c.sidechainEnabled,'unchanged_sidechain','Change the Music gain or sidechain enable.');
    return {operation:'set_fixed_sidechain',...base,set_fixed_sidechain:{definition:JSON.stringify({...old,music_gain_db:c.musicGainDb,sidechain_enabled:c.sidechainEnabled})}};
  }
  if(c.type==='set-stinger-overlay'){
    assert(draft.stinger_overlay&&!draft.cue_timing,'unsupported_overlay','Only existing fixed V3 Stinger definitions can be edited.',409);
    assert(c.expectedDefinition===draft.stinger_overlay.definition,'stale_overlay','The Stinger definition changed.',409);
    const old=parseOverlayDefinition(c.expectedDefinition);assert(old.stinger_id!==c.stingerId||old.sync!==c.sync,'unchanged_overlay','Change the Stinger ID or sync.');
    return {operation:'set_stinger_overlay',...base,set_stinger_overlay:{definition:JSON.stringify({...old,stinger_id:c.stingerId,sync:c.sync})}};
  }
  if(c.type==='set-exit-cue'){
    assert(draft.cue_timing!==undefined,'unsupported_command','This project does not explicitly enable exit Cue editing.',409);
    const old=draft.cue_timing.states.find(s=>s.state===c.stateId);
    assert(old&&old.segment===c.segmentId&&old.cue===c.cueId&&old.tick===c.expectedTick,'stale_cue','The exit Cue identity or tick changed.',409);
    assert(c.tick!==old.tick,'invalid_cue_tick','Choose a changed exit Cue tick.');
    return {operation:'set_exit_cue',...base,set_exit_cue:{state:c.stateId,segment:c.segmentId,cue:c.cueId,expected_tick:c.expectedTick,tick:c.tick}};
  }
  if(c.type==='set-node-position'){
    assert(draft.author_layout!==undefined,'unsupported_command','The pinned V3 tool does not expose author layout editing.',409);
    assert(draft.states.some(s=>s.id===c.stateId),'stale_graph','Unknown current state.',409);
    const old=draft.author_layout?.positions.find(p=>p.state===c.stateId);
    assert(!old||old.x!==c.x||old.y!==c.y,'invalid_position','Choose a changed position.');
    return {operation:'set_node_position',...base,set_node_position:{state:c.stateId,x:c.x,y:c.y}};
  }
  if(c.type==='retarget'){
    const edge=draft.edges.find(e=>e.id===c.edgeId);
    assert(edge&&edge.from===c.expectedFrom&&edge.to===c.expectedTo,'stale_graph','The edge changed. Refresh before editing.',409);
    assert(draft.states.some(s=>s.id===c.newFrom)&&draft.states.some(s=>s.id===c.newTo),'invalid_retarget','Unknown graph endpoint.');
    guardGraph(draft.states,draft.edges.map(e=>e===edge?{...e,from:c.newFrom,to:c.newTo}:e),draft.initial_state);
    return {operation:'retarget',...base,retarget:{edge:c.edgeId,expected_from:c.expectedFrom,expected_to:c.expectedTo,new_from:c.newFrom,new_to:c.newTo}};
  }
  if(c.type==='split-state'){
    const donor=draft.states.find(s=>s.id===c.stateId),layer=donor?.layers.find(l=>l.id===c.layerId);
    assert(donor&&layer,'stale_graph','The donor state or track changed. Refresh before editing.',409);
    assert(donor.layers.length>=2,'invalid_split','The donor state must retain at least one track.');
    reserveVisibleIds(draft,[c.newStateId,...['-segment','-selector','-candidate','-entry','-exit'].map(suffix=>c.newStateId+suffix),c.newEdgeId,c.newEdgeId+'-path']);
    const states=draft.states.map(s=>s===donor?{...s,layers:s.layers.filter(l=>l.id!==c.layerId)}:s).concat({id:c.newStateId,name:c.newStateId,segment_id:c.newStateId+'-segment',layers:[layer]});
    guardGraph(states,[...draft.edges,{id:c.newEdgeId,from:c.stateId,to:c.newStateId}],draft.initial_state);
    return {operation:'split_state',...base,split_state:{state:c.stateId,layer:c.layerId,new_state:c.newStateId,new_edge:c.newEdgeId}};
  }
  if(c.type==='merge-state'){
    const state=draft.states.find(s=>s.id===c.stateId),predecessor=draft.states.find(s=>s.id===c.expectedPredecessorId),incoming=draft.edges.filter(e=>e.to===c.stateId);
    assert(state&&predecessor&&incoming.length===1&&incoming[0].id===c.expectedEdgeId&&incoming[0].from===c.expectedPredecessorId,'stale_graph','The leaf state or its single incoming edge changed. Refresh before editing.',409);
    assert(state.id!==draft.initial_state&&!draft.edges.some(e=>e.from===state.id),'invalid_merge','Only a noninitial leaf with one incoming edge can merge.');
    assert(state.layers.length+predecessor.layers.length<=4,'invalid_merge','The predecessor cannot contain more than four tracks.');
    guardGraph(draft.states.filter(s=>s!==state).map(s=>s===predecessor?{...s,layers:[...s.layers,...state.layers]}:s),draft.edges.filter(e=>e.id!==c.expectedEdgeId),draft.initial_state);
    return {operation:'merge_state',...base,merge_state:{state:c.stateId,expected_predecessor:c.expectedPredecessorId,expected_edge:c.expectedEdgeId}};
  }
  if(c.type==='add-edge'){
    reserveVisibleIds(draft,[c.edgeId,c.edgeId+'-path']);
    guardGraph(draft.states,[...draft.edges,{id:c.edgeId,from:c.fromId,to:c.toId}],draft.initial_state);
    return {operation:'add_edge',...base,add_edge:{edge:c.edgeId,from:c.fromId,to:c.toId}};
  }
  const edge=draft.edges.find(e=>e.id===c.edgeId);
  assert(edge&&edge.from===c.expectedFrom&&edge.to===c.expectedTo,'stale_graph','The edge changed. Refresh before editing.',409);
  guardGraph(draft.states,draft.edges.filter(e=>e!==edge),draft.initial_state);
  return {operation:'remove_edge',...base,remove_edge:{edge:c.edgeId,expected_from:c.expectedFrom,expected_to:c.expectedTo}};
}
export function parseV3Plan(value:unknown):PlanV3 {
  const p=fields(value,['schema','expected_project_sha256','expected_policy_sha256','expected_provenance_sha256','expected_revision','actions']);
  assert(p.schema===V3_PLAN,'invalid_recovery_plan','Expected explicit V3 plan.');
  const revision=positive(p.expected_revision);
  assert(Array.isArray(p.actions)&&p.actions.length<LIMITS.planActions,'invalid_recovery_plan','Invalid V3 action count.');
  const actions:V3PlanAction[]=p.actions.map((value,index)=>{
    const a=record(value);
    assert(a.operation==='set_authored_timing'||a.operation==='set_initial_state'||a.operation==='add_layer'||a.operation==='remove_layer'||a.operation==='swap_layer_sounds'||a.operation==='set_layer_gain'||a.operation==='set_fixed_sidechain'||a.operation==='set_stinger_overlay'||a.operation==='set_exit_cue'||a.operation==='set_node_position'||a.operation==='retarget'||a.operation==='split_state'||a.operation==='merge_state'||a.operation==='add_edge'||a.operation==='remove_edge'||a.operation==='undo'||a.operation==='redo','invalid_recovery_plan','Unsupported V3 operation.');
    const history=a.operation==='undo'||a.operation==='redo';
    fields(a,['operation','expected_revision','expected_source_sha256',...(history?[]:[a.operation])]);
    assert(positive(a.expected_revision)===revision+index,'invalid_recovery_plan','Invalid V3 replay revision.');
    const base={expected_revision:revision+index,expected_source_sha256:hashString(a.expected_source_sha256)};
    if(a.operation==='undo'||a.operation==='redo')return {operation:a.operation,...base};
    if(a.operation==='set_authored_timing')return {operation:a.operation,...base,set_authored_timing:parseAuthoredTimingInput(a.set_authored_timing)};
    if(a.operation==='add_layer'||a.operation==='remove_layer'){
      const p=fields(a[a.operation],['state','segment','layer','expected_layer_count',...(a.operation==='add_layer'?['sound']:['expected_sound','expected_gain_db'])]);
      const target={state:actionId(p.state),segment:actionId(p.segment),layer:membershipActionId(p.layer),expected_layer_count:layerCount(p.expected_layer_count)};
      if(a.operation==='add_layer'){assert(target.expected_layer_count<4,'invalid_recovery_plan','Cannot add a fifth track.');return {operation:a.operation,...base,add_layer:{...target,layer:newLayerId(p.layer),sound:membershipActionId(p.sound)}};}
      assert(target.expected_layer_count>1,'invalid_recovery_plan','Cannot remove the last track.');
      return {operation:a.operation,...base,remove_layer:{...target,expected_sound:membershipActionId(p.expected_sound),expected_gain_db:layerGain(p.expected_gain_db)}};
    }
    if(a.operation==='swap_layer_sounds'){
      const p=fields(a.swap_layer_sounds,['state_a','segment_a','layer_a','expected_sound_a','state_b','segment_b','layer_b','expected_sound_b']);
      const swap={state_a:actionId(p.state_a),segment_a:actionId(p.segment_a),layer_a:actionId(p.layer_a),expected_sound_a:actionId(p.expected_sound_a),state_b:actionId(p.state_b),segment_b:actionId(p.segment_b),layer_b:actionId(p.layer_b),expected_sound_b:actionId(p.expected_sound_b)};
      assert(swap.state_a!==swap.state_b&&swap.layer_a!==swap.layer_b&&swap.expected_sound_a!==swap.expected_sound_b,'invalid_recovery_plan','Invalid V3 paired sound swap.');
      return {operation:a.operation,...base,swap_layer_sounds:swap};
    }
    if(a.operation==='set_initial_state'){
      const p=fields(a.set_initial_state,['expected_initial_state','initial_state']);
      const edit={expected_initial_state:actionId(p.expected_initial_state),initial_state:actionId(p.initial_state)};
      assert(edit.expected_initial_state!==edit.initial_state,'invalid_recovery_plan','Unchanged initial state.');
      return {operation:a.operation,...base,set_initial_state:edit};
    }
    if(a.operation==='set_layer_gain'){
      const p=fields(a.set_layer_gain,['state','segment','layer','expected_gain_db','gain_db']);
      const gain={state:actionId(p.state),segment:actionId(p.segment),layer:actionId(p.layer),expected_gain_db:layerGain(p.expected_gain_db),gain_db:layerGain(p.gain_db)};
      assert(gain.expected_gain_db!==gain.gain_db,'invalid_recovery_plan','Unchanged V3 track gain.');
      return {operation:a.operation,...base,set_layer_gain:gain};
    }
    if(a.operation==='set_fixed_sidechain'){const p=fields(a.set_fixed_sidechain,['definition']);parseFixedSidechainDefinition(p.definition);return {operation:a.operation,...base,set_fixed_sidechain:{definition:p.definition as string}};}
    if(a.operation==='set_stinger_overlay'){const p=fields(a.set_stinger_overlay,['definition']);parseOverlayDefinition(p.definition);return {operation:a.operation,...base,set_stinger_overlay:{definition:p.definition as string}};}
    if(a.operation==='set_exit_cue'){
      const p=fields(a.set_exit_cue,['state','segment','cue','expected_tick','tick']);
      return {operation:a.operation,...base,set_exit_cue:{state:actionId(p.state),segment:actionId(p.segment),cue:actionId(p.cue),expected_tick:cueTick(p.expected_tick),tick:cueTick(p.tick)}};
    }
    if(a.operation==='set_node_position'){
      const p=fields(a.set_node_position,['state','x','y']);
      return {operation:a.operation,...base,set_node_position:{state:actionId(p.state),x:coordinate(p.x),y:coordinate(p.y)}};
    }
    if(a.operation==='retarget'){
      const r=fields(a.retarget,['edge','expected_from','expected_to','new_from','new_to']);
      const retarget={edge:actionId(r.edge),expected_from:actionId(r.expected_from),expected_to:actionId(r.expected_to),new_from:actionId(r.new_from),new_to:actionId(r.new_to)};
      assert(retarget.new_from!==retarget.new_to&&(retarget.expected_from!==retarget.new_from||retarget.expected_to!==retarget.new_to),'invalid_recovery_plan','Invalid V3 endpoint change.');
      return {operation:'retarget',...base,retarget};
    }
    if(a.operation==='split_state'){
      const s=fields(a.split_state,['state','layer','new_state','new_edge']);
      return {operation:a.operation,...base,split_state:{state:actionId(s.state),layer:actionId(s.layer),new_state:newStateId(s.new_state),new_edge:newEdgeId(s.new_edge)}};
    }
    if(a.operation==='merge_state'){
      const m=fields(a.merge_state,['state','expected_predecessor','expected_edge']);
      const merge_state={state:actionId(m.state),expected_predecessor:actionId(m.expected_predecessor),expected_edge:actionId(m.expected_edge)};
      assert(merge_state.state!==merge_state.expected_predecessor,'invalid_recovery_plan','Invalid V3 self-merge.');
      return {operation:a.operation,...base,merge_state};
    }
    if(a.operation==='add_edge'){
      const e=fields(a.add_edge,['edge','from','to']);
      const add_edge={edge:newEdgeId(e.edge),from:actionId(e.from),to:actionId(e.to)};
      assert(add_edge.from!==add_edge.to,'invalid_recovery_plan','Invalid V3 self-edge.');
      return {operation:a.operation,...base,add_edge};
    }
    const e=fields(a.remove_edge,['edge','expected_from','expected_to']);
    const remove_edge={edge:actionId(e.edge),expected_from:actionId(e.expected_from),expected_to:actionId(e.expected_to)};
    assert(remove_edge.expected_from!==remove_edge.expected_to,'invalid_recovery_plan','Invalid V3 self-edge.');
    return {operation:a.operation,...base,remove_edge};
  });
  const source=hashString(p.expected_project_sha256);
  if(actions.length)assert(actions[0].expected_source_sha256===source,'invalid_recovery_plan','First V3 action must bind the saved source.');
  return {schema:V3_PLAN,expected_project_sha256:source,expected_policy_sha256:hashString(p.expected_policy_sha256),expected_provenance_sha256:hashString(p.expected_provenance_sha256),expected_revision:revision,actions};
}
export function initialV3Plan(baseHash:string,policyHash:string,authorityHash:string,savedRevision:number):PlanV3 {
  return {schema:V3_PLAN,expected_project_sha256:baseHash,expected_policy_sha256:policyHash,expected_provenance_sha256:authorityHash,expected_revision:savedRevision,actions:[]};
}
/** The pool comes only from native retained-source metadata, never from client paths. */
function validateMembershipCapability(value:unknown,states:DraftV3['states']):void {
  const cap=fields(value,['schema','min_tracks','max_tracks','max_total_tracks','available_sound_ids']);
  assert(cap.schema==='bugu.sme.layer-membership-edit/v1'&&cap.min_tracks===1&&cap.max_tracks===4&&cap.max_total_tracks===16&&Array.isArray(cap.available_sound_ids),'invalid_preview','Invalid native track membership capability.',422);
  const active=states.flatMap(s=>s.layers.map(l=>l.sound_id));
  const available=cap.available_sound_ids.map(membershipId),all=[...active,...available];
  assert(all.length===16&&new Set(all).size===16,'invalid_preview','Retained sounds must contain exactly sixteen unique active or available identities.',422);
  for(const state of states)for(const layer of state.layers)layerGain(layer.gain_db);
}
export function validateV3Draft(raw:Record<string,unknown>,plan:PlanV3,planHash:string):DraftV3 {
  fields(raw,['schema','base_project_sha256','draft_sha256','policy_sha256','authority_sha256','plan_sha256','document_revision','saved_revision','dirty','source_dirty','history_dirty','can_undo','can_redo','published','validation_status','generation','states','edges','initial_state','route','script_sha256','provenance_sha256','route_binding_sha256'],['authored_timing','authored_timing_edit','constant_tempo_stinger_sidechain_edit','fixed_meter','fixed_meter_edit','constant_tempo_stinger_arrangement','constant_tempo_stinger_edit','constant_tempo','constant_tempo_checkpoint','constant_tempo_media_update','constant_tempo_edit','initial_state_edit','author_layout','cue_timing','stinger_overlay','fixed_sidechain','layer_gain_edit','layer_sound_swap','layer_membership_edit']);
  assert(raw.schema===V3_DRAFT&&raw.published===false&&raw.validation_status==='not_run','invalid_preview','Invalid V3 preview authority.',422);
  assert(hashString(raw.base_project_sha256)===plan.expected_project_sha256&&hashString(raw.policy_sha256)===plan.expected_policy_sha256&&hashString(raw.authority_sha256)===plan.expected_provenance_sha256&&hashString(raw.plan_sha256)===planHash,'preview_mismatch','V3 source, policy, history or plan identity changed.',422);
  for(const key of ['draft_sha256','script_sha256','provenance_sha256','route_binding_sha256'])hashString(raw[key]);
  assert(positive(raw.saved_revision)===plan.expected_revision&&positive(raw.document_revision)===plan.expected_revision+plan.actions.length,'preview_mismatch','V3 document revision does not match replay.',422);
  assert(typeof raw.dirty==='boolean'&&typeof raw.can_undo==='boolean'&&typeof raw.can_redo==='boolean'&&Number.isSafeInteger(raw.generation)&&Number(raw.generation)>=0&&Number(raw.generation)<=LIMITS.generations,'invalid_preview','Invalid V3 draft state.',422);
  assert(raw.source_dirty===(raw.draft_sha256!==raw.base_project_sha256)&&raw.history_dirty===(plan.actions.length>0)&&raw.dirty===(raw.source_dirty||raw.history_dirty),'invalid_preview','V3 dirty state disagrees with source or history.',422);
  assert(Array.isArray(raw.states)&&raw.states.length>=2&&raw.states.length<=8&&Array.isArray(raw.edges)&&raw.edges.length>=1&&raw.edges.length<=8,'invalid_preview','Invalid bounded V3 graph.',422);
  const states=new Set<string>(),segments=new Set<string>(),layers=new Set<string>(),sounds=new Set<string>(),edges=new Map<string,{from:string;to:string}>(),pairs=new Set<string>();
  for(const value of raw.states){const s=fields(value,['id','name','segment_id','layers']);const id=authored(s.id),segment=authored(s.segment_id);authored(s.name);assert(!states.has(id)&&!segments.has(segment),'invalid_preview','Duplicate graph state or segment.',422);states.add(id);segments.add(segment);assert(Array.isArray(s.layers)&&s.layers.length>=1&&s.layers.length<=4,'invalid_preview','Invalid graph tracks.',422);
    for(const value of s.layers){const l=fields(value,['id','name','sound_id','sound_name','path','gain_db']);const id=authored(l.id),sound=authored(l.sound_id);authored(l.name);authored(l.sound_name);assert(!layers.has(id)&&!sounds.has(sound)&&typeof l.gain_db==='number'&&Number.isFinite(l.gain_db),'invalid_preview','Invalid graph track identity.',422);layers.add(id);sounds.add(sound);assert(typeof l.path==='string'&&!path.isAbsolute(l.path)&&!l.path.includes('\\')&&!l.path.split('/').some(x=>!x||x==='.'||x==='..')&&!/[\x00-\x1f\x7f]/.test(l.path),'invalid_preview','Unsafe graph media path.',422);}
  }
  assert(layers.size<=16&&states.has(authored(raw.initial_state)),'invalid_preview','Invalid graph initial state or track count.',422);
  for(const value of raw.edges){const e=fields(value,['id','from','to']);const id=authored(e.id),from=authored(e.from),to=authored(e.to),pair=JSON.stringify([from,to]);assert(!edges.has(id)&&!pairs.has(pair)&&from!==to&&states.has(from)&&states.has(to),'invalid_preview','Invalid graph edge.',422);edges.set(id,{from,to});pairs.add(pair);}
  assert(graphReachable(states,edges.values(),String(raw.initial_state)),'invalid_preview','Native graph contains an unreachable state.',422);
  const route=fields(raw.route,['state_ids','edge_ids']);assert(Array.isArray(route.state_ids)&&route.state_ids.length>=1&&route.state_ids.length<=9&&Array.isArray(route.edge_ids)&&route.edge_ids.length+1===route.state_ids.length&&route.state_ids[0]===raw.initial_state,'invalid_preview','Invalid native route.',422);
  for(const id of route.state_ids)assert(states.has(authored(id)),'invalid_preview','Unknown native route state.',422);
  for(const [i,id] of route.edge_ids.entries()){const edge=edges.get(authored(id));assert(edge&&edge.from===route.state_ids[i]&&edge.to===route.state_ids[i+1],'invalid_preview','Native route is not bound to graph edges.',422);}
  if(raw.authored_timing!==undefined||raw.authored_timing_edit!==undefined){
    fields(raw.authored_timing_edit,['schema']);assert(supportsAuthoredTimingEdit(raw as unknown as DraftV3),'invalid_preview','Isolated authored timing marker required.',422);
    const timing=parseAuthoredTimingDraft(raw.authored_timing);const seen=new Set<string>();
    assert(timing.exit_cues.length===states.size&&timing.transitions.length===edges.size,'invalid_preview','Complete timing graph required.',422);
    for(const c of timing.exit_cues){const state=(raw.states as GraphStateForCue[]).find(s=>s.id===c.state);assert(state&&state.segment_id===c.segment&&!seen.has(c.state),'invalid_preview','Exit source identity mismatch.',422);seen.add(c.state);}
    for(const e of timing.transitions){const edge=edges.get(e.id);assert(edge&&edge.from===e.from&&edge.to===e.to,'invalid_preview','Timing edge identity mismatch.',422);}
  }
  if(raw.fixed_meter!==undefined||raw.fixed_meter_edit!==undefined){
    assert(supportsFixedMeterEdit(raw as unknown as DraftV3),'invalid_preview','Missing or invalid fixed-meter identity/capability.',422);
    for(const key of Object.keys(raw))if(key.startsWith('constant_tempo')||['cue_timing','stinger_overlay','fixed_sidechain'].includes(key))assert(false,'invalid_preview','Mixed fixed-meter profile.',422);
    for(const key of ['author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit','layer_gain_edit'])assert(raw[key]!==undefined,'invalid_preview','Fixed-meter arrangement projection missing.',422);
  }
  if(raw.constant_tempo_media_update!==undefined){
    const cap=fields(raw.constant_tempo_media_update,['schema']);
    assert(cap.schema==='bugu.sme.constant-tempo-media-update/v1'&&isConstantTempo(raw.constant_tempo),'invalid_preview','Invalid constant-tempo media-update capability or profile.',422);
  }
  if(raw.constant_tempo_checkpoint!==undefined){
    const cap=fields(raw.constant_tempo_checkpoint,['schema']);
    assert(cap.schema==='bugu.sme.constant-tempo-checkpoint/v1'&&isConstantTempo(raw.constant_tempo),'invalid_preview','Invalid constant-tempo checkpoint capability or profile.',422);
  }
  if(raw.constant_tempo_edit!==undefined){
    const cap=fields(raw.constant_tempo_edit,['schema']);
    assert(cap.schema==='bugu.sme.constant-tempo-edit/v1'&&isConstantTempo(raw.constant_tempo),'invalid_preview','Invalid constant-tempo editing capability or profile.',422);
  }
  if(raw.constant_tempo_stinger_edit!==undefined){
    const cap=fields(raw.constant_tempo_stinger_edit,['schema']);
    assert(cap.schema==='bugu.sme.constant-tempo-stinger-edit/v1'&&isConstantTempo(raw.constant_tempo)&&raw.stinger_overlay!==undefined&&raw.cue_timing===undefined&&raw.fixed_sidechain===undefined,'invalid_preview','Invalid versioned constant-tempo Stinger capability.',422);
    for(const key of ['constant_tempo_edit','constant_tempo_checkpoint','constant_tempo_media_update',...(raw.constant_tempo_stinger_arrangement===undefined?['author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit']:[])])assert(raw[key]===undefined,'invalid_preview','Versioned Stinger author exposed an unsupported edit capability.',422);
  }
  if(raw.constant_tempo_stinger_arrangement!==undefined){
    fields(raw.constant_tempo_stinger_arrangement,['schema']);
    assert(supportsConstantTempoStingerArrangement(raw as unknown as DraftV3),'invalid_preview','Invalid versioned Stinger arrangement capability.',422);
    for(const key of ['author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit'])assert(raw[key]!==undefined,'invalid_preview','Stinger arrangement capability lacks its required edit projection.',422);
  }
  if(raw.constant_tempo_stinger_sidechain_edit!==undefined){
    fields(raw.constant_tempo_stinger_sidechain_edit,['schema']);assert(supportsConstantTempoStingerSidechainEdit(raw as unknown as DraftV3)&&raw.author_layout!==undefined,'invalid_preview','Invalid isolated Stinger sidechain role.',422);
    for(const key of ['constant_tempo_edit','constant_tempo_checkpoint','constant_tempo_media_update','constant_tempo_stinger_edit','constant_tempo_stinger_arrangement','layer_gain_edit','initial_state_edit','layer_sound_swap','layer_membership_edit'])assert(raw[key]===undefined,'invalid_preview','Sidechain role exposed unsupported editing.',422);
  }
  if(raw.constant_tempo!==undefined&&raw.constant_tempo_stinger_sidechain_edit===undefined){
    assert(isConstantTempo(raw.constant_tempo),'invalid_preview','Invalid native constant-tempo facts.',422);
    for(const key of ['cue_timing',...(raw.constant_tempo_stinger_edit===undefined?['stinger_overlay']:[]),'fixed_sidechain',...(raw.constant_tempo_edit===undefined&&raw.constant_tempo_stinger_arrangement===undefined?['author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit']:[])])assert(raw[key]===undefined,'invalid_preview','Constant-tempo profile exposed an unsupported capability.',422);
    assert(raw.layer_gain_edit!==undefined,'invalid_preview','Constant-tempo gain capability is required.',422);
  }
  if(raw.stinger_overlay!==undefined){
    const overlay=fields(raw.stinger_overlay,['definition','runtime_qualified','requires_explicit_overlay_bundle']);
    parseOverlayDefinition(overlay.definition);
    assert(typeof overlay.definition==='string'&&Buffer.byteLength(overlay.definition)>0&&Buffer.byteLength(overlay.definition)<=4096&&overlay.runtime_qualified===false&&overlay.requires_explicit_overlay_bundle===true&&raw.cue_timing===undefined,'invalid_preview','Invalid or unsupported resident overlay draft.',422);
  }
  if(raw.fixed_sidechain!==undefined){
    const sidechain=fields(raw.fixed_sidechain,['definition','source_only','runtime_qualified','requires_explicit_sidechain_bundle']);
    parseFixedSidechainDefinition(sidechain.definition);
    assert(sidechain.source_only===true&&sidechain.runtime_qualified===false&&sidechain.requires_explicit_sidechain_bundle===true&&raw.stinger_overlay!==undefined&&raw.cue_timing===undefined,'invalid_preview','Invalid or unsupported fixed sidechain draft.',422);
  }
  if(raw.layer_membership_edit!==undefined){
    assert((raw.stinger_overlay===undefined||supportsConstantTempoStingerArrangement(raw as unknown as DraftV3))&&raw.fixed_sidechain===undefined,'invalid_preview','Track membership capability is unsupported for this profile.',422);
    validateMembershipCapability(raw.layer_membership_edit,raw.states as DraftV3['states']);
  }
  if(raw.layer_sound_swap!==undefined){
    const capability=fields(raw.layer_sound_swap,['schema','different_states']);
    assert(capability.schema==='bugu.sme.layer-sound-swap/v1'&&capability.different_states===true,'invalid_preview','Invalid native sound swap capability.',422);
  }
  if(raw.initial_state_edit!==undefined){
    const capability=fields(raw.initial_state_edit,['schema']);
    assert(capability.schema==='bugu.sme.initial-state-edit/v1'&&(raw.stinger_overlay===undefined||supportsConstantTempoStingerArrangement(raw as unknown as DraftV3))&&raw.fixed_sidechain===undefined,'invalid_preview','Invalid native initial state capability or profile.',422);
  }
  if(raw.layer_gain_edit!==undefined){
    const capability=fields(raw.layer_gain_edit,['schema','min_db','max_db','step_db']);
    assert(capability.schema==='bugu.sme.layer-gain-edit/v1'&&capability.min_db===-60&&capability.max_db===0&&capability.step_db===1,'invalid_preview','Invalid native track gain capability.',422);
    for(const state of raw.states as DraftV3['states'])for(const layer of state.layers)layerGain(layer.gain_db);
  }
  if(raw.author_layout!==undefined){
    const layout=fields(raw.author_layout,['schema','positions']);
    assert(layout.schema==='bugu.sme.canvas-layout/v1'&&Array.isArray(layout.positions)&&layout.positions.length<=8,'invalid_preview','Invalid author layout.',422);
    const seen=new Set<string>();
    for(const value of layout.positions){const p=fields(value,['state','x','y']);const id=actionId(p.state);assert(states.has(id)&&!seen.has(id),'invalid_preview','Unknown or duplicate layout node.',422);seen.add(id);coordinate(p.x);coordinate(p.y);}
  }
  if(raw.cue_timing!==undefined){
    const timing=fields(raw.cue_timing,['schema','sample_rate','ppq','bpm','frames_per_tick','min_tick','max_tick','states']);
    assert(timing.schema==='bugu.sme.exit-cue-timing/v1'&&timing.sample_rate===48000&&timing.ppq===960&&timing.bpm===120&&timing.frames_per_tick===25&&timing.min_tick===2880&&timing.max_tick===4608&&Array.isArray(timing.states)&&timing.states.length===states.size,'invalid_preview','Invalid explicit exit Cue timing.',422);
    const seen=new Set<string>(),cues=new Set<string>();
    for(const value of timing.states){const c=fields(value,['state','segment','cue','tick','frame']);const state=actionId(c.state),cue=actionId(c.cue),segment=actionId(c.segment);const matched=(raw.states as GraphStateForCue[]).find(s=>s.id===state);assert(matched&&matched.segment_id===segment&&!seen.has(state)&&!cues.has(cue)&&c.frame===cueTick(c.tick)*25,'invalid_preview','Invalid exit Cue identity or derived frame.',422);seen.add(state);cues.add(cue);}
  }
  return raw as unknown as DraftV3;
}
export function v3RecoveryBinding(draft:DraftV3) {
  return {policyHash:draft.policy_sha256,authorityHash:draft.authority_sha256,savedRevision:draft.saved_revision,documentRevision:draft.document_revision,canUndo:draft.can_undo,canRedo:draft.can_redo,routeBindingHash:draft.route_binding_sha256,scriptHash:draft.script_sha256,provenanceHash:draft.provenance_sha256,graphHash:sha256(JSON.stringify({...((draft.authored_timing||draft.authored_timing_edit)?{authored_timing:draft.authored_timing,authored_timing_edit:draft.authored_timing_edit}:{}),states:draft.states,edges:draft.edges,initial_state:draft.initial_state,route:draft.route,...(draft.fixed_meter?{fixed_meter:draft.fixed_meter,fixed_meter_edit:draft.fixed_meter_edit,author_layout:draft.author_layout,initial_state_edit:draft.initial_state_edit,layer_sound_swap:draft.layer_sound_swap,layer_membership_edit:draft.layer_membership_edit,layer_gain_edit:draft.layer_gain_edit}:{}),...(draft.constant_tempo?{constant_tempo:draft.constant_tempo}:{}),...(draft.constant_tempo_checkpoint?{constant_tempo_checkpoint:draft.constant_tempo_checkpoint}:{}),...(draft.constant_tempo_media_update?{constant_tempo_media_update:draft.constant_tempo_media_update}:{}),...(draft.constant_tempo_edit?{constant_tempo_edit:draft.constant_tempo_edit}:{}),...(draft.constant_tempo_stinger_sidechain_edit?{constant_tempo_stinger_sidechain_edit:draft.constant_tempo_stinger_sidechain_edit}:{}),...(draft.constant_tempo_stinger_edit?{constant_tempo_stinger_edit:draft.constant_tempo_stinger_edit}:{}),...(draft.constant_tempo_stinger_arrangement?{constant_tempo_stinger_arrangement:draft.constant_tempo_stinger_arrangement,author_layout:draft.author_layout,initial_state_edit:draft.initial_state_edit,layer_sound_swap:draft.layer_sound_swap,layer_membership_edit:draft.layer_membership_edit}:{}),...(draft.cue_timing?{cue_timing:draft.cue_timing}:{}),...(draft.stinger_overlay?{stinger_overlay:draft.stinger_overlay}:{}),...(draft.fixed_sidechain?{fixed_sidechain:draft.fixed_sidechain}:{}),...(draft.author_layout?.positions.length?{author_layout:draft.author_layout}:{})}))};
}
export function parseV3RecoveryBinding(value:unknown):ReturnType<typeof v3RecoveryBinding> {
  const b=fields(value,['policyHash','authorityHash','savedRevision','documentRevision','canUndo','canRedo','routeBindingHash','scriptHash','provenanceHash','graphHash']);
  assert(typeof b.canUndo==='boolean'&&typeof b.canRedo==='boolean','invalid_recovery_state','Invalid V3 history state.');
  return {policyHash:hashString(b.policyHash),authorityHash:hashString(b.authorityHash),savedRevision:positive(b.savedRevision),documentRevision:positive(b.documentRevision),canUndo:b.canUndo,canRedo:b.canRedo,routeBindingHash:hashString(b.routeBindingHash),scriptHash:hashString(b.scriptHash),provenanceHash:hashString(b.provenanceHash),graphHash:hashString(b.graphHash)};
}

export const V3_SAVE_RECEIPT='bugu.sme.edit-project-result/v3';
export const SIDECHAIN_SAVE_RECEIPT='bugu.sme.fixed-sidechain-edit-project-result/v1';
/** Observe genuine CLI publication before semantic validation, including a
 * mismatched/new-schema receipt. Observation is not permission to register it. */
export function isV3PublishedReceipt(receipt:Record<string,unknown>):boolean {
  return (receipt.schema==='bugu.sme.authored-scene-edit-project-result/v1'||receipt.schema===V3_SAVE_RECEIPT||receipt.schema===SIDECHAIN_SAVE_RECEIPT||receipt.schema==='bugu.sme.constant-tempo-stinger-edit-project-result/v1'||receipt.schema==='bugu.sme.constant-tempo-stinger-sidechain-edit-project-result/v1')&&receipt.project_published===true;
}
export function validateV3SaveReceipt(receipt:Record<string,unknown>,draft:DraftV3,beforeHash:string,planHash:string):void {
  const authored=supportsAuthoredTimingEdit(draft),tempoSidechain=supportsConstantTempoStingerSidechainEdit(draft),tempoStinger=supportsConstantTempoStingerEdit(draft),composed=authored||draft.fixed_sidechain!==undefined||tempoStinger;
  fields(receipt,['schema','original_modified','draft_saved','project_published','before_project_sha256','after_project_sha256','policy_sha256','plan_sha256','final_revision','generation',...(composed?['compile_validation','runtime_qualified']:[])]);
  assert(receipt.schema===(authored?'bugu.sme.authored-scene-edit-project-result/v1':tempoSidechain?'bugu.sme.constant-tempo-stinger-sidechain-edit-project-result/v1':tempoStinger?'bugu.sme.constant-tempo-stinger-edit-project-result/v1':composed?SIDECHAIN_SAVE_RECEIPT:V3_SAVE_RECEIPT)&&receipt.original_modified===false&&receipt.draft_saved===true&&receipt.project_published===true&&receiptHash(receipt.before_project_sha256)===beforeHash&&receiptHash(receipt.after_project_sha256)===draft.draft_sha256&&receiptHash(receipt.policy_sha256)===draft.policy_sha256&&receiptHash(receipt.plan_sha256)===planHash&&receipt.final_revision===draft.document_revision&&receipt.generation===draft.generation+1,'edit_receipt_mismatch','The V3 save receipt does not match the complete source/history draft.',422);
  if(composed)assert(receipt.compile_validation===(authored?'authored_scene_inner':tempoSidechain?'constant_tempo_stinger_sidechain_inner':tempoStinger?'constant_tempo_stinger_inner':'fixed_sidechain_inner')&&receipt.runtime_qualified===false,'edit_receipt_mismatch','Sidechain Save validates only the bound inner compilation, not runtime DSP.',422);
}
export function validateV3Reopened(reopened:DraftV3,previous:DraftV3):void {
  for(const key of ['authored_timing','authored_timing_edit','constant_tempo_stinger_sidechain_edit','constant_tempo_stinger_arrangement','author_layout','initial_state_edit','layer_sound_swap','layer_membership_edit'] as const)assert(isDeepStrictEqual(reopened[key],previous[key]),'saved_preview_mismatch',`Saved ${key} changed.`,422);
  assert(isDeepStrictEqual(reopened.constant_tempo_stinger_edit,previous.constant_tempo_stinger_edit),'saved_preview_mismatch','Saved versioned Stinger capability changed.',422);
  assert(isDeepStrictEqual(reopened.constant_tempo_media_update,previous.constant_tempo_media_update),'saved_preview_mismatch','Saved constant-tempo media-update capability changed.',422);
  assert(isDeepStrictEqual(reopened.constant_tempo_checkpoint,previous.constant_tempo_checkpoint),'saved_preview_mismatch','Saved constant-tempo checkpoint capability changed.',422);
  assert(isDeepStrictEqual(reopened.fixed_meter,previous.fixed_meter)&&isDeepStrictEqual(reopened.fixed_meter_edit,previous.fixed_meter_edit),'saved_preview_mismatch','Saved fixed-meter identity changed.',422);
  assert(isDeepStrictEqual(reopened.constant_tempo_edit,previous.constant_tempo_edit),'saved_preview_mismatch','Saved constant-tempo editing capability changed.',422);
  assert((previous.constant_tempo===undefined?reopened.constant_tempo===undefined:sameConstantTempo(reopened.constant_tempo,previous.constant_tempo)),'saved_preview_mismatch','Saved immutable tempo changed.',422);
  assert(!reopened.dirty&&reopened.draft_sha256===previous.draft_sha256&&reopened.base_project_sha256===previous.draft_sha256&&reopened.policy_sha256===previous.policy_sha256&&reopened.document_revision===previous.document_revision&&reopened.saved_revision===previous.document_revision&&reopened.can_undo===previous.can_undo&&reopened.can_redo===previous.can_redo&&reopened.generation===previous.generation+1&&reopened.script_sha256===previous.script_sha256&&reopened.provenance_sha256===previous.provenance_sha256&&reopened.route_binding_sha256===previous.route_binding_sha256,'saved_preview_mismatch','The V3 saved source/history did not reopen exactly.',422);
  const old=previous.fixed_sidechain,next=reopened.fixed_sidechain;
  assert((old===undefined&&next===undefined)||(old!==undefined&&next!==undefined&&old.definition===next.definition&&next.source_only===true&&next.runtime_qualified===false&&next.requires_explicit_sidechain_bundle===true),'saved_preview_mismatch','The saved fixed sidechain definition or source-only flags changed.',422);
  // Its retained audio declaration is part of the same exact source contract.
  const priorOverlay=previous.stinger_overlay,nextOverlay=reopened.stinger_overlay;
  assert((priorOverlay===undefined&&nextOverlay===undefined)||(priorOverlay!==undefined&&nextOverlay!==undefined&&priorOverlay.definition===nextOverlay.definition&&nextOverlay.runtime_qualified===false&&nextOverlay.requires_explicit_overlay_bundle===true),'saved_preview_mismatch','The saved Stinger definition or source-only flags changed.',422);
}

/** CLI receipts may encode Zig [64]u8 hashes as ASCII arrays. Never accept arbitrary numeric IDs. */
function receiptHash(value:unknown):string {return hashString(Array.isArray(value)&&value.length===64&&value.every(n=>Number.isInteger(n)&&n>=0&&n<=127)?String.fromCharCode(...value as number[]):value);}
function stableId(value:unknown):string {assert(typeof value==='string'&&/^[a-f0-9]{16}$/.test(value)&&value!=='0000000000000000','invalid_v3_report','Invalid native stable ID.',422);return value;}
function ids(value:unknown):string[]{assert(Array.isArray(value)&&value.length<=16,'invalid_v3_report','Invalid native identity list.',422);return value.map(stableId);}
interface GraphScriptAction { action_id:number; action:'start'|'state'|'stop'; state_id:string|null; at_frame:number; deadline_frame:number }
export interface V3BundleFacts { bankHash:string; manifestHash:string; contentHash:string; platformHash:string; initialState:string; states:string[]; segments:string[]; tracks:number[]; edges:string[]; routeStates:string[]; routeEdges:string[]; actions:GraphScriptAction[]; routeExitFrames:number[]; sources:{id:string;hash:string}[] }
export function validateV3Bundle(summary:Record<string,unknown>,draft:DraftV3,files:Record<'bank.smebank'|'scene-policy.json'|'scene-script.json'|'preview-provenance.json'|'manifest.json',Buffer>):V3BundleFacts {
  rejectFixedSidechainBuild(draft);
  assert(draft.stinger_overlay===undefined,'unsupported_overlay_bundle','This draft needs the explicit resident overlay build and runtime.',409);
  return validateSceneBundle(summary,draft,files);
}
export function validateOverlaySceneBundle(draft:DraftV3,files:Parameters<typeof validateV3Bundle>[2]):V3BundleFacts {
  rejectFixedSidechainBuild(draft);
  assert(draft.stinger_overlay!==undefined&&!draft.cue_timing&&!draft.constant_tempo&&!draft.constant_tempo_stinger_edit,'unsupported_overlay','Expected explicit fixed V3 Stinger draft.',409);
  return validateSceneBundle(null,draft,files);
}
/** Only the separately bound fixed composition may use this scene validator. */
export function validateSidechainSceneBundle(draft:DraftV3,files:Parameters<typeof validateV3Bundle>[2]):V3BundleFacts {
  assert(draft.fixed_sidechain&&draft.stinger_overlay&&!draft.cue_timing&&!draft.dirty,'unsupported_sidechain_build','Expected a saved fixed sidechain composition.',409);
  parseFixedSidechainDefinition(draft.fixed_sidechain.definition);parseOverlayDefinition(draft.stinger_overlay.definition);
  return validateSceneBundle(null,draft,files);
}
export function validateConstantTempoSidechainSceneBundle(draft:DraftV3,files:Parameters<typeof validateV3Bundle>[2]):V3BundleFacts {assert(supportsConstantTempoStingerSidechainEdit(draft)&&!draft.dirty,'unsupported_sidechain_build','Explicit saved constant-tempo sidechain role required.',409);return validateSceneBundle(null,draft,files);}
function validateSceneBundle(summary:Record<string,unknown>|null,draft:DraftV3,files:Parameters<typeof validateV3Bundle>[2]):V3BundleFacts {
  if(summary){
  fields(summary,['schema','scope','bank_sha256','policy_sha256','script_sha256','preview_provenance_sha256','manifest_sha256','state_count','edge_count','route_state_count','route_edge_count','bank_bytes','project_sha256','document_revision']);
  assert(summary.schema==='bugu.sme.scene-author-result/v3'&&summary.scope==='compiled_bundle_integrity_not_runtime_admission'&&receiptHash(summary.project_sha256)===draft.draft_sha256&&summary.document_revision===draft.document_revision,'invalid_v3_report','V3 build receipt is not bound to the saved draft.',422);
  for(const [file,key] of [['bank.smebank','bank_sha256'],['scene-policy.json','policy_sha256'],['scene-script.json','script_sha256'],['preview-provenance.json','preview_provenance_sha256'],['manifest.json','manifest_sha256']] as const)assert(sha256(files[file])===receiptHash(summary[key]),'invalid_v3_report','V3 bundle payload differs from its receipt.',422);
  assert(receiptHash(summary.policy_sha256)===draft.policy_sha256&&receiptHash(summary.script_sha256)===draft.script_sha256&&receiptHash(summary.preview_provenance_sha256)===draft.provenance_sha256&&summary.bank_bytes===files['bank.smebank'].length&&summary.state_count===draft.states.length&&summary.edge_count===draft.edges.length&&summary.route_state_count===draft.route.state_ids.length&&summary.route_edge_count===draft.route.edge_ids.length,'invalid_v3_report','V3 build metadata differs from native preview.',422);
  }
  assert(sha256(files['scene-policy.json'])===draft.policy_sha256&&sha256(files['scene-script.json'])===draft.script_sha256&&sha256(files['preview-provenance.json'])===draft.provenance_sha256,'invalid_v3_report','Bundle route or policy differs from source preview.',422);
  const policy=assertV3PolicyTiming(files['scene-policy.json'].toString('utf8'),draft),timed=policy.mode==='cue',tempo=draft.fixed_meter??draft.constant_tempo;
  assert(timed===(draft.cue_timing!==undefined),'invalid_v3_report','Policy and draft Cue capability disagree.',422);
  const manifest=fields(JSON.parse(files['manifest.json'].toString('utf8')),['schema','profile','quantum_frames','fade_frames','bank','policy','script','preview_provenance','project_sha256','content_sha256','platform_profile_sha256','initial_state_id','states','edges','sources'],['constant_tempo','fixed_meter']);
  assert((draft.fixed_meter===undefined?manifest.fixed_meter===undefined:sameFixedMeter(manifest.fixed_meter,draft.fixed_meter))&&(draft.constant_tempo===undefined?manifest.constant_tempo===undefined:sameConstantTempo(manifest.constant_tempo,draft.constant_tempo)),'invalid_v3_report','Bundle immutable timing differs.',422);
  assert(manifest.schema==='bugu.sme.scene-bundle/v3'&&manifest.profile===(draft.fixed_meter?'bounded_directed_fixed_meter_v1':tempo?'bounded_directed_constant_tempo_v1':timed?'bounded_directed_cue_exit_v1':'bounded_directed_scene_v3')&&manifest.quantum_frames===256&&manifest.fade_frames===6000&&hashString(manifest.project_sha256)===draft.draft_sha256,'invalid_v3_report','Invalid explicit V3 bundle manifest.',422);
  for(const [key,file] of [['bank','bank.smebank'],['policy','scene-policy.json'],['script','scene-script.json'],['preview_provenance','preview-provenance.json']] as const){const p=fields(manifest[key],['file','bytes','sha256']);assert(p.file===file&&p.bytes===files[file].length&&hashString(p.sha256)===sha256(files[file]),'invalid_v3_report','V3 manifest payload identity differs.',422);}
  assert(Array.isArray(manifest.states)&&manifest.states.length===draft.states.length&&Array.isArray(manifest.edges)&&manifest.edges.length===draft.edges.length&&Array.isArray(manifest.sources)&&manifest.sources.length===16,'invalid_v3_report','Invalid V3 manifest inventory.',422);
  const states=manifest.states.map(value=>fields(value,['id','segment_id','track_count']));const edges=manifest.edges.map(value=>fields(value,['id','from','to']));
  const provenance=fields(JSON.parse(files['preview-provenance.json'].toString('utf8')),['schema','source_sha256','policy_sha256','generator','route_binding_sha256','script_sha256','route_state_ids','route_edge_ids','covered_edge_ids','graph_edge_count','covers_all_graph_edges']);
  assert(provenance.schema==='bugu.sme.graph-preview-provenance/v1'&&provenance.generator===(draft.fixed_meter?'bugu.sme.graph-fixed-meter-preview/v1':tempo?'bugu.sme.graph-constant-tempo-preview/v1':timed?'bugu.sme.graph-cue-preview/v1':'bugu.sme.graph-preview/v1')&&hashString(provenance.source_sha256)===draft.draft_sha256&&hashString(provenance.policy_sha256)===draft.policy_sha256&&hashString(provenance.script_sha256)===draft.script_sha256&&hashString(provenance.route_binding_sha256)===draft.route_binding_sha256,'invalid_v3_report','V3 compiled route provenance differs from source preview.',422);
  const stateIds=states.map(s=>stableId(s.id)),segmentIds=states.map(s=>stableId(s.segment_id)),edgeIds=edges.map(e=>stableId(e.id)),routeStates=ids(provenance.route_state_ids),routeEdges=ids(provenance.route_edge_ids),initial=stableId(manifest.initial_state_id);
  assert(new Set(stateIds).size===stateIds.length&&new Set(segmentIds).size===segmentIds.length&&new Set(edgeIds).size===edgeIds.length&&stateIds.includes(initial),'invalid_v3_report','Duplicate or unknown V3 graph identity.',422);
  const tracks=states.map(s=>{assert(Number.isSafeInteger(s.track_count)&&Number(s.track_count)>=1&&Number(s.track_count)<=4,'invalid_v3_report','Invalid V3 manifest track count.',422);return Number(s.track_count);});
  assert(tracks.reduce((a,b)=>a+b,0)<=16&&routeStates.length===draft.route.state_ids.length&&routeEdges.length===draft.route.edge_ids.length&&routeStates[0]===initial,'invalid_v3_report','Invalid V3 manifest route or tracks.',422);
  const pairs=new Set<string>();for(const e of edges){const from=stableId(e.from),to=stableId(e.to),pair=from+to;assert(from!==to&&stateIds.includes(from)&&stateIds.includes(to)&&!pairs.has(pair),'invalid_v3_report','Invalid V3 manifest edge.',422);pairs.add(pair);}
  for(const [i,id] of routeStates.entries()){assert(stateIds.includes(id),'invalid_v3_report','Unknown V3 route state.',422);if(i){const e=edges[edgeIds.indexOf(routeEdges[i-1])];assert(e&&e.from===routeStates[i-1]&&e.to===id,'invalid_v3_report','V3 route does not follow manifest edges.',422);}}
  const covered=ids(provenance.covered_edge_ids),uniqueRoute=[...new Set(routeEdges)].sort();assert(provenance.graph_edge_count===edges.length&&provenance.covers_all_graph_edges===(uniqueRoute.length===edges.length)&&JSON.stringify(covered)===JSON.stringify(uniqueRoute),'invalid_v3_report','Invalid V3 route coverage claims.',422);
  const soundIds=new Set<string>(),paths=new Set<string>();const sources=manifest.sources.map(value=>{const source=fields(value,['sound_id','path','bytes','sha256']);const id=stableId(source.sound_id);assert(!soundIds.has(id)&&typeof source.path==='string'&&!path.isAbsolute(source.path)&&!source.path.includes('\\')&&!source.path.split('/').some(p=>!p||p==='.'||p==='..')&&!/[\x00-\x1f\x7f]/.test(source.path)&&!paths.has(source.path)&&Number.isSafeInteger(source.bytes)&&Number(source.bytes)>0,'invalid_v3_report','Invalid V3 retained source inventory.',422);soundIds.add(id);paths.add(source.path);return {id,hash:hashString(source.sha256)};});
  const script=fields(JSON.parse(files['scene-script.json'].toString('utf8')),['schema','actions']);assert(script.schema==='bugu.sme.scene-graph-script/v1'&&Array.isArray(script.actions)&&script.actions.length===routeStates.length+1,'invalid_v3_report','Invalid V3 artifact script.',422);
  const routeExitFrames=draft.route.state_ids.map(id=>timed?draft.cue_timing!.states.find(s=>s.state===id)!.frame:(tempo?.bar_frames??96000));
  const cumulative=[0];for(const duration of routeExitFrames.slice(0,-1))cumulative.push(cumulative.at(-1)!+duration);
  const actions:GraphScriptAction[]=script.actions.map((value,i)=>{const action=fields(value,['action_id','action','state_id','at_frame','deadline_frame']);const last=i===routeStates.length,operation=i===0?'start':last?'stop':'state';const at=i===0?0:last?Math.floor(cumulative.at(-1)!/256)*256+51200:49152+Math.floor(cumulative[i-1]/256)*256;const deadline=i===0?16384:last?at+50944:at+120064;assert(action.action_id===i+1&&action.action===operation&&action.state_id===(last?null:routeStates[i])&&action.at_frame===at&&action.deadline_frame===deadline,'invalid_v3_report','V3 script differs from its source-bound route program.',422);return {action_id:i+1,action:operation,state_id:last?null:routeStates[i],at_frame:at,deadline_frame:deadline};});
  return {bankHash:sha256(files['bank.smebank']),manifestHash:sha256(files['manifest.json']),contentHash:hashString(manifest.content_sha256),platformHash:hashString(manifest.platform_profile_sha256),initialState:initial,states:stateIds,segments:segmentIds,tracks,edges:edgeIds,routeStates,routeEdges,actions,routeExitFrames,sources};
}
export function validateV3Runtime(report:Record<string,unknown>,draft:DraftV3,bundle:V3BundleFacts,wav:Buffer):void {
  rejectFixedSidechainBuild(draft);
  assert(draft.stinger_overlay===undefined,'unsupported_overlay_bundle','Explicit Stinger runtime validation is required.',409);
  return validateSceneRuntime(report,draft,bundle,wav,false);
}
export function validateOverlaySceneRuntime(report:Record<string,unknown>,draft:DraftV3,bundle:V3BundleFacts,wav:Buffer):void {
  rejectFixedSidechainBuild(draft);
  assert(draft.stinger_overlay!==undefined&&!draft.cue_timing&&!draft.constant_tempo&&!draft.constant_tempo_stinger_edit,'unsupported_overlay','Expected fixed V3 Stinger runtime.');
  return validateSceneRuntime(report,draft,bundle,wav,true);
}
export function validateSidechainSceneRuntime(report:Record<string,unknown>,draft:DraftV3,bundle:V3BundleFacts,wav:Buffer):void {
  assert(draft.fixed_sidechain&&draft.stinger_overlay&&!draft.cue_timing&&!draft.dirty,'unsupported_sidechain_build','Expected a saved fixed sidechain composition.',409);
  parseFixedSidechainDefinition(draft.fixed_sidechain.definition);parseOverlayDefinition(draft.stinger_overlay.definition);
  return validateSceneRuntime(report,draft,bundle,wav,true);
}
export function validateConstantTempoSidechainSceneRuntime(report:Record<string,unknown>,draft:DraftV3,bundle:V3BundleFacts,wav:Buffer):void {assert(supportsConstantTempoStingerSidechainEdit(draft)&&!draft.dirty,'unsupported_sidechain_build','Explicit saved constant-tempo sidechain role required.',409);return validateSceneRuntime(report,draft,bundle,wav,true);}
function validateSceneRuntime(report:Record<string,unknown>,draft:DraftV3,bundle:V3BundleFacts,wav:Buffer,overlay:boolean):void {
  assert(draft.fixed_meter?sameFixedMeter(report.fixed_meter,draft.fixed_meter):report.fixed_meter===undefined||report.fixed_meter===null,'runtime_receipt_failed','Runtime fixed-meter identity differs.',422);
  assert(draft.constant_tempo?sameConstantTempo(report.constant_tempo,draft.constant_tempo):report.constant_tempo===undefined||report.constant_tempo===null,'runtime_receipt_failed','Runtime immutable timing differs from the bound project.',422);
  assert((report.held_loop_boundary===undefined||report.held_loop_boundary===false)&&(report.loop_boundary_frame===undefined||report.loop_boundary_frame===null)&&(report.loop_post_boundary_frames===undefined||report.loop_post_boundary_frames===0),'runtime_receipt_failed','Held-loop witness output is not a standard saved Build receipt.',422);
  assert(report.schema==='bugu.sme.scene-project-report/v3'&&report.result==='passed'&&report.error_name===null&&report.cleanup_error===null,'runtime_receipt_failed','The V3 runtime did not succeed.',422);
  for(const key of ['worker_started','worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','same_bank','same_session','content_metadata_observed','sfx_absence_observed','host_completion_observation_complete'])assert(report[key]===true,'runtime_receipt_failed','V3 runtime cleanup or bounded ownership was not observed.',422);
  for(const key of ['shutdown_sample_leases','shutdown_live_instances','host_completion_dropped','provider_live'])assert(report[key]===0,'runtime_receipt_failed','V3 runtime retained resources or lost completions.',422);
  assert(report.host_completion_capacity_reached===false&&report.host_completion_loss_exhausted===false&&report.provider_opened===16&&report.provider_closed===16&&report.provider_binds===1&&report.provider_unbound===1&&Number.isSafeInteger(report.provider_read_attempts)&&Number(report.provider_read_attempts)>0&&report.cleanup_stage==='closed','runtime_receipt_failed','V3 runtime did not close all provider resources.',422);
  for(const [key,expected] of [['bank_sha256',bundle.bankHash],['bundle_manifest_sha256',bundle.manifestHash],['content_sha256',bundle.contentHash],['platform_profile_sha256',bundle.platformHash],['script_sha256',draft.script_sha256],['output_sha256',sha256(wav)]] as const)assert(receiptHash(report[key])===expected,'runtime_receipt_failed','V3 runtime receipt is stale or belongs to another bundle.',422);
  for(const [key,expected] of [['resolved_state_ids',bundle.states],['resolved_segment_ids',bundle.segments],['resolved_transition_ids',bundle.edges],['route_state_ids',bundle.routeStates],['route_edge_ids',bundle.routeEdges]] as const)assert(JSON.stringify(ids(report[key]))===JSON.stringify(expected),'runtime_receipt_failed','V3 runtime graph or route differs from the source-bound bundle.',422);
  const stateCount=draft.route.state_ids.length,edgeCount=draft.route.edge_ids.length,actions=stateCount+1;
  assert(report.state_count===draft.states.length&&report.edge_count===draft.edges.length&&report.route_state_count===stateCount&&report.route_edge_count===edgeCount&&stableId(report.initial_state_id)===bundle.initialState&&report.expected_action_count===actions&&report.script_actions_completed===actions&&report.request_accepted===actions&&report.request_terminal===actions,'runtime_receipt_failed','V3 runtime did not complete the requested graph route.',422);
  assert(Array.isArray(report.stages)&&report.stages.length===stateCount&&Array.isArray(report.transitions)&&report.transitions.length===edgeCount&&Array.isArray(report.requests)&&report.requests.length===actions,'runtime_receipt_failed','V3 runtime observations are incomplete.',422);
  assert(wav.length>=44&&wav.subarray(0,4).toString()==='RIFF'&&wav.subarray(8,12).toString()==='WAVE'&&wav.readUInt32LE(4)===wav.length-8&&wav.subarray(12,16).toString()==='fmt '&&wav.readUInt32LE(16)===16&&wav.readUInt16LE(20)===1&&wav.readUInt16LE(22)===2&&wav.readUInt32LE(24)===48000&&wav.readUInt32LE(28)===192000&&wav.readUInt16LE(32)===4&&wav.readUInt16LE(34)===16&&wav.subarray(36,40).toString()==='data'&&wav.readUInt32LE(40)===wav.length-44&&(wav.length-44)%4===0,'wav_receipt_mismatch','V3 WAV is not bounded canonical stereo PCM16.',422);
  const frames=(wav.length-44)/4;assert(frames>=bundle.actions.at(-1)!.at_frame&&frames%256===0&&frames<=1048576&&report.rendered_frames===frames&&report.sample_rate===48000&&report.channels===2&&report.overlap_frames===6000,'wav_receipt_mismatch','V3 WAV dimensions do not match execution.',422);
  const integer=(value:unknown)=>{assert(Number.isSafeInteger(value)&&Number(value)>=0,'invalid_v3_report','Missing or invalid native execution observation.',422);return Number(value);};
  const frame=(value:unknown)=>{const n=integer(value);assert(n<=frames,'invalid_v3_report','Native observation lies beyond the rendered audio.',422);return n;};
  const requests=report.requests.map(record),stages=report.stages.map(record),transitions=report.transitions.map(record);const requestIds=new Set<string>(),phases=new Set<string>();
  const context=stableId(requests[0].bank_context),generation=stableId(requests[0].asset_generation);
  for(const [i,r] of requests.entries()){
    const script=bundle.actions[i],id=stableId(r.request_id);assert(!requestIds.has(id)&&r.action_id===i+1&&r.operation===script.action&&r.accepted_count===1&&r.terminal==='executed'&&r.input_order===null,'runtime_receipt_failed','V3 request was not executed exactly once.',422);requestIds.add(id);integer(r.accepted_control_tick);
    const submitted=frame(r.submitted_frame),accepted=frame(r.accepted_render_frame),effective=frame(r.effective_frame),terminal=frame(r.terminal_observed_frame),settled=frame(r.settled_frame);
    assert(script.at_frame<=submitted&&submitted<=accepted&&accepted<=effective&&effective<=terminal&&terminal<=settled&&settled<=script.deadline_frame,'runtime_receipt_failed','V3 request observations violate execution ordering or deadline.',422);
    const phase=['phase_context','phase_transport_epoch','phase_plan_id','phase_plan_epoch','phase_id','phase_asset_generation'].map(k=>stableId(r[k]));const key=JSON.stringify(phase);assert(!phases.has(key)&&phase[0]===context&&phase[5]===generation&&stableId(r.bank_context)===context&&stableId(r.asset_generation)===generation,'runtime_receipt_failed','V3 request phase or bank ownership differs.',422);phases.add(key);
    if(i)assert(BigInt('0x'+id)>BigInt('0x'+String(requests[i-1].request_id))&&submitted>=frame(requests[i-1].settled_frame),'runtime_receipt_failed','V3 requests overlap or have stale identity.',422);
  }
  const trackAt=(id:string)=>bundle.tracks[bundle.states.indexOf(id)];const segmentAt=(id:string)=>bundle.segments[bundle.states.indexOf(id)];
  for(const [i,stage] of stages.entries()){
    const state=bundle.routeStates[i],entry=frame(stage.entry_frame),end=i+1<stages.length?frame(stages[i+1].entry_frame):frame(requests.at(-1)!.submitted_frame);
    assert(stableId(stage.state_id)===state&&stableId(stage.segment_id)===segmentAt(state)&&stage.track_count===trackAt(state)&&entry===requests[i].effective_frame&&stage.compare_start_frame===entry+(i===0?1024:6000)&&stage.compare_end_frame===end&&frame(stage.compare_start_frame)<=end&&stableId(stage.asset_generation)===generation&&stableId(stage.transport_epoch)===stableId(requests[i].phase_transport_epoch)&&stage.transport_epoch===stages[0].transport_epoch,'runtime_receipt_failed','V3 stage observations are not bound to route, tracks and source phase.',422);
  }
  for(const [i,t] of transitions.entries()){
    const from=bundle.routeStates[i],to=bundle.routeStates[i+1],onset=frame(t.onset_frame),settled=frame(t.settled_frame);
    assert(stableId(t.edge_id)===bundle.routeEdges[i]&&stableId(t.request_id)===requests[i+1].request_id&&stableId(t.from_state)===from&&stableId(t.to_state)===to&&stableId(t.source_segment)===segmentAt(from)&&stableId(t.target_segment)===segmentAt(to)&&onset===stages[i+1].entry_frame&&(onset-frame(stages[i].entry_frame))%(draft.fixed_meter?.loop_frames??draft.constant_tempo?.loop_frames??384000)===bundle.routeExitFrames[i]&&t.overlap_frames===6000&&integer(t.retired_groups_at_onset)>0&&t.settled_window_count===trackAt(to)&&settled===requests[i+1].settled_frame&&settled>=onset+6000&&settled<=onset+6000+8192+255&&settled<=bundle.actions[i+1].deadline_frame&&frame(requests[i+2].submitted_frame)>=settled,'runtime_receipt_failed','V3 edge transition observations are incomplete or inconsistent.',422);
  }
  const expectedCompletions=bundle.routeStates.reduce((n,id)=>n+trackAt(id),overlay?1:0),minimumPeak=Math.max(...bundle.routeStates.map(trackAt));
  assert(Array.isArray(report.host_completions)&&report.host_completions.length===expectedCompletions&&report.host_completion_count===expectedCompletions&&integer(report.peak_music_instances)>=minimumPeak&&Number(report.peak_music_instances)<=(overlay?9:8)&&integer(report.peak_stream_windows)>=minimumPeak&&Number(report.peak_stream_windows)<=8,'runtime_receipt_failed','V3 runtime completion inventory or bounded peaks differ.',422);
  const completed=new Set<string>();for(const value of report.host_completions){const completion=record(value),instance=record(completion.instance);const index=integer(instance.index),gen=positive(instance.generation),key=`${index}:${gen}`;assert(!completed.has(key)&&(completion.reason==='finished'||completion.reason==='stopped'),'runtime_receipt_failed','V3 runtime contains duplicate or unsuccessful completions.',422);completed.add(key);}
  assert(Array.isArray(report.resolved_sources)&&report.resolved_sources.length===16,'runtime_receipt_failed','V3 runtime retained-source inventory is incomplete.',422);
  const seen=new Set<string>();for(const value of report.resolved_sources){const source=record(value),id=stableId(source.sound_id),expected=bundle.sources.find(s=>s.id===id);assert(expected&&!seen.has(id)&&source.frames===(draft.fixed_meter?.loop_frames??draft.constant_tempo?.loop_frames??384000)&&source.channels===1&&receiptHash(source.source_sha256)===expected.hash,'runtime_receipt_failed','V3 runtime resolved sources differ from the bound inventory.',422);seen.add(id);}

}

/** Exact opt-in entry; old fixed-only scene wrappers remain isolated. */
export function validateConstantTempoOverlaySceneBundle(draft:DraftV3,files:Parameters<typeof validateV3Bundle>[2]):V3BundleFacts {
  assert(supportsConstantTempoStingerEdit(draft)&&!draft.dirty,'unsupported_overlay','Expected saved versioned constant-tempo Stinger draft.',409);
  return validateSceneBundle(null,draft,files);
}
export function validateConstantTempoOverlaySceneRuntime(report:Record<string,unknown>,draft:DraftV3,bundle:V3BundleFacts,wav:Buffer):void {
  assert(supportsConstantTempoStingerEdit(draft)&&!draft.dirty,'unsupported_overlay','Expected saved versioned constant-tempo Stinger runtime.',409);
  return validateSceneRuntime(report,draft,bundle,wav,true);
}
