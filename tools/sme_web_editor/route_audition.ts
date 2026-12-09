/** Operation-local offline routes. Native remains the script/provenance authority. */
import {isDeepStrictEqual} from 'node:util';
import type {Draft, DraftV3, GraphRoute, PlanV3, RouteAuditionArtifact, RouteAuditionRequest} from './contracts.ts';
import {assert, fields, hashString, sha256} from './safety.ts';
import {initialV3Plan, parseV3Plan, V3_DRAFT, validateV3Draft} from './graph_v3.ts';

export function supportsRouteAudition(draft:Draft):draft is DraftV3 {
  return draft.schema===V3_DRAFT&&!draft.stinger_overlay&&!draft.fixed_sidechain;
}
function stateId(value:unknown):string {
  assert(typeof value==='string'&&Buffer.byteLength(value)>0&&Buffer.byteLength(value)<=128&&Buffer.from(value).toString('utf8')===value&&!/[\x00-\x1f\x7f]/.test(value),'invalid_route','Route state IDs must be exact authored UTF-8 strings of 1–128 bytes.');
  return value;
}
export function resolveAuditionRoute(stateIds:unknown,draft:DraftV3):GraphRoute {
  assert(Array.isArray(stateIds)&&stateIds.length>=1&&stateIds.length<=9,'invalid_route','Choose one to nine states, including the initial state.');
  const states=stateIds.map(stateId),known=new Set(draft.states.map(s=>s.id));
  assert(states[0]===draft.initial_state&&states.every(id=>known.has(id)),'invalid_route','The route must begin at the initial state and contain only current graph states.');
  const edges:string[]=[];
  for(let i=1;i<states.length;i++){
    const matches=draft.edges.filter(e=>e.from===states[i-1]&&e.to===states[i]);
    assert(matches.length===1,'invalid_route','Every route hop must follow one existing directed edge.');edges.push(matches[0].id);
  }
  return {state_ids:states,edge_ids:edges};
}
/** Synchronous pre-admission guard: invalid requests never reserve an operation. */
export function parseRouteAuditionRequest(value:unknown,draft:Draft,available:boolean):RouteAuditionRequest {
  assert(supportsRouteAudition(draft)&&draft.fixed_meter===undefined&&draft.fixed_meter_edit===undefined,'unsupported_route_audition','Custom offline routes require an ordinary or exit-Cue V3 graph.',409);
  assert(available,'route_tool_unavailable','Pinned V3 project and runtime tools are required for custom routes.',409);
  const r=fields(value,['stateIds','expectedSourceSha256','expectedPolicySha256']);
  const source=hashString(r.expectedSourceSha256),policy=hashString(r.expectedPolicySha256);
  assert(source===draft.draft_sha256&&policy===draft.policy_sha256,'stale_route','The route source or policy changed. Reload the saved graph.',409);
  assert(!draft.dirty&&!draft.source_dirty&&!draft.history_dirty,'unsaved_draft','Save the source and history before building a custom route.',409);
  return {stateIds:resolveAuditionRoute(r.stateIds,draft).state_ids,expectedSourceSha256:source,expectedPolicySha256:policy};
}
/** The derivative is intentionally NOT accepted by parseV3Plan or recovery. */
export function auditionPlan(base:PlanV3,draft:DraftV3,request?:RouteAuditionRequest):{base:PlanV3;text:string;sha256:string;route:GraphRoute} {
  const checked=parseV3Plan(base);
  assert(supportsRouteAudition(draft)&&!draft.dirty&&checked.actions.length===0,'unsaved_draft','Route audition requires a saved graph with no pending actions.',409);
  assert(draft.fixed_meter===undefined||request===undefined,'unsupported_route_audition','Fixed-meter supports its saved default route only.',409);
  const route=request?resolveAuditionRoute(parseRouteAuditionRequest(request,draft,true).stateIds,draft):structuredClone(draft.route);
  const text=JSON.stringify(request?{...checked,route:route.state_ids}:checked)+'\n';
  assert(Buffer.byteLength(text)<=16*1024,'plan_limit','Audition plan exceeds the native plan byte limit.',409);
  return {base:checked,text,sha256:sha256(text),route};
}
export function validateAuditionDraft(raw:Record<string,unknown>,baseline:DraftV3,base:PlanV3,planHash:string,route:GraphRoute):DraftV3 {
  const draft=validateV3Draft(raw,base,planHash);
  assert(isDeepStrictEqual(draft.route,route),'route_preview_mismatch','Native preview returned a different audition route.',422);
  const invariant=(value:DraftV3)=>Object.fromEntries(Object.entries(value).filter(([key])=>!['route','plan_sha256','script_sha256','provenance_sha256','route_binding_sha256'].includes(key)));
  assert(isDeepStrictEqual(invariant(draft),invariant(baseline)),'route_preview_mismatch','Route preview changed source, graph, history or capabilities.',422);
  return draft;
}
export function auditionStopAtFrame(draft:DraftV3,stateIds:string[]):number {
  let priorFrames=0;
  for(const id of stateIds.slice(0,-1)){
    const frames=draft.cue_timing?draft.cue_timing.states.find(s=>s.state===id)?.frame:(draft.fixed_meter?.bar_frames??draft.constant_tempo?.bar_frames??96000);
    assert(Number.isSafeInteger(frames)&&Number(frames)>0,'invalid_route','Route exit timing is unavailable.');priorFrames+=Number(frames);
  }
  // The terminal state's Cue never controls the final bounded Stop window.
  return Math.floor(priorFrames/256)*256+51200;
}
export function routeAuditionArtifact(draft:DraftV3,mode:RouteAuditionArtifact['mode'],planHash:string):RouteAuditionArtifact {
  assert(draft.fixed_meter===undefined||mode==='default','unsupported_route_audition','Fixed-meter supports its saved default route only.',409);
  return {schema:'bugu.sme.route-audition/v1',mode,stateIds:[...draft.route.state_ids],edgeIds:[...draft.route.edge_ids],sourceSha256:draft.draft_sha256,policySha256:draft.policy_sha256,scriptSha256:draft.script_sha256,provenanceSha256:draft.provenance_sha256,routeBindingSha256:draft.route_binding_sha256,planSha256:hashString(planHash),stopAtFrame:auditionStopAtFrame(draft,draft.route.state_ids)};
}
/** Source-bound artifact metadata, distinct from the session's default route. */
export function assertRouteArtifact(value:unknown,draft:Draft):void {
  assert(supportsRouteAudition(draft),'stale_artifact','This profile cannot own a route audition artifact.',409);
  const r=fields(value,['schema','mode','stateIds','edgeIds','sourceSha256','policySha256','scriptSha256','provenanceSha256','routeBindingSha256','planSha256','stopAtFrame']);
  assert(r.schema==='bugu.sme.route-audition/v1'&&(r.mode==='default'||r.mode==='custom'),'stale_artifact','Invalid route artifact identity.',409);
  const route=resolveAuditionRoute(r.stateIds,draft);
  assert(isDeepStrictEqual(r.edgeIds,route.edge_ids)&&r.sourceSha256===draft.draft_sha256&&r.policySha256===draft.policy_sha256&&r.stopAtFrame===auditionStopAtFrame(draft,route.state_ids),'stale_artifact','Route artifact no longer matches its source or graph.',409);
  for(const key of ['sourceSha256','policySha256','scriptSha256','provenanceSha256','routeBindingSha256','planSha256'])hashString(r[key]);
  if(r.mode==='default'){
    const base=initialV3Plan(draft.base_project_sha256,draft.policy_sha256,draft.authority_sha256,draft.saved_revision);
    assert(isDeepStrictEqual(r,routeAuditionArtifact(draft,'default',sha256(JSON.stringify(base)+'\n'))),'stale_artifact','Default artifact differs from the current native default route.',409);
  }else{
    const base=initialV3Plan(draft.base_project_sha256,draft.policy_sha256,draft.authority_sha256,draft.saved_revision);
    assert(r.planSha256===sha256(JSON.stringify({...base,route:route.state_ids})+'\n'),'stale_artifact','Custom artifact does not match its operation-local route plan.',409);
  }
}
