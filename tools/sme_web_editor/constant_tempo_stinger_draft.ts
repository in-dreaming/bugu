/** Versioned current-draft proof. Private saved render copies never become saved-session authority. */
import {isDeepStrictEqual as equal} from 'node:util';
import {supportsConstantTempoStingerEdit} from './graph_v3.ts';
import {assert,fields,hashString,positive,sha256} from './safety.ts';
import type {Artifact,ConstantTempoStingerDraftArtifact,DraftV3,PlanV3,SessionSnapshot,OperationSnapshot} from './contracts.ts';
import {triggerFrame} from './stinger_source.ts';
export function constantTempoStingerDraftProof(d:DraftV3,plan:PlanV3):ConstantTempoStingerDraftArtifact {
 assert(supportsConstantTempoStingerEdit(d),'unsupported_draft_audition','Explicit versioned Stinger capability required.',409);
 return {schema:'bugu.sme.constant-tempo-stinger-draft-audition/v1',baseProjectSha256:d.base_project_sha256,authoritySha256:d.authority_sha256,savedRevision:d.saved_revision,documentRevision:d.document_revision,generation:d.generation,draftPlanSha256:sha256(JSON.stringify(plan)+'\n'),actionCount:plan.actions.length,dirty:d.dirty,sourceDirty:d.source_dirty,historyDirty:d.history_dirty,renderedGeneration:d.generation+1};
}
export function parseConstantTempoStingerDraftRequest(value:unknown,s:SessionSnapshot,pins:boolean,plan:PlanV3):number {
 const r=fields(value,['requestId','expectedRevision','expectedDraftSha256','expectedPlanSha256','triggerAtFrame']);
 assert(pins&&s.draft.schema==='bugu.sme.web-draft/v3'&&supportsConstantTempoStingerEdit(s.draft),'unsupported_draft_audition','Register all explicit versioned Stinger pins.',409);
 assert(positive(r.expectedRevision)===s.revision&&hashString(r.expectedDraftSha256)===s.draft.draft_sha256&&hashString(r.expectedPlanSha256)===sha256(JSON.stringify(plan)+'\n'),'stale_draft_audition','Draft source or cumulative plan changed.',409);
 return triggerFrame(r.triggerAtFrame);
}
export function assertCurrentConstantTempoStingerDraft(a:Artifact,s:SessionSnapshot,op:OperationSnapshot|undefined,plan:PlanV3):void {
 assert(s.draft.schema==='bugu.sme.web-draft/v3'&&supportsConstantTempoStingerEdit(s.draft),'stale_artifact','Explicit versioned draft required.',409);
 assert(op?.kind==='draft-audition'&&op.status==='succeeded'&&op.phase==='complete'&&op.receiptStatus==='persisted'&&!op.cancelRequested&&!op.cancellable&&!op.publication&&typeof op.finishedAt==='string','stale_artifact','Draft render closure is incomplete.',409);
 assert(op.sessionId===s.id&&op.session?.id===s.id&&op.session.projectId===s.projectId&&op.session.revision===s.revision&&equal(op.session.draft,s.draft)&&a.revision===s.revision&&equal(a,s.artifact)&&equal(a,op.artifact),'stale_artifact','Draft render no longer matches the current session.',409);
 assert(a.constantTempoStinger?.schema==='bugu.sme.constant-tempo-stinger-artifact/v1'&&a.constantTempoStinger.bpm===s.draft.constant_tempo!.bpm&&a.overlay?.acknowledged===true&&!a.routeAudition&&!a.draftAudition&&!a.sidechain&&equal(a.constantTempoStingerDraft,constantTempoStingerDraftProof(s.draft,plan)),'stale_artifact','Draft render version or source/history proof differs.',409);
}
