/** Current-draft offline audition. Never saves, publishes, or rewrites history. */
import {isDeepStrictEqual} from 'node:util';
import {LIMITS} from './contracts.ts';
import type {Artifact,Draft,DraftV3,DraftAuditionArtifact,DraftAuditionRequest,OperationSnapshot,PlanV3,RouteAuditionRequest,SessionSnapshot} from './contracts.ts';
import {assert,fields,hashString,identity,positive,sha256} from './safety.ts';
import {parseV3Plan,validateV3Draft,supportsConstantTempoEdit} from './graph_v3.ts';
import {supportsRouteAudition,resolveAuditionRoute,routeAuditionArtifact,validateAuditionDraft} from './route_audition.ts';

export const supportsDraftAudition=(draft:Draft):draft is DraftV3=>supportsRouteAudition(draft)&&draft.fixed_meter===undefined&&draft.fixed_meter_edit===undefined&&(!draft.constant_tempo||supportsConstantTempoEdit(draft));
function parseDraftRoute(value:unknown,draft:DraftV3):RouteAuditionRequest {
  const r=fields(value,['stateIds','expectedSourceSha256','expectedPolicySha256']);
  const source=hashString(r.expectedSourceSha256),policy=hashString(r.expectedPolicySha256);
  assert(source===draft.draft_sha256&&policy===draft.policy_sha256,'stale_route','The current draft source or policy changed.',409);
  return {stateIds:resolveAuditionRoute(r.stateIds,draft).state_ids,expectedSourceSha256:source,expectedPolicySha256:policy};
}
/** Run after request-ID lookup, and before allocating an operation. */
export function parseDraftAuditionRequest(value:unknown,session:Pick<SessionSnapshot,'revision'|'draft'>,available:boolean):DraftAuditionRequest {
  const r=fields(value,['requestId','expectedRevision','expectedDraftSha256','expectedPlanSha256'],['route']);
  const requestId=identity(r.requestId),expectedRevision=positive(r.expectedRevision),expectedDraftSha256=hashString(r.expectedDraftSha256),expectedPlanSha256=hashString(r.expectedPlanSha256);
  assert(supportsDraftAudition(session.draft),'unsupported_draft_audition','Current-draft audition requires a supported native V3 graph capability.',409);
  assert(available,'draft_audition_unavailable','Pinned V3 project and runtime tools are required for current-draft audition.',409);
  assert(expectedRevision===session.revision,'stale_revision','The session changed. Reload its latest snapshot.',409);
  assert(expectedDraftSha256===session.draft.draft_sha256&&expectedPlanSha256===session.draft.plan_sha256,'stale_draft_audition','The draft source or cumulative history plan changed.',409);
  return {requestId,expectedRevision,expectedDraftSha256,expectedPlanSha256,...(r.route===undefined?{}:{route:parseDraftRoute(r.route,session.draft)})};
}
/** A detached exact cumulative plan; the temporary route is never durable. */
export function draftAuditionPlan(base:PlanV3,draft:DraftV3,request?:RouteAuditionRequest) {
  assert(supportsDraftAudition(draft),'unsupported_draft_audition','This profile cannot be auditioned as an ordinary draft.',409);
  const checked=structuredClone(parseV3Plan(base)),baseText=JSON.stringify(checked)+'\n',baseSha256=sha256(baseText);
  validateV3Draft(draft as unknown as Record<string,unknown>,checked,baseSha256);
  const route=request?resolveAuditionRoute(parseDraftRoute(request,draft).stateIds,draft):structuredClone(draft.route);
  const text=JSON.stringify(request?{...checked,route:route.state_ids}:checked)+'\n';
  assert(Buffer.byteLength(text)<=16*1024,'plan_limit','Draft audition plan exceeds the native plan byte limit.',409);
  return {base:checked,baseText,baseSha256,text,sha256:sha256(text),route};
}
export function validateDraftAuditionPreview(raw:Record<string,unknown>,baseline:DraftV3,plan:ReturnType<typeof draftAuditionPlan>,custom:boolean):DraftV3 {
  const draft=validateAuditionDraft(raw,baseline,plan.base,plan.sha256,plan.route);
  // Default is a replay of the identical program, not a route derivative.
  if(!custom)assert(isDeepStrictEqual(draft,baseline),'draft_preview_mismatch','Native draft replay changed source, history, route or capabilities.',422);
  return draft;
}
export function draftAuditionArtifact(draft:DraftV3,plan:PlanV3):DraftAuditionArtifact {
  const p=draftAuditionPlan(plan,draft);
  return {schema:'bugu.sme.draft-audition/v1',baseProjectSha256:draft.base_project_sha256,authoritySha256:draft.authority_sha256,savedRevision:draft.saved_revision,documentRevision:draft.document_revision,generation:draft.generation,draftPlanSha256:p.baseSha256,actionCount:p.base.actions.length,dirty:draft.dirty,sourceDirty:draft.source_dirty,historyDirty:draft.history_dirty};
}
/** Separate from saved-artifact admission; dirty alone never makes audio safe. */
export function assertCurrentDraftArtifact(artifact:Artifact,session:SessionSnapshot,operation:OperationSnapshot|undefined,base:PlanV3):void {
  assert(supportsDraftAudition(session.draft),'stale_artifact','This profile cannot own current-draft audio.',409);
  assert(operation?.kind==='draft-audition'&&operation.status==='succeeded'&&operation.phase==='complete'&&operation.receiptStatus==='persisted'&&operation.cancelRequested===false&&operation.cancellable===false&&typeof operation.finishedAt==='string'&&Number.isFinite(Date.parse(operation.finishedAt))&&!operation.publication,'stale_artifact','Draft audition has no confirmed successful closure.',409);
  assert(operation.sessionId===session.id&&operation.session?.id===session.id&&session.revision===artifact.revision&&session.artifact?.id===artifact.id&&isDeepStrictEqual(artifact,session.artifact)&&isDeepStrictEqual(artifact,operation.artifact),'stale_artifact','Draft audio differs from its current session or successful operation.',409);
  assert(operation.session.projectId===session.projectId&&operation.session.revision===session.revision&&operation.session.actionCount===session.actionCount&&operation.session.generation===session.generation&&isDeepStrictEqual(operation.session.draft,session.draft),'stale_artifact','Draft audio no longer matches the full native source and history snapshot.',409);
  const a=fields(artifact,['id','url','sha256','bytes','revision','mediaType','routeAudition','draftAudition']);
  assert(typeof a.id==='string'&&/^[a-f0-9-]{36}$/.test(a.id)&&a.url===`/api/artifacts/${a.id}`&&a.mediaType==='audio/wav'&&Number.isSafeInteger(a.bytes)&&Number(a.bytes)>=44&&Number(a.bytes)<=LIMITS.wavBytes,'stale_artifact','Invalid current-draft WAV identity.',409);hashString(a.sha256);
  const d=fields(a.draftAudition,['schema','baseProjectSha256','authoritySha256','savedRevision','documentRevision','generation','draftPlanSha256','actionCount','dirty','sourceDirty','historyDirty']);
  assert(isDeepStrictEqual(d,draftAuditionArtifact(session.draft,base))&&d.actionCount===session.actionCount&&d.generation===session.generation,'stale_artifact','Draft audio lost its cumulative source/history binding.',409);
  const r=fields(a.routeAudition,['schema','mode','stateIds','edgeIds','sourceSha256','policySha256','scriptSha256','provenanceSha256','routeBindingSha256','planSha256','stopAtFrame']);
  assert(r.schema==='bugu.sme.route-audition/v1'&&(r.mode==='default'||r.mode==='custom'),'stale_artifact','Invalid draft route identity.',409);
  for(const key of ['sourceSha256','policySha256','scriptSha256','provenanceSha256','routeBindingSha256','planSha256'])hashString(r[key]);
  const plan=draftAuditionPlan(base,session.draft,r.mode==='custom'?parseDraftRoute({stateIds:r.stateIds,expectedSourceSha256:r.sourceSha256,expectedPolicySha256:r.policySha256},session.draft):undefined);
  const expected=routeAuditionArtifact({...session.draft,route:plan.route,...(r.mode==='custom'?{script_sha256:String(r.scriptSha256),provenance_sha256:String(r.provenanceSha256),route_binding_sha256:String(r.routeBindingSha256)}:{})},r.mode,plan.sha256);
  assert(isDeepStrictEqual(r,expected),'stale_artifact','Draft audio differs from its exact operation-local route program.',409);
}
