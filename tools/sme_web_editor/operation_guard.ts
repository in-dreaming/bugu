import {isDeepStrictEqual} from 'node:util';
import {assertRouteArtifact, supportsRouteAudition} from './route_audition.ts';
import { LIMITS } from './contracts.ts';
import type { Artifact, SessionSnapshot, OperationSnapshot, OperationKind } from './contracts.ts';
import { assert, identity, positive } from './safety.ts';
/** Shared by advertised capability and HTTP cancellation admission. */
export function isCancellableOperationKind(kind:OperationKind):boolean {return ['inspect-runtime','inspect-build','runtime-export','export','validate','build','draft-audition','initial-live','graph-edge-live'].includes(kind);}
/** One atomic admission owner, used directly by the HTTP server. Never evicts IDs. */
export class AdmissionGate {
  private requests = new Map<string,{fingerprint:string;operationId:string}>();
  private activeId:string|null = null;
  private uncertain = false;
  get active():string|null {return this.activeId;}
  get poisoned():boolean {return this.uncertain;}
  existing(requestId:string,fingerprint:string):string|null {
    identity(requestId);const previous=this.requests.get(requestId);if(!previous)return null;
    assert(previous.fingerprint===fingerprint,'request_id_conflict','This request ID was already used for different content.',409);return previous.operationId;
  }
  reserve(request:{requestId:string;fingerprint:string;operationId:string;expectedRevision?:unknown;actualRevision?:number}):{operationId:string;duplicate:boolean} {
    const previous=this.existing(request.requestId,request.fingerprint);if(previous)return {operationId:previous,duplicate:true};
    assert(!this.uncertain,'custody_unknown','Process cleanup is unresolved. The engine remains locked.',503);
    assert(!this.activeId,'operation_busy','Another operation is running. Wait for its receipt.',409);
    assert(this.requests.size<LIMITS.operations,'operation_limit','This server reached its operation limit. Preserve its working directory and restart with a fresh one.',409);
    if(request.actualRevision!==undefined)assert(positive(request.expectedRevision)===request.actualRevision,'stale_revision','The session changed. Reload its latest snapshot.',409);
    this.activeId=request.operationId;this.requests.set(request.requestId,{fingerprint:request.fingerprint,operationId:request.operationId});return {operationId:request.operationId,duplicate:false};
  }
  release(operationId:string,custodyUnknown=false):void {
    assert(this.activeId===operationId,'operation_owner','Only the active operation can release admission.',500);
    if(custodyUnknown){this.uncertain=true;return;}if(!this.uncertain)this.activeId=null;
  }
}
export function assertCurrentArtifact(artifact:Artifact,session:Pick<SessionSnapshot,'revision'|'artifact'|'draft'>&Partial<Pick<SessionSnapshot,'id'>>,operation:(Pick<OperationSnapshot,'status'>&Partial<Pick<OperationSnapshot,'artifact'|'kind'|'sessionId'>>)|undefined):void {
  assert(artifact.draftAudition===undefined&&operation?.kind!=='draft-audition','stale_artifact','Current-draft audition is not a saved Build artifact.',409);
  assert(operation?.status==='succeeded'&&session.revision===artifact.revision&&session.artifact?.id===artifact.id&&!session.draft.dirty,'stale_artifact','This artifact is not current for the session.',409);
  if(artifact.routeAudition!==undefined||supportsRouteAudition(session.draft)){
    assertRouteArtifact(artifact.routeAudition,session.draft);
    assert(operation.kind==='build'&&operation.sessionId===session.id&&isDeepStrictEqual(artifact,session.artifact)&&isDeepStrictEqual(artifact,operation.artifact),'stale_artifact','Route artifact differs from the successful build or current session.',409);
  }
}
