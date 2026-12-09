import {parseAuthoredScenePolicy,authoredPolicyPath} from './authored_scene_http.ts';
import {supportsAuthoredTimingEdit,initialV3Plan} from './graph_v3.ts';
import {parseStingerSidechainAttachRequest,assertStingerSidechainAttachSource,nativeStingerSidechainAttachRequest,validateStingerSidechainAttachReceipt,validateStingerSidechainAttachReopened,validateStingerSidechainAttachMedia,validateSidechainAttachedSource} from './stinger_sidechain_attach.ts';
import {parseStingerCheckpointRequest,assertStingerCheckpointSource,nativeStingerCheckpointRequest,validateStingerCheckpointReceipt,validateStingerCheckpointReopened,validateStingerCheckpointMedia} from './stinger_checkpoint.ts';
import {parseOverlayDefinition} from './stinger_source.ts';
import {validateReplacementSourceTree,validateReplacedSource,parseReplaceManifest,assertReplaceSource,readStingerMediaReplaceBody,nativeReplaceRequest,validateStingerMediaReplaceReceipt,validateStingerMediaReplaceReopened} from './stinger_media_replace.ts';
import {isFixedMeter} from './fixed_meter.ts';
import {validateAttachedSource,parseAttachManifest,readStingerAttachBody,nativeAttachRequest,validateStingerAttachReceipt,validateStingerAttachReopened} from './stinger_attach.ts';
import {supportsConstantTempoStingerPortable,CONSTANT_TEMPO_STINGER_TOOL_ROLES} from './constant_tempo_stinger_portable_export.ts';
import {isConstantTempo,type ConstantTempoBpm} from './constant_tempo.ts';
import {parseMediaManifest,nativeMediaRequest,validateMediaReceipt,validateMediaReopened,MEDIA_UPDATE_LIMITS,readMediaUpdate,validateMediaLedgerTransfer,parseMediaCheckRecord,validateMediaCheckReceipt,validateMediaCheckPublication} from './media_update.ts';
import {validateCurrentMediaLedger} from './media_source_ledger.ts';
import {checkpointHistoryActions,validateCheckpointReceipt,validateCheckpointReopened} from './project_checkpoint.ts';
import type {DraftV3} from './contracts.ts';
import {isDeepStrictEqual} from 'node:util';
import {PREPARATION_FILES,preparationView,verifyPreparationEvidence,type PreparationEvidence} from './wav_preparation.ts';
/** Explicit read-only import from a retired local bridge. Never resumes a job. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import type { Plan, LegacyPlanAction, DiskRecovery, OperationSnapshot } from './contracts.ts';
import { LIMITS } from './contracts.ts';
import { absolute, assert, displayName, fields, hashString, identity, positive, readBounded, record, safeExisting, scanTree, sha256, within } from './safety.ts';
import { V3_PLAN, parseV3Plan, parseV3RecoveryBinding, v3RecoveryBinding } from './graph_v3.ts';
import { CREATE_STAGE_INTENT, CREATE_STAGE_RECEIPT, createStagePublication, graphCreatePolicy, parseCreateStagePublication, parseCreateStageRecord, nativeReceiptHash, validateRecipeStageReceipt, validateGraphInitReceipt } from './graph_creation.ts';
import { parseStemUpload, STEM_UPLOAD_LIMITS, type ParsedStemUpload } from './stem_upload.ts';
import { STEM_CHECK_RECEIPT, parseStemCheckResult, rejectedStemCheck, validateStemPreflightReceipt } from './stem_preflight.ts';
export const RESTART_SCHEMA = 'bugu.sme.web-restart/v1';
const MAX_STATE_BYTES = 128 * 1024;
const STEM_UPLOAD_INTENT = 'stem-upload-intent.json';
const MAX_STEM_UPLOAD_BYTES = STEM_UPLOAD_LIMITS.uploadBytes;
const MAX_STEM_INPUT_BYTES = 20 * 1024 * 1024;
type StemIntent = NonNullable<OperationSnapshot['stemUpload']>;
type StemCheckEvidence = { result: ReturnType<typeof parseStemCheckResult>; nativeReceipt: Record<string,unknown> | null };
type StemEvidence = { fixedMeter?:boolean; bpm?:ConstantTempoBpm; intent: StemIntent; sourceBytes: number; policySha256: string; inputTreeSha256: string; archiveSha256: string; check?: StemCheckEvidence; outputPresent: boolean };
const UUID = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
function uuid(value: unknown): string { assert(typeof value === 'string' && UUID.test(value), 'invalid_recovery_identity', 'Invalid recovery identity.'); return value; }
export interface DurableSession {
  schema: typeof RESTART_SCHEMA; instanceId: string; sessionId: string;
  project: { id: string; name: string; path: string; seal: string; baseHash: string; planSchema: Plan['schema']; derived: boolean };
  revision: number; snapshotHash: string; draftHash: string; dirty: boolean; generation: number; operationId: string | null; plan: Plan; v3?: ReturnType<typeof v3RecoveryBinding>;
}
export interface Catalog {
  root: string; fingerprint: string; candidates: Map<string, DurableSession>; preparations:Map<string,PreparationEvidence>; view: DiskRecovery;
}
function authored(value: unknown): string { assert(typeof value === 'string' && value.length > 0 && Buffer.byteLength(value) <= 255 && !/[\x00-\x1f\x7f]/.test(value), 'invalid_recovery_plan', 'Invalid authored identity.'); return value; }
function expectedGain(value: unknown): number { assert(typeof value === 'number' && Number.isFinite(value),'invalid_recovery_plan','Invalid expected gain.');return value; }
function gain(value: unknown): number { assert(Number.isInteger(value) && Number(value) >= -60 && Number(value) <= 0,'invalid_recovery_plan','Invalid gain.');return Number(value); }
export function parseDurable(value: unknown, root: string, instanceId: string): DurableSession {
  const raw=fields(value,['schema','instanceId','sessionId','project','revision','snapshotHash','draftHash','dirty','generation','operationId','plan'],['v3']);
  assert(raw.schema===RESTART_SCHEMA && raw.instanceId===instanceId,'unsupported_recovery_version','Recovery version or owner does not match.');
  const project=fields(raw.project,['id','name','path','seal','baseHash','derived'],['planSchema']);
  assert(typeof project.derived==='boolean','invalid_recovery_project','Invalid project origin.');
  const projectPath=absolute(project.path);
  if(project.derived) assert(within(path.join(root,'operations'),projectPath),'recovery_scope','Derived recovery source escaped its prior operation root.');
  const planSchema=project.planSchema===undefined?'bugu.sme.scene-edit/v1':project.planSchema;
  assert(planSchema==='bugu.sme.scene-edit/v1'||planSchema==='bugu.sme.scene-edit/v2'||planSchema===V3_PLAN,'invalid_recovery_plan','Invalid persisted capability version.');
  const p={planSchema:planSchema as Plan['schema'],id:identity(project.id),name:displayName(project.name),path:projectPath,seal:hashString(project.seal),baseHash:hashString(project.baseHash),derived:project.derived};
  if(p.planSchema===V3_PLAN){
    const plan=parseV3Plan(raw.plan),v3=parseV3RecoveryBinding(raw.v3);
    assert(plan.expected_project_sha256===p.baseHash&&plan.expected_policy_sha256===v3.policyHash&&plan.expected_provenance_sha256===v3.authorityHash&&plan.expected_revision===v3.savedRevision&&v3.documentRevision===v3.savedRevision+plan.actions.length,'invalid_recovery_plan','V3 source, policy or saved history identity differs.');
    assert(typeof raw.dirty==='boolean'&&Number.isInteger(raw.generation)&&Number(raw.generation)>=0&&Number(raw.generation)<=LIMITS.generations,'invalid_recovery_state','Invalid V3 draft state.');
    assert(raw.dirty===((hashString(raw.draftHash)!==p.baseHash)||plan.actions.length>0),'invalid_recovery_state','V3 dirty state disagrees with source/history.');
    return {schema:RESTART_SCHEMA,instanceId,sessionId:uuid(raw.sessionId),project:p,revision:positive(raw.revision),snapshotHash:hashString(raw.snapshotHash),draftHash:hashString(raw.draftHash),dirty:raw.dirty,generation:Number(raw.generation),operationId:raw.operationId===null?null:uuid(raw.operationId),plan,v3};
  }
  assert(raw.v3===undefined,'invalid_recovery_state','Legacy recovery cannot contain V3 identity.');
  // Registered original project IDs need not be UUIDs.
  const plan=fields(raw.plan,['schema','expected_project_sha256','actions']);
  assert(plan.schema===p.planSchema && hashString(plan.expected_project_sha256)===p.baseHash,'invalid_recovery_plan','Invalid base identity.');
  assert(Array.isArray(plan.actions)&&plan.actions.length>=1&&plan.actions.length<=LIMITS.planActions,'invalid_recovery_plan','Invalid action count.');
  const actions:LegacyPlanAction[]=[];
  for(const [index,value] of plan.actions.entries()) {
    const action=fields(value,['operation','document_id','expected_revision','swap'],['gain','exchange','add_track','remove_track']);
    assert(action.document_id===1 && positive(action.expected_revision)===index+1,'invalid_recovery_plan','Invalid replay revision.');
    assert(['add_track','remove_track','exchange','gain','swap','undo','redo','save'].includes(String(action.operation)),'invalid_recovery_plan','Invalid replay action.');
    assert((action.operation==='save')===(index===plan.actions.length-1),'invalid_recovery_plan','Only the final preview marker may be save.');
    const result:LegacyPlanAction={operation:action.operation as LegacyPlanAction['operation'],document_id:1,expected_revision:index+1,swap:null};
    if(action.operation==='swap') {const swap=fields(action.swap,['layer_a','layer_b','expected_sound_a','expected_sound_b']);result.swap={layer_a:authored(swap.layer_a),layer_b:authored(swap.layer_b),expected_sound_a:authored(swap.expected_sound_a),expected_sound_b:authored(swap.expected_sound_b)};}
    else assert(action.swap===null,'invalid_recovery_plan','Unexpected swap payload.');
    if(action.operation==='gain') {const g=fields(action.gain,['layer','expected_gain_db','gain_db']);result.gain={layer:authored(g.layer),expected_gain_db:expectedGain(g.expected_gain_db),gain_db:gain(g.gain_db)};}
    else assert(action.gain===undefined,'invalid_recovery_plan','Unexpected gain payload.');
    if(action.operation==='exchange') {const e=fields(action.exchange,['layer_a','layer_b','expected_segment_a','expected_segment_b']);result.exchange={layer_a:authored(e.layer_a),layer_b:authored(e.layer_b),expected_segment_a:authored(e.expected_segment_a),expected_segment_b:authored(e.expected_segment_b)};}
    else assert(action.exchange===undefined,'invalid_recovery_plan','Unexpected exchange payload.');
    if(action.operation==='add_track'||action.operation==='remove_track')assert(p.planSchema==='bugu.sme.scene-edit/v2','invalid_recovery_plan','Track membership requires explicit V2 capability.');
    if(action.operation==='add_track') {const a=fields(action.add_track,['layer','segment','sound','expected_layer_count']);assert(Number.isInteger(a.expected_layer_count)&&Number(a.expected_layer_count)>=1&&Number(a.expected_layer_count)<4,'invalid_recovery_plan','Invalid expected track count.');result.add_track={layer:authored(a.layer),segment:authored(a.segment),sound:authored(a.sound),expected_layer_count:Number(a.expected_layer_count)};}
    else assert(action.add_track===undefined,'invalid_recovery_plan','Unexpected add payload.');
    if(action.operation==='remove_track') {const r=fields(action.remove_track,['layer','expected_segment','expected_sound']);result.remove_track={layer:authored(r.layer),expected_segment:authored(r.expected_segment),expected_sound:authored(r.expected_sound)};}
    else assert(action.remove_track===undefined,'invalid_recovery_plan','Unexpected remove payload.');
    actions.push(result);
  }
  assert(typeof raw.dirty==='boolean' && Number.isInteger(raw.generation)&&Number(raw.generation)>=0&&Number(raw.generation)<=LIMITS.generations,'invalid_recovery_state','Invalid draft state.');
  return {schema:RESTART_SCHEMA,instanceId,sessionId:uuid(raw.sessionId),project:p,revision:positive(raw.revision),snapshotHash:hashString(raw.snapshotHash),draftHash:hashString(raw.draftHash),dirty:raw.dirty,generation:Number(raw.generation),operationId:raw.operationId===null?null:uuid(raw.operationId),plan:{schema:p.planSchema as 'bugu.sme.scene-edit/v1'|'bugu.sme.scene-edit/v2',expected_project_sha256:p.baseHash,actions}};
}
async function names(dir:string,max:number):Promise<string[]> {
  await safeExisting(dir,'directory');const result:string[]=[];const h=await fs.opendir(dir);
  for await(const entry of h){assert(result.length<max,'recovery_limit','Prior recovery metadata exceeds its bound.');result.push(entry.name);}
  return result.sort();
}
async function metadata(root:string):Promise<{rows:Map<string,Buffer>;fingerprint:string;authoredInitOutputs:Set<string>;stingerSidechainAttachOutputs:Set<string>;stingerCheckpointOutputs:Set<string>;replacementOutputs:Set<string>;attachmentOutputs:Set<string>;stems:Map<string,StemEvidence>;preparations:Map<string,PreparationEvidence>;preparationIssues:{code:string;operationId:string}[]}> {
  await safeExisting(root,'directory');const st=await fs.stat(root);
  assert(typeof process.getuid==='function'&&st.uid===process.getuid()&&(st.mode&0o777)===0o700,'recovery_owner','Recovery requires a private directory owned by this user.');
  const paths=['owner.json'],stemOrigins=new Set<string>(),stemOutputs=new Set<string>(),attachmentOutputs=new Set<string>();
  const authoredInitOutputs=new Set<string>(),replacementOutputs=new Set<string>(),stingerSidechainAttachOutputs=new Set<string>(),stingerCheckpointOutputs=new Set<string>();
  for(const name of ['shutdown.json','imported-recovery.json'])try{await fs.lstat(path.join(root,name));paths.push(name);}catch(e){if((e as NodeJS.ErrnoException).code!=='ENOENT')throw e;}
  for(const name of await names(path.join(root,'sessions'),LIMITS.sessions*4))if(name.endsWith('.restart.json')){uuid(name.slice(0,-13));paths.push(`sessions/${name}`,`sessions/${name.slice(0,-13)}.json`);}
  for(const name of await names(path.join(root,'operations'),LIMITS.operations)){
    uuid(name);
    for(const file of ['stem-input.bin','input-recipe/stem-upload-manifest.json'])try{await fs.lstat(path.join(root,'operations',name,file));stemOrigins.add(`${name}/${file}`);}catch(e){if((e as NodeJS.ErrnoException).code!=='ENOENT')throw e;}
    // A check-only job cannot hide captured output merely by losing a receipt.
    // Graph init input is not proof of publication, but is forbidden for checks.
    // Do not follow these paths or read media here; record their fixed presence.
    for(const file of ['recipe-stage','created-project','graph-init-input'])try{await fs.lstat(path.join(root,'operations',name,file));stemOutputs.add(`${name}/${file}`);}catch(e){if((e as NodeJS.ErrnoException).code!=='ENOENT')throw e;}
    try{await fs.lstat(path.join(root,'operations',name,'stinger-attach-project'));attachmentOutputs.add(name);}catch(e){if((e as NodeJS.ErrnoException).code!=='ENOENT')throw e;}
    try{await fs.lstat(path.join(root,'operations',name,'stinger-media-replace-project'));replacementOutputs.add(name);}catch(e){if((e as NodeJS.ErrnoException).code!=='ENOENT')throw e;}
    try{await fs.lstat(path.join(root,'operations',name,'stinger-checkpoint-project'));stingerCheckpointOutputs.add(name);}catch(e){if((e as NodeJS.ErrnoException).code!=='ENOENT')throw e;}
    try{await fs.lstat(path.join(root,'operations',name,'stinger-sidechain-attach-project'));stingerSidechainAttachOutputs.add(name);}catch(e){if((e as NodeJS.ErrnoException).code!=='ENOENT')throw e;}
    try{await fs.lstat(path.join(root,'operations',name,'authored-project'));authoredInitOutputs.add(name);}catch(e){if((e as NodeJS.ErrnoException).code!=='ENOENT')throw e;}
    paths.push(`operations/${name}/operation.json`);
    for(const file of [...PREPARATION_FILES,'authored-init.stdout.log','authored-init-intent.json','authored-init-receipt.json','authored-init-registration.json','stinger-sidechain-attach.stdout.log','stinger-sidechain-attach-check.stdout.log','stinger-sidechain-attach-intent.json','stinger-sidechain-attach-receipt.json','stinger-sidechain-attach-plan.json','stinger-sidechain-attach-request.json','stinger-sidechain-attach-check.json','stinger-sidechain-attach-registration.json','stinger-sidechain-attach-rejection.json','stinger-checkpoint.stdout.log','stinger-checkpoint-check.stdout.log','stinger-checkpoint-intent.json','stinger-checkpoint-receipt.json','stinger-checkpoint-plan.json','stinger-checkpoint-request.json','stinger-checkpoint-check.json','stinger-checkpoint-registration.json','stinger-checkpoint-rejection.json','stinger-media-replace-intent.json','stinger-media-replace-receipt.json','stinger-media-replace-plan.json','stinger-media-replace-request.json','stinger-media-replace-check.json','stinger-media-replace-registration.json','stinger-media-replace-rejection.json','stinger-attach-intent.json','stinger-attach-receipt.json','stinger-attach-plan.json','stinger-attach-request.json','stinger-attach-check.json','stinger-attach-registration.json','stinger-attach-rejection.json','publication.json','checkpoint-intent.json','checkpoint-receipt.json','checkpoint-plan.json','media-update-intent.json','media-update-receipt.json','media-update-plan.json','media-update-request.json','media-update-registration.json','media-update-check.json','import-intent.json','import-receipt.json',STEM_UPLOAD_INTENT,STEM_CHECK_RECEIPT,CREATE_STAGE_INTENT,CREATE_STAGE_RECEIPT])try{await fs.lstat(path.join(root,'operations',name,file));paths.push(`operations/${name}/${file}`);}catch(e){if((e as NodeJS.ErrnoException).code!=='ENOENT')throw e;}
  }
  const rows=new Map<string,Buffer>();let total=0;
  for(const p of paths){let bytes:Buffer;try{bytes=await readBounded(path.join(root,p),MAX_STATE_BYTES);}catch(error){if(PREPARATION_FILES.some(file=>p.endsWith('/'+file))){bytes=Buffer.from(JSON.stringify({unreadable:true}));rows.set(p,bytes);continue;}if(p.endsWith('/'+STEM_CHECK_RECEIPT))assert(false,'invalid_stem_check_receipt','Stem preflight evidence cannot be safely read. Preserve the prior work directory.');if(p.endsWith('/'+STEM_UPLOAD_INTENT))assert(false,'invalid_stem_upload_intent','Stem upload evidence cannot be safely read. Preserve the prior work directory.');if(p.endsWith('/'+CREATE_STAGE_INTENT)||p.endsWith('/'+CREATE_STAGE_RECEIPT))assert(false,'invalid_create_stage','Creation stage evidence cannot be safely read. Preserve the prior work directory.');throw error;}total+=bytes.length;assert(total<=4*1024*1024,'recovery_limit','Prior recovery metadata exceeds 4 MiB.');rows.set(p,bytes);}
  const stems=await stemEvidence(root,rows,stemOrigins,stemOutputs);
  const preparations=new Map<string,PreparationEvidence>(),preparationIssues:{code:string;operationId:string}[]=[];
  for(const [name,bytes] of rows)if(name.startsWith('operations/')&&name.endsWith('/operation.json')){
    const op=parsed(bytes),id=name.split('/')[1],prefix=`operations/${id}/`;
    const hasReceipt=rows.has(prefix+'preparation-receipt.json');
    if(op.kind!=='prepare-wav'&&!hasReceipt&&!rows.has(prefix+'preparation-intent.json'))continue;
    try{
      assert(op.kind==='prepare-wav'&&op.id===id&&!hasStemSession(rows,root,id)&&!rows.has(prefix+'publication.json')&&!rows.has(prefix+CREATE_STAGE_INTENT)&&!rows.has(prefix+CREATE_STAGE_RECEIPT)&&!op.session&&!op.project&&!op.publication&&!op.artifact&&!op.portableExport&&(op.sessionId===null||op.sessionId===undefined),'invalid_wav_preparation','Preparation cannot contain project authority.');
      if(op.status!=='succeeded')continue;
      assert(hasReceipt&&op.receiptStatus==='persisted'&&op.phase==='complete'&&typeof op.finishedAt==='string'&&Number.isFinite(Date.parse(op.finishedAt))&&op.cancelRequested===false&&op.cancellable===false,'invalid_wav_preparation','Preparation has no successful durable closure.');
      const evidence=await verifyPreparationEvidence(path.join(root,'operations',id)),owner=parsed(rows.get('owner.json'));
      assert(evidence.receipt.instanceId===owner.instanceId&&evidence.receipt.toolSha256===owner.prepareWavToolSha256,'invalid_wav_preparation','Preparation tool or owner binding changed.');
      // Mirror result fields are optional. Independent fixed receipts are authoritative.
      if(op.wavPreparation){const mirror=record(op.wavPreparation);assert(isDeepStrictEqual(mirror,preparationView(evidence,identity(mirror.id),false)),'invalid_wav_preparation','Preparation operation mirror contradicts independent evidence.');}
      preparations.set(id,evidence);
    }catch{preparationIssues.push({code:'invalid_wav_preparation',operationId:id});}
  }
  // Only cryptographic facts enter the catalog. Do not retain another copy of
  // every bounded binary upload in the small metadata rows or fingerprint.
  return {rows,stems,preparations,preparationIssues,authoredInitOutputs,stingerSidechainAttachOutputs,stingerCheckpointOutputs,replacementOutputs,attachmentOutputs,fingerprint:sha256(JSON.stringify({authoredInitOutputs:[...authoredInitOutputs],stingerSidechainAttachOutputs:[...stingerSidechainAttachOutputs],stingerCheckpointOutputs:[...stingerCheckpointOutputs],replacementOutputs:[...replacementOutputs],attachmentOutputs:[...attachmentOutputs],preparations:[...preparations].map(([id,e])=>[id,e.receiptSha256,e.receipt.inputTreeSha256,e.receipt.outputTreeSha256,e.receipt.packageSha256]),preparationIssues,metadata:[...rows].map(([name,bytes])=>[name,sha256(bytes)]),stemOrigins:[...stemOrigins],stemOutputs:[...stemOutputs],stems:[...stems].map(([id,e])=>[id,e.archiveSha256,e.inputTreeSha256])}))};
}
function parsed(bytes:Buffer|undefined):Record<string,unknown> {assert(bytes,'missing_recovery_metadata','Missing recovery metadata.');return record(JSON.parse(bytes.toString('utf8')));}
function parseStemIntent(value:unknown,operationId:string,instanceId:string):StemIntent {
  const r=fields(value,['schema','operationId','requestId','name','instanceId','archiveSha256','archiveBytes','manifestSha256','recipeSha256','inputTreeSha256']);
  assert((r.schema==='bugu.sme.stem-upload-intent/v1'||r.schema==='bugu.sme.stem-upload-intent/v2')&&r.operationId===operationId&&r.instanceId===instanceId,'invalid_stem_upload_intent','Stem upload owner or operation identity changed.');
  assert(positive(r.archiveBytes)<=MAX_STEM_UPLOAD_BYTES,'invalid_stem_upload_intent','Stem upload exceeds its frozen byte bound.');
  return {schema:r.schema,operationId:uuid(r.operationId),requestId:identity(r.requestId),name:displayName(r.name),instanceId:uuid(r.instanceId),archiveSha256:hashString(r.archiveSha256),archiveBytes:Number(r.archiveBytes),manifestSha256:hashString(r.manifestSha256),recipeSha256:hashString(r.recipeSha256),inputTreeSha256:hashString(r.inputTreeSha256)};
}
/** Retained durable state cannot register output for a check-only or rejected
 * operation just because operation.json lost its session/project mirror. */
function hasStemSession(rows:Map<string,Buffer>,root:string,operationId:string):boolean {
  for(const [name,bytes] of rows)if(name.startsWith('sessions/')&&name.endsWith('.restart.json')){
    try{
      const state=parsed(bytes),project=record(state.project);
      if(state.operationId===operationId||(project.derived===true&&typeof project.path==='string'&&path.isAbsolute(project.path)&&within(path.join(root,'operations',operationId),project.path)))return true;
    }catch{/* Ordinary malformed candidates remain subject to parseDurable. */}
  }
  return false;
}
async function stemEvidence(root:string,rows:Map<string,Buffer>,stemOrigins:Set<string>,stemOutputs:Set<string>):Promise<Map<string,StemEvidence>> {
  const result=new Map<string,StemEvidence>();
  for(const [name,bytes] of rows)if(name.startsWith('operations/')&&name.endsWith('/operation.json')){
    const op=parsed(bytes),operationId=name.split('/')[1],prefix=`operations/${operationId}/`,intentBytes=rows.get(prefix+STEM_UPLOAD_INTENT),checkBytes=rows.get(prefix+STEM_CHECK_RECEIPT);
    const outputPresent=stemOutputs.has(operationId+'/recipe-stage')||stemOutputs.has(operationId+'/created-project');
    const capturedOutputPresent=outputPresent||stemOutputs.has(operationId+'/graph-init-input');
    const publicationPresent=Boolean(op.publication||rows.has(prefix+'publication.json')||rows.has(prefix+CREATE_STAGE_INTENT)||rows.has(prefix+CREATE_STAGE_RECEIPT)||outputPresent);
    const checkMentioned=Boolean(checkBytes||Object.hasOwn(op,'stemCheck'));
    assert(!checkMentioned||intentBytes,'invalid_stem_check_receipt','Stem preflight lost its independent upload intent.');
    if(op.kind==='check-stems')assert(!hasStemSession(rows,root,operationId)&&!capturedOutputPresent&&!publicationPresent&&!op.session&&!op.project&&!op.artifact&&!op.portableExport&&(op.sessionId===undefined||op.sessionId===null),'invalid_stem_check_receipt','A check-only operation cannot create graph inputs, publish or register a project, session or artifact.');
    if(!Object.hasOwn(op,'stemUpload')&&!intentBytes){
      assert(op.kind!=='check-stems'||op.status!=='succeeded','invalid_stem_check_receipt','Successful stem preflight lost its upload and check evidence.');
      // A capture may precede the intent, but a publication never may. Retained
      // binary or manifest must not silently downgrade a successful operation.
      const origin=stemOrigins.has(operationId+'/stem-input.bin')||stemOrigins.has(operationId+'/input-recipe/stem-upload-manifest.json');
      assert(!origin||(op.status!=='succeeded'&&!publicationPresent&&!capturedOutputPresent&&!hasStemSession(rows,root,operationId)&&!op.session&&!op.project&&!op.artifact&&!op.portableExport&&(op.sessionId===undefined||op.sessionId===null)),'invalid_stem_upload_intent','Published or registered stem creation lost all upload intent references.');
      continue;
    }
    let upload:ParsedStemUpload;
    let evidence:StemEvidence;
    try{
      assert((op.kind==='create'||op.kind==='check-stems')&&op.id===operationId&&intentBytes,'invalid_stem_upload_intent','Stem creation lost its independent upload intent.');
      const intent=parseStemIntent(parsed(intentBytes),operationId,uuid(parsed(rows.get('owner.json')).instanceId));
      if(Object.hasOwn(op,'stemUpload'))assert(JSON.stringify(parseStemIntent(op.stemUpload,operationId,intent.instanceId))===JSON.stringify(intent),'invalid_stem_upload_intent','Operation and immutable stem upload intents differ.');
      else assert(op.status!=='succeeded','invalid_stem_upload_intent','Successful stem creation lost its operation upload provenance.');
      const input=await readBounded(path.join(root,prefix,'stem-input.bin'),MAX_STEM_UPLOAD_BYTES),archiveSha256=sha256(input);
      assert(input.length===intent.archiveBytes&&archiveSha256===intent.archiveSha256,'invalid_stem_upload_intent','Frozen stem upload bytes differ from their intent.');
      upload=parseStemUpload(input);const manifest=input.subarray(12,12+input.readUInt32LE(8)),recipe=JSON.stringify(upload.recipe)+'\n';
      assert(sha256(manifest)===intent.manifestSha256&&sha256(recipe)===intent.recipeSha256,'invalid_stem_upload_intent','Captured manifest or recipe lost its frozen upload binding.');
      // scanTree framing for this exact fixed layout, derived from the frozen
      // request. An updated tree hash alone cannot excuse extra/mutated files.
      let tree=JSON.stringify(['audio','directory'])+'\n';
      for(const source of [...upload.sources].sort((a,b)=>a.path.localeCompare(b.path)))tree+=JSON.stringify([source.path,'file'])+'\n'+sha256(source.data);
      tree+=JSON.stringify(['recipe.json','file'])+'\n'+sha256(recipe);
      tree+=JSON.stringify(['stem-upload-manifest.json','file'])+'\n'+sha256(manifest);
      const expectedTree=sha256(tree),captured=await scanTree(path.join(root,prefix,'input-recipe'),MAX_STEM_INPUT_BYTES);
      assert(expectedTree===intent.inputTreeSha256&&captured.hash===expectedTree&&captured.files===18,'invalid_stem_upload_intent','Captured stem input tree differs from the frozen upload.');
      evidence={intent,...(upload.profile==='graph-fixed-meter-v3'?{fixedMeter:true}:{}),...(upload.recipe.bpm===undefined?{}:{bpm:upload.recipe.bpm}),sourceBytes:upload.sourceBytes,policySha256:sha256(graphCreatePolicy(upload.profile,upload.recipe.bpm)),inputTreeSha256:captured.hash,archiveSha256,outputPresent};
    }catch{assert(false,'invalid_stem_upload_intent','Stem upload evidence is incomplete or inconsistent. Preserve the prior work directory.');}
    if(evidence.intent.schema==='bugu.sme.stem-upload-intent/v2'||op.kind==='check-stems'||checkMentioned){
      try{
        assert(evidence.intent.schema==='bugu.sme.stem-upload-intent/v2'&&checkBytes,'invalid_stem_check_receipt','Stem preflight cannot be omitted or downgraded to a legacy upload.');
        const receipt=fields(parsed(checkBytes),['schema','operationId','archiveSha256','recipeSha256','toolSha256','result','nativeReceipt']);
        assert(receipt.schema==='bugu.sme.stem-check-receipt/v1'&&receipt.operationId===operationId&&hashString(receipt.archiveSha256)===evidence.intent.archiveSha256&&hashString(receipt.recipeSha256)===evidence.intent.recipeSha256&&hashString(receipt.toolSha256)===hashString(parsed(rows.get('owner.json')).stemCheckToolSha256),'invalid_stem_check_receipt','Stem preflight owner, tool or frozen input binding changed.');
        const checked=parseStemCheckResult(receipt.result,upload);
        if(Object.hasOwn(op,'stemCheck'))assert(JSON.stringify(parseStemCheckResult(op.stemCheck,upload))===JSON.stringify(checked),'invalid_stem_check_receipt','Operation and immutable stem preflight results differ.');
        else assert(op.status!=='succeeded','invalid_stem_check_receipt','Successful stem operation lost its preflight result.');
        const nativeReceipt=checked.status==='passed'?validateStemPreflightReceipt(receipt.nativeReceipt,upload):null;
        if(checked.status==='failed'){
          assert(JSON.stringify(rejectedStemCheck(receipt.nativeReceipt,upload))===JSON.stringify(checked),'invalid_stem_check_receipt','Rejected preflight lost its original native diagnostics.');
          assert(op.status!=='succeeded'&&!hasStemSession(rows,root,operationId)&&!capturedOutputPresent&&!publicationPresent&&!op.session&&!op.project&&!op.artifact&&!op.portableExport&&(op.sessionId===undefined||op.sessionId===null),'invalid_stem_check_receipt','Rejected stem preflight cannot authorize graph inputs, publication or registration.');
        }
        evidence.check={result:checked,nativeReceipt};
      }catch{assert(false,'invalid_stem_check_receipt','Stem preflight evidence is incomplete or inconsistent. Preserve the prior work directory.');}
    }
    result.set(operationId,evidence);
  }
  return result;
}
export async function loadCatalog(root:string):Promise<Catalog> {
  const {rows,fingerprint,stems,preparations,preparationIssues,authoredInitOutputs,stingerSidechainAttachOutputs,stingerCheckpointOutputs,replacementOutputs,attachmentOutputs}=await metadata(root);const owner=parsed(rows.get('owner.json'));
  assert(owner.recoverySchema===RESTART_SCHEMA,'unsupported_recovery_version','This work directory has no versioned restart state. Preserve it for manual inspection.');
  const instanceId=uuid(owner.instanceId);positive(owner.pid);
  const shutdown=rows.has('shutdown.json')?parsed(rows.get('shutdown.json')):null;
  const retired=shutdown?.schema===RESTART_SCHEMA&&shutdown.instanceId===instanceId&&shutdown.clean===true;
  if(!retired){try{process.kill(Number(owner.pid),0);throw new Error('live');}catch(e){assert((e as NodeJS.ErrnoException).code==='ESRCH','recovery_owner_active','The prior owner may still be running. Stop it before importing recovery.');}}
  const view:DiskRecovery={status:'available',candidates:[],issues:[...preparationIssues],fingerprint,preparations:[]};const candidates=new Map<string,DurableSession>();let unresolved=false;const latest=new Map<string,{revision:number;draftHash:string}>();const checkpointRegistrations=new Map<string,{sessionId:string;projectId:string;revision:number}>();
  if(rows.has('imported-recovery.json')){
    const retained=fields(parsed(rows.get('imported-recovery.json')),['schema','issues']);
    assert(retained.schema===RESTART_SCHEMA&&Array.isArray(retained.issues)&&retained.issues.length<=LIMITS.operations*4,'invalid_recovery_issues','Invalid retained issues.');
    for(const value of retained.issues){const issue=fields(value,['code'],['operationId']);assert(typeof issue.code==='string'&&/^[a-z_]{1,64}$/.test(issue.code),'invalid_recovery_issues','Invalid retained issue.');view.issues.push({code:issue.code,...(issue.operationId===undefined?{}:{operationId:uuid(issue.operationId)})});if(issue.code==='prior_authored_init_unregistered'||issue.code==='invalid_authored_init_publication'||issue.code==='prior_stinger_sidechain_attach_unregistered'||issue.code==='prior_stinger_checkpoint_unregistered'||issue.code==='invalid_stinger_sidechain_attach_publication'||issue.code==='invalid_stinger_checkpoint_publication'||issue.code==='prior_stinger_media_replace_unregistered'||issue.code==='invalid_stinger_media_replace_publication'||issue.code==='prior_stinger_attach_unregistered'||issue.code==='invalid_stinger_attach_publication'||issue.code==='prior_operation_unresolved'||issue.code==='prior_receipt_unconfirmed'||issue.code==='invalid_create_stage'||issue.code==='prior_media_update_unregistered'||issue.code==='invalid_media_update_publication'||issue.code==='prior_checkpoint_unregistered'||issue.code==='invalid_checkpoint_publication'||issue.code==='prior_import_unregistered'||issue.code==='invalid_stem_upload_intent'||issue.code==='invalid_stem_check_receipt'||issue.code==='prior_stem_creation_unregistered')unresolved=true;}
  }
  for(const [name,bytes] of rows)if(name.startsWith('operations/')&&name.endsWith('/operation.json')){
    const op=parsed(bytes);assert(uuid(op.id)===name.split('/')[1],'invalid_recovery_identity','Operation identity mismatch.');
    assert(['running','succeeded','failed','cancelled'].includes(String(op.status))&&['pending','persisted','failed'].includes(String(op.receiptStatus)),'invalid_recovery_operation','Invalid operation status.');
    if(op.kind==='restore-preparation'&&op.status==='succeeded')view.issues.push({code:'prior_preparation_restore_handle_only',operationId:String(op.id)});
    if(op.status==='running'||op.phase==='custody-unknown'){unresolved=true;view.issues.push({code:'prior_operation_unresolved',operationId:String(op.id)});}
    if(op.receiptStatus!=='persisted'){unresolved=true;view.issues.push({code:'prior_receipt_unconfirmed',operationId:String(op.id)});}
    if(op.session){const saved=record(op.session);const id=uuid(saved.id);const revision=positive(saved.revision);const draftHash=hashString(record(saved.draft).draft_sha256);const previous=latest.get(id);if(!previous||revision>previous.revision)latest.set(id,{revision,draftHash});else if(revision===previous.revision)assert(previous.draftHash===draftHash,'recovery_torn_state','Operation receipts disagree about a session revision.');}
    // publication.json is written before the operation envelope. A process may
    // die between those writes; neither receipt may hide the other's warning.
    const publications:Record<string,unknown>[]=[];
    if(op.publication)publications.push(record(op.publication));
    const marker=rows.get(name.replace('/operation.json','/publication.json'));
    if(marker){const p=parsed(marker);assert(uuid(p.receiptId)===op.id,'invalid_recovery_identity','Publication receipt identity mismatch.');publications.push(p);}
    // New graph creation has an independent immutable private publication.
    // Discover fixed filenames even when a crash left operation.json stale.
    const prefix=`operations/${op.id}/`,intentBytes=rows.get(prefix+CREATE_STAGE_INTENT),stageBytes=rows.get(prefix+CREATE_STAGE_RECEIPT);
    const ai=rows.get(prefix+'authored-init-intent.json'),ar=rows.get(prefix+'authored-init-receipt.json'),ag=rows.get(prefix+'authored-init-registration.json');
    if(op.kind==='authored-init'||ai||ar||ag||authoredInitOutputs.has(String(op.id))||publications.some(p=>p.purpose==='authored-init')){
      const fail='invalid_authored_init_publication';assert(op.kind==='authored-init',fail,'Authored init evidence belongs to its explicit operation.');
      if(op.status==='succeeded'){
        assert(ai&&ar&&ag&&publications.length>0&&record(op.publication).registered===true&&op.receiptStatus==='persisted',fail,'Successful init lacks publication evidence.');
        const intent=parsed(ai),receipt=parsed(ar),registration=parsed(ag),request=fields(intent.request,['requestId','instanceId','expectedProjectSha256','expectedPolicySha256','policyPath','name','acknowledgeNewHistory']);
        identity(request.requestId);displayName(request.name);hashString(intent.toolSha256);const policyPath=authoredPolicyPath(request.policyPath);
        assert(intent.schema==='bugu.sme.web-authored-init-intent/v1'&&intent.operationId===op.id&&intent.instanceId===instanceId&&request.instanceId===instanceId&&request.acknowledgeNewHistory===true,fail,'Init owner or acknowledgement changed.');
        assert(registration.schema==='bugu.sme.web-authored-init-registration/v1'&&registration.operationId===op.id&&registration.instanceId===instanceId&&registration.terminalReceiptSha256===sha256(bytes),fail,'Init terminal registration seal changed.');
        const input=path.join(root,prefix,'input-project'),output=path.join(root,prefix,'authored-project');
        assert((await scanTree(input,32*1024*1024)).hash===hashString(intent.capturedSeal)&&record(intent.source).seal===intent.capturedSeal,fail,'Captured raw input changed.');
        const sourceHash=sha256(await readBounded(path.join(input,'project.toml'),128*1024)),policyBytes=await readBounded(path.join(input,policyPath),16*1024);parseAuthoredScenePolicy(policyBytes.toString('utf8'));
        assert(sourceHash===request.expectedProjectSha256&&sha256(policyBytes)===request.expectedPolicySha256,fail,'Raw project or policy identity changed.');
        fields(receipt,['schema','original_modified','draft_saved','compile_validation','runtime_qualified','project_published','before_project_sha256','after_project_sha256','policy_sha256','plan_sha256','final_revision','generation']);
        assert(receipt.original_modified===false&&receipt.draft_saved===true&&receipt.schema==='bugu.sme.authored-scene-edit-project-result/v1'&&receipt.project_published===true&&receipt.compile_validation==='authored_scene_inner'&&receipt.runtime_qualified===false&&receipt.before_project_sha256===sourceHash&&receipt.after_project_sha256===sourceHash&&receipt.policy_sha256===request.expectedPolicySha256&&receipt.final_revision===1&&receipt.generation===0,fail,'Init native receipt changed.');hashString(receipt.plan_sha256);
        assert(isDeepStrictEqual(parsed(rows.get(prefix+'authored-init.stdout.log')),receipt),fail,'Raw init receipt changed.');if(marker)assert(isDeepStrictEqual(parsed(marker).receipt,receipt),fail,'Publication marker receipt changed.');
        for(const p of publications)assert(p.purpose==='authored-init'&&p.status==='observed'&&p.receiptId===op.id&&p.outputId===publications[0].outputId&&p.outputRelativePath===prefix+'authored-project'&&p.receiptRelativePath===prefix+'publication.json'&&p.beforeSha256===sourceHash&&p.afterSha256===sourceHash&&p.planSha256===receipt.plan_sha256,fail,'Init publication binding changed.');
        const next=record(op.session),draft=record(next.draft) as unknown as DraftV3;
        assert(draft.schema==='bugu.sme.web-draft/v3'&&supportsAuthoredTimingEdit(draft)&&draft.document_revision===1&&draft.generation===0&&!draft.dirty&&!draft.can_undo&&!draft.can_redo&&draft.base_project_sha256===sourceHash&&draft.policy_sha256===request.expectedPolicySha256&&next.revision===1&&next.actionCount===0&&next.artifact===null&&next.id===op.sessionId&&next.projectId===record(op.project).id&&record(op.project).location===prefix+'authored-project'&&next.projectLocation===prefix+'authored-project'&&record(op.project).derived===true,fail,'Init registered snapshot changed.');
        assert(receipt.plan_sha256===sha256(JSON.stringify(initialV3Plan(sourceHash,hashString(request.expectedPolicySha256),sha256(await readBounded(path.join(output,'source-provenance-v3.json'),256*1024)),1))),fail,'Native init empty plan binding changed.');
        assert(sha256(await readBounded(path.join(output,'project.toml'),128*1024))===sourceHash&&(await readBounded(path.join(output,'author-spec.json'),16*1024)).equals(policyBytes),fail,'Published project identity changed.');
        async function retained(folder:string,dir=''):Promise<string[]>{const out:string[]=[];for(const n of (await fs.readdir(path.join(folder,dir))).sort()){const rel=path.posix.join(dir,n);if(['author-spec.json','source-provenance-v3.json','.sme-v3-history'].includes(rel))continue;const st=await fs.lstat(path.join(folder,rel));assert(!st.isSymbolicLink(),fail,'Retained file became a symlink.');if(st.isDirectory())out.push(rel+'/',...await retained(folder,rel));else{assert(st.isFile(),fail,'Retained file changed type.');out.push(rel+':'+sha256(await readBounded(path.join(folder,rel),32*1024*1024)));}}return out;}
        assert(isDeepStrictEqual(await retained(input),await retained(output)),fail,'Published retained data changed.');
        checkpointRegistrations.set(output,{sessionId:uuid(next.id),projectId:identity(record(op.project).id),revision:1});
      }else{unresolved=true;view.issues.push({code:'prior_authored_init_unregistered',operationId:String(op.id)});}
    }
    const references=publications.filter(p=>p.staging!==undefined);
    const stem=stems.get(String(op.id));
    const createdGraph=op.kind==='create'&&op.session&&record(record(op.session).draft).schema==='bugu.sme.web-draft/v3';
    if(references.length||intentBytes||stageBytes||createdGraph){
      try{
        assert(op.kind==='create','invalid_create_stage','Stage evidence belongs only to create operations.');
        const stages=references.map(p=>parseCreateStagePublication(p.staging,String(op.id)));
        const stage=stages[0]||createStagePublication(String(op.id),uuid(parsed(intentBytes||stageBytes).outputId));
        for(const p of publications){
          assert(p.outputId===publications[0].outputId,'invalid_create_stage','Final creation publication identity changed between receipts.');
          assert(p.purpose==='create'&&p.outputRelativePath===prefix+'created-project'&&p.receiptRelativePath===prefix+'publication.json'&&uuid(p.outputId)!==stage.outputId,'invalid_create_stage','Final and stage publication identities must remain distinct.');
        }
        for(const ref of stages)assert(ref.outputId===stage.outputId,'invalid_create_stage','Stage identity changed between publication receipts.');
        if(intentBytes)parseCreateStageRecord(parsed(intentBytes),String(op.id),stage,true);
        const observed=stageBytes?parseCreateStageRecord(parsed(stageBytes),String(op.id),stage,false):null;
        assert(!stageBytes||intentBytes,'invalid_create_stage','Observed stage lost its prior intent.');
        assert(!stages.some(s=>s.status==='observed')||observed?.status==='observed','invalid_create_stage','Observed stage receipt is missing or inconsistent.');
        if(op.status==='succeeded'){
          assert(op.publication&&marker&&intentBytes&&observed?.status==='observed'&&references.length===publications.length&&stages.every(s=>s.status==='observed')&&publications.every(p=>p.status==='observed'),'invalid_create_stage','Successful creation lost its complete staged publication evidence.');
          const receipt=record(observed.receipt),source=nativeReceiptHash(receipt.project_sha256);
          validateRecipeStageReceipt(receipt,{recipe:nativeReceiptHash(receipt.recipe_sha256),project:source,spec:nativeReceiptHash(receipt.spec_sha256),script:nativeReceiptHash(receipt.script_sha256),...(stem?.bpm===undefined?{}:{bpm:stem.bpm}),...(stem?.fixedMeter?{fixedMeter:true}:{})});
          for(const p of publications)assert(hashString(p.beforeSha256)===source&&hashString(p.afterSha256)===source,'invalid_create_stage','Successful graph creation no longer binds the retained native recipe source.');
          const finalReceipt=record(parsed(marker).receipt),draft=record(record(op.session).draft);
          assert(draft.schema==='bugu.sme.web-draft/v3'&&draft.base_project_sha256===source&&draft.draft_sha256===source,'invalid_create_stage','Creation session no longer binds the retained native source.');
          validateGraphInitReceipt(finalReceipt,source,hashString(draft.policy_sha256),hashString(draft.authority_sha256));
          for(const p of publications)assert(hashString(p.planSha256)===nativeReceiptHash(finalReceipt.plan_sha256),'invalid_create_stage','Final creation plan summary differs from its complete native receipt.');
        }else{
          view.issues.push({code:observed?.status==='observed'?'prior_create_stage_retained':'prior_create_stage_unknown',operationId:String(op.id)});
        }
      }catch{assert(false,'invalid_create_stage','Graph creation stage evidence is incomplete or inconsistent. Preserve the prior work directory.');}
    }
    if(stem){
      assert(publications.every(p=>p.receiptId===op.id),'invalid_stem_upload_intent','Stem publication receipt belongs to another operation.');
      // A failed/uncertain publication cannot become a recovered session, even
      // if an older durable snapshot happened to survive registration cleanup.
      if(op.status!=='succeeded'&&(publications.length||intentBytes||stageBytes||stem.outputPresent)){unresolved=true;view.issues.push({code:'prior_stem_creation_unregistered',operationId:String(op.id)});}
      try{
        if(stageBytes){
          const observed=parsed(stageBytes);
          if(observed.status==='observed'){
            const receipt=record(observed.receipt);
            validateRecipeStageReceipt(receipt,{recipe:stem.intent.recipeSha256,project:nativeReceiptHash(receipt.project_sha256),spec:nativeReceiptHash(receipt.spec_sha256),script:nativeReceiptHash(receipt.script_sha256),...(stem?.bpm===undefined?{}:{bpm:stem.bpm}),...(stem?.fixedMeter?{fixedMeter:true}:{})});
            assert(receipt.source_bytes===stem.sourceBytes,'invalid_stem_upload_intent','Native stage source bytes differ from the frozen upload.');
            if(stem.check){
              const checked=stem.check.nativeReceipt;
              assert(checked&&stem.check.result.status==='passed','invalid_stem_check_receipt','Published stem creation lacks a passed native preflight.');
              for(const key of ['recipe','project','spec','script'])assert(nativeReceiptHash(receipt[`${key}_sha256`])===checked[`${key}_sha256`],'invalid_stem_check_receipt','Native creation differs from its frozen preflight.');
            }
          }
        }
        if(op.status==='succeeded'&&op.kind==='create'){
          const session=record(op.session),draft=record(session.draft);
          assert(stageBytes&&intentBytes&&publications.length&&op.publication&&record(op.publication).registered===true&&session.artifact===null,'invalid_stem_upload_intent','Successful stem creation lost complete registered publication evidence.');
          assert(stem.fixedMeter?isFixedMeter(draft.fixed_meter)&&draft.constant_tempo===undefined: draft.fixed_meter===undefined&&(stem.bpm===undefined?draft.constant_tempo===undefined:isConstantTempo(draft.constant_tempo)&&draft.constant_tempo.bpm===stem.bpm),'invalid_stem_upload_intent','Created immutable timing differs from captured upload.');
          assert(draft.policy_sha256===stem.policySha256,'invalid_stem_upload_intent','Created graph policy differs from the uploaded profile.');
        }
      }catch{assert(false,'invalid_stem_upload_intent','Native stem creation no longer binds its complete upload provenance. Preserve the prior work directory.');}
    }
    const importIntent=rows.get(prefix+'import-intent.json'),importReceipt=rows.get(prefix+'import-receipt.json');
    if(op.kind==='import'||importIntent||importReceipt||publications.some(p=>p.purpose==='import')){
      if(op.status!=='succeeded'&&publications.length){unresolved=true;view.issues.push({code:'prior_import_unregistered',operationId:String(op.id)});}
      try{
        assert(op.kind==='import','invalid_import_publication','Import evidence belongs only to import operations.');
        const rawIntent=importIntent?parsed(importIntent):null;const explicitStinger=rawIntent?.schema==='bugu.sme.constant-tempo-stinger-portable-import/v1';
        const intent=rawIntent?fields(rawIntent,['schema','operationId','requestId','name','archiveSha256','archiveBytes','instanceId','manifestSha256','project',...(explicitStinger?['constantTempo','stingerOverlay','authorCapability','tools']:[])],explicitStinger?['arrangementCapability']:[]):null;
        if(intent){assert(intent.schema===(explicitStinger?'bugu.sme.constant-tempo-stinger-portable-import/v1':'bugu.sme.portable-import/v1')&&intent.operationId===op.id&&intent.instanceId===instanceId,'invalid_import_publication','Import owner identity changed.');identity(intent.requestId);displayName(intent.name);hashString(intent.archiveSha256);hashString(intent.manifestSha256);assert(positive(intent.archiveBytes)<=32*1024*1024,'invalid_import_publication','Invalid import byte bound.');}
        if(intent&&explicitStinger){assert(supportsConstantTempoStingerPortable({schema:'bugu.sme.web-draft/v3',constant_tempo:intent.constantTempo,stinger_overlay:intent.stingerOverlay,constant_tempo_stinger_edit:intent.authorCapability,...(intent.arrangementCapability!==undefined?{constant_tempo_stinger_arrangement:intent.arrangementCapability}:{})}),'invalid_import_publication','Versioned import intent profile is invalid.');const pins=fields(intent.tools,[...CONSTANT_TEMPO_STINGER_TOOL_ROLES]);for(const role of CONSTANT_TEMPO_STINGER_TOOL_ROLES)hashString(fields(pins[role],['sha256']).sha256);}
        const observed=importReceipt?fields(parsed(importReceipt),['schema','operationId','archiveSha256','archiveBytes','project_sha256','policy_sha256','authority_sha256','treeSha256']):null;
        if(observed){assert(intent&&observed.schema===intent.schema&&observed.operationId===op.id&&observed.archiveSha256===intent.archiveSha256&&observed.archiveBytes===intent.archiveBytes,'invalid_import_publication','Import receipt lost its binding.');const project=record(intent.project);for(const [a,b] of [['project_sha256','sourceSha256'],['policy_sha256','policySha256'],['authority_sha256','authoritySha256'],['treeSha256','treeSha256']])assert(hashString(observed[a])===hashString(project[b]),'invalid_import_publication','Import source binding changed.');}
        for(const p of publications){assert(p.purpose==='import'&&p.outputId===publications[0].outputId&&p.receiptId===op.id&&p.outputRelativePath===prefix+'imported-project'&&p.receiptRelativePath===prefix+'publication.json','invalid_import_publication','Import publication path or identity changed.');if(p.status==='observed')assert(observed&&p.afterSha256===observed.project_sha256,'invalid_import_publication','Observed import lost its complete receipt.');}
        if(marker&&parsed(marker).status==='observed')assert(observed&&JSON.stringify(record(parsed(marker).receipt))===JSON.stringify(observed),'invalid_import_publication','Publication and immutable import receipts disagree.');
        if(op.status==='succeeded'){assert(intent&&observed&&op.publication&&marker&&publications.every(p=>p.status==='observed')&&record(op.publication).registered===true,'invalid_import_publication','Successful import lacks complete publication evidence.');const draft=record(record(op.session).draft),project=record(intent.project);if(explicitStinger){assert(supportsConstantTempoStingerPortable(draft)&&isDeepStrictEqual(draft.constant_tempo,intent.constantTempo)&&isDeepStrictEqual(draft.stinger_overlay,intent.stingerOverlay)&&isDeepStrictEqual(draft.constant_tempo_stinger_edit,intent.authorCapability)&&isDeepStrictEqual(draft.constant_tempo_stinger_arrangement,intent.arrangementCapability),'invalid_import_publication','Versioned imported profile binding changed.');const tools=fields(intent.tools,[...CONSTANT_TEMPO_STINGER_TOOL_ROLES]);for(const role of CONSTANT_TEMPO_STINGER_TOOL_ROLES)hashString(fields(tools[role],['sha256']).sha256);}else assert(!draft.stinger_overlay&&!draft.constant_tempo_stinger_edit,'invalid_import_publication','Legacy import cannot publish Stinger.');assert(draft.saved_revision===project.savedRevision&&draft.document_revision===project.documentRevision&&draft.generation===project.generation,'invalid_import_publication','Imported session revision or generation changed.');assert(draft.schema==='bugu.sme.web-draft/v3'&&draft.draft_sha256===observed.project_sha256&&draft.policy_sha256===observed.policy_sha256&&draft.authority_sha256===observed.authority_sha256&&record(op.session).artifact===null,'invalid_import_publication','Import session differs from its publication.');const raw=record(parsed(marker).receipt);assert(JSON.stringify(raw)===JSON.stringify(observed),'invalid_import_publication','Publication and immutable import receipts disagree.');}
      }catch{assert(false,'invalid_import_publication','Portable import publication evidence is incomplete or inconsistent. Preserve the prior work directory.');}
    }
    const checkpointIntent=rows.get(prefix+'checkpoint-intent.json'),checkpointReceipt=rows.get(prefix+'checkpoint-receipt.json'),checkpointPlan=rows.get(prefix+'checkpoint-plan.json');
    if(op.kind==='checkpoint'||checkpointIntent||checkpointReceipt||checkpointPlan||publications.some(p=>p.purpose==='checkpoint')){
      assert(op.kind==='checkpoint','invalid_checkpoint_publication','Checkpoint evidence belongs only to checkpoint operations.');
      if(op.status!=='succeeded'&&(publications.length||checkpointIntent||checkpointReceipt||checkpointPlan)){unresolved=true;view.issues.push({code:'prior_checkpoint_unregistered',operationId:String(op.id)});}
      const intent=checkpointIntent?parsed(checkpointIntent):null;
      if(intent){
        assert(intent.schema==='bugu.sme.web-checkpoint-intent/v1'&&intent.operationId===op.id&&intent.instanceId===instanceId&&checkpointPlan,'invalid_checkpoint_publication','Checkpoint owner or frozen plan was lost.');
        const request=fields(intent.request,['requestId','name','expectedRevision','expectedDraftSha256','expectedPlanSha256','acknowledged']),prior=record(intent.session),draft=record(intent.draft) as unknown as DraftV3,plan=parseV3Plan(intent.plan);
        identity(request.requestId);displayName(request.name);
        assert(request.acknowledged===true&&request.expectedRevision===prior.revision&&request.expectedDraftSha256===draft.draft_sha256&&request.expectedPlanSha256===draft.plan_sha256&&draft.schema==='bugu.sme.web-draft/v3'&&!draft.fixed_sidechain&&!draft.stinger_overlay&&isDeepStrictEqual(prior.draft,draft)&&prior.id===op.sessionId,'invalid_checkpoint_publication','Checkpoint acknowledgement or snapshot changed.');
        const text=checkpointPlan!.toString('utf8');assert(text===JSON.stringify(intent.plan)+'\n'&&isDeepStrictEqual(JSON.parse(text),plan)&&sha256(text)===intent.planSha256&&sha256(text)===request.expectedPlanSha256,'invalid_checkpoint_publication','Checkpoint complete plan changed.');
        const input=path.join(root,prefix,'input-project');assert(hashString(record(intent.originalProject).seal)===intent.capturedSeal&&prior.projectId===record(intent.originalProject).id&&sha256(await readBounded(path.join(input,'project.toml'),64*1024))===plan.expected_project_sha256&&sha256(await readBounded(path.join(input,'author-spec.json'),16*1024))===plan.expected_policy_sha256&&sha256(await readBounded(path.join(input,'source-provenance-v3.json'),256*1024))===plan.expected_provenance_sha256,'invalid_checkpoint_publication','Captured checkpoint authority changed.');assert((await scanTree(input,32*1024*1024)).hash===intent.capturedSeal,'invalid_checkpoint_publication','Captured checkpoint input changed.');
        const journal=await readBounded(path.join(input,'.sme-v3-history/journal.json'),1024*1024);assert(sha256(journal)===intent.beforeJournalSha256&&checkpointHistoryActions(journal)===intent.sourceHistoryActions,'invalid_checkpoint_publication','Checkpoint journal evidence changed.');
        const observed=checkpointReceipt?parsed(checkpointReceipt):marker&&parsed(marker).status==='observed'?record(parsed(marker).receipt):null;
        if(observed)validateCheckpointReceipt(observed,draft,plan,text,hashString(intent.beforeJournalSha256),Number(intent.sourceHistoryActions));
        for(const p of publications){assert(p.purpose==='checkpoint'&&p.outputId===publications[0].outputId&&p.receiptId===op.id&&p.outputRelativePath===prefix+'checkpoint-project'&&p.receiptRelativePath===prefix+'publication.json','invalid_checkpoint_publication','Checkpoint publication identity or path changed.');if(p.status==='observed')assert(observed&&p.beforeSha256===observed.before_project_sha256&&p.afterSha256===observed.after_project_sha256&&p.planSha256===observed.plan_sha256,'invalid_checkpoint_publication','Checkpoint publication summary changed.');}
        if(marker&&parsed(marker).status==='observed')assert(observed&&isDeepStrictEqual(parsed(marker).receipt,observed),'invalid_checkpoint_publication','Checkpoint receipts disagree.');
        if(op.status==='succeeded'){
          assert(observed&&checkpointReceipt&&marker&&op.publication&&publications.every(p=>p.status==='observed')&&record(op.publication).registered===true,'invalid_checkpoint_publication','Successful checkpoint lost complete publication evidence.');
          const next=record(op.session);assert(record(op.project).location===prefix+'checkpoint-project'&&record(op.project).derived===true&&next.projectLocation===prefix+'checkpoint-project','invalid_checkpoint_publication','Checkpoint registered at an unrelated location.');checkpointRegistrations.set(path.join(root,prefix,'checkpoint-project'),{sessionId:uuid(next.id),projectId:identity(record(op.project).id),revision:positive(next.revision)});assert(next.id===prior.id&&next.revision===Number(prior.revision)+1&&next.actionCount===0&&next.artifact===null&&next.projectId===record(op.project).id,'invalid_checkpoint_publication','Checkpoint replacement session changed.');validateCheckpointReopened(record(next.draft) as unknown as DraftV3,draft,observed!);
          const output=path.join(root,prefix,'checkpoint-project');assert(sha256(await readBounded(path.join(output,'project.toml'),64*1024))===observed!.after_project_sha256&&sha256(await readBounded(path.join(output,'author-spec.json'),16*1024))===observed!.after_policy_sha256&&sha256(await readBounded(path.join(output,'source-provenance-v3.json'),256*1024))===observed!.after_provenance_sha256&&sha256(await readBounded(path.join(output,'.sme-v3-history/journal.json'),1024*1024))===observed!.after_journal_sha256,'invalid_checkpoint_publication','Checkpoint output does not match native receipt.');
        }
      }else assert(op.status!=='succeeded'&&!publications.length&&!checkpointReceipt,'invalid_checkpoint_publication','Checkpoint publication lost its acknowledged intent.');
    }
    const attachIntent=rows.get(prefix+'stinger-attach-intent.json'),attachReceipt=rows.get(prefix+'stinger-attach-receipt.json'),attachPlan=rows.get(prefix+'stinger-attach-plan.json'),attachCheck=rows.get(prefix+'stinger-attach-check.json'),attachRequest=rows.get(prefix+'stinger-attach-request.json'),attachRegistration=rows.get(prefix+'stinger-attach-registration.json'),attachRejection=rows.get(prefix+'stinger-attach-rejection.json');let confirmedAttachRejection=false;
    if(op.kind==='stinger-attach'||attachIntent||attachReceipt||attachPlan||attachCheck||attachRequest||attachRegistration||attachRejection||attachmentOutputs.has(String(op.id))||publications.some(p=>p.purpose==='stinger-attach')){
      const fail='invalid_stinger_attach_publication';
      assert(op.kind==='stinger-attach',fail,'Stinger attachment evidence belongs only to its explicit operation.');
      const intent=attachIntent?parsed(attachIntent):null;
      if(intent){
        assert(intent.schema==='bugu.sme.web-stinger-attach-intent/v1'&&intent.operationId===op.id&&intent.instanceId===instanceId&&attachPlan&&attachRequest,fail,'Stinger attachment lost its owner or frozen inputs.');
        hashString(intent.nativeToolSha256);
        const request=parseAttachManifest(intent.request);
        const prior=record(intent.session),draft=record(intent.draft) as unknown as DraftV3,plan=parseV3Plan(intent.plan);
        identity(request.requestId);displayName(request.name);
        assert(request.schema==='bugu.sme.constant-tempo-stinger-attach-upload/v1'&&request.instanceId===instanceId&&request.license==='user-declared'&&typeof request.filename==='string'&&request.filename.length>0&&request.filename.length<=255,fail,'Stinger upload provenance changed.');
        assert(request.acknowledged===true&&request.expectedRevision===prior.revision&&request.expectedDraftSha256===draft.draft_sha256&&request.expectedPlanSha256===draft.plan_sha256&&draft.schema==='bugu.sme.web-draft/v3'&&draft.constant_tempo&&!draft.cue_timing&&!draft.fixed_sidechain&&!draft.stinger_overlay&&!draft.dirty&&!draft.source_dirty&&!draft.history_dirty&&plan.actions.length===0&&isDeepStrictEqual(prior.draft,draft)&&prior.id===op.sessionId,fail,'Stinger acknowledged clean source snapshot changed.');
        const text=attachPlan!.toString('utf8');assert(text===JSON.stringify(intent.plan)+'\n'&&isDeepStrictEqual(JSON.parse(text),plan)&&sha256(text)===intent.planSha256&&sha256(text)===request.expectedPlanSha256,fail,'Stinger complete plan changed.');
        const input=path.join(root,prefix,'input-project');assert(hashString(record(intent.originalProject).seal)===intent.capturedSeal&&prior.projectId===record(intent.originalProject).id&&sha256(await readBounded(path.join(input,'project.toml'),128*1024))===plan.expected_project_sha256&&sha256(await readBounded(path.join(input,'author-spec.json'),16*1024))===plan.expected_policy_sha256&&sha256(await readBounded(path.join(input,'source-provenance-v3.json'),256*1024))===plan.expected_provenance_sha256,fail,'Captured Stinger authority changed.');
        assert((await scanTree(input,32*1024*1024)).hash===intent.capturedSeal,fail,'Captured Stinger source changed.');
        const journal=await readBounded(path.join(input,'.sme-v3-history/journal.json'),1024*1024);assert(sha256(journal)===intent.beforeJournalSha256&&checkpointHistoryActions(journal)===intent.sourceHistoryActions,fail,'Stinger source history changed.');
        const wav=await readBounded(path.join(root,prefix,'stinger-attach-input.wav'),96044),native=parsed(attachRequest),nativeText=attachRequest!.toString('utf8');
        assert(nativeText===JSON.stringify(native)+'\n'&&wav.length===request.inputBytes&&sha256(wav)===request.inputSha256&&intent.inputSha256===request.inputSha256,fail,'Stinger input bytes or request changed.');
        await readStingerAttachBody((async function*(){yield wav;})(),request);
        const expected=nativeAttachRequest(request,draft);
        assert(isDeepStrictEqual(native,expected)&&expected.expected_project_sha256===plan.expected_project_sha256&&expected.expected_policy_sha256===plan.expected_policy_sha256&&expected.expected_provenance_sha256===plan.expected_provenance_sha256,fail,'Stinger native request differs from acknowledged input.');
        const observed=attachReceipt?parsed(attachReceipt):marker&&parsed(marker).status==='observed'?record(parsed(marker).receipt):null,checked=attachCheck?parsed(attachCheck):null;
        if(attachRejection){
          const rejection=fields(parsed(attachRejection),['schema','operationId','instanceId','toolSha256','requestSha256','planSha256','inputSha256','capturedSeal','exitCode','signal','stdoutSha256','stderrSha256']);
          assert(rejection.schema==='bugu.sme.web-stinger-attach-rejection/v1'&&rejection.operationId===op.id&&rejection.instanceId===instanceId&&rejection.toolSha256===intent.nativeToolSha256&&rejection.requestSha256===sha256(nativeText)&&rejection.planSha256===sha256(text)&&rejection.inputSha256===sha256(wav)&&rejection.capturedSeal===intent.capturedSeal&&rejection.exitCode===1&&rejection.signal===null,fail,'Stinger rejection lost its input or execution binding.');
          const stdout=await readBounded(path.join(root,prefix,'stinger-attach-check.stdout.log'),LIMITS.logBytes),stderr=await readBounded(path.join(root,prefix,'stinger-attach-check.stderr.log'),LIMITS.logBytes);
          assert(stdout.length===0&&sha256(stdout)===rejection.stdoutSha256&&sha256(stderr)===rejection.stderrSha256&&/^constant-tempo-stinger-attach-v1\.[A-Za-z0-9_]+: stage=[a-z_]+, compiler_stage=[a-z_]+, published=false, allocator_leak=false$/.test(stderr.toString('utf8').split('\n')[0]),fail,'Stinger rejection has no clean nonpublishing native closure.');
          assert(!checked&&!observed&&!attachCheck&&!attachReceipt&&!attachRegistration&&!marker&&!publications.length&&!attachmentOutputs.has(String(op.id))&&!op.project&&op.status==='failed'&&op.phase==='failed'&&op.receiptStatus==='persisted'&&op.cancelRequested===false&&op.cancellable===false&&typeof op.finishedAt==='string'&&Number.isFinite(Date.parse(op.finishedAt)),fail,'Rejected Stinger check cannot authorize publication or registration.');
          const retained=record(op.session);assert(retained.id===prior.id&&retained.projectId===prior.projectId&&retained.revision===prior.revision&&retained.actionCount===prior.actionCount&&isDeepStrictEqual(retained.draft,draft)&&isDeepStrictEqual(retained.artifact,prior.artifact),fail,'Rejected Stinger check changed the original session.');
          const allowed=['operation.json','quarantine.json','input-project','stinger-attach-input.wav','stinger-attach-request.json','stinger-attach-plan.json','stinger-attach-intent.json','stinger-attach-check.stdout.log','stinger-attach-check.stderr.log','stinger-attach-rejection.json'];
          assert((await fs.readdir(path.join(root,prefix))).every(name=>allowed.includes(name)),fail,'Rejected Stinger check contains unexpected outputs.');
          confirmedAttachRejection=true;
        }
        if(checked){validateStingerAttachReceipt(checked,draft,plan,text,hashString(intent.beforeJournalSha256),Number(intent.sourceHistoryActions),expected,wav,false);assert(isDeepStrictEqual(parsed(await readBounded(path.join(root,prefix,'stinger-attach-check.stdout.log'),LIMITS.logBytes)),checked),fail,'Stinger raw check receipt changed.');}
        if(observed){
          validateStingerAttachReceipt(observed,draft,plan,text,hashString(intent.beforeJournalSha256),Number(intent.sourceHistoryActions),expected,wav,true);
          assert(checked,fail,'Stinger publication lost its successful nonpublishing check.');
          const normalized=structuredClone(checked);normalized.schema=observed.schema;record(normalized.lineage).history_reset=true;record(normalized.lineage).project_published=true;
          assert(isDeepStrictEqual(normalized,observed),fail,'Stinger check and publication differ.');
        }
        const lineage=observed?record(observed.lineage):null;
        for(const p of publications){assert(p.purpose==='stinger-attach'&&p.outputId===publications[0].outputId&&p.receiptId===op.id&&p.outputRelativePath===prefix+'stinger-attach-project'&&p.receiptRelativePath===prefix+'publication.json',fail,'Stinger publication identity or path changed.');if(p.status==='observed')assert(lineage&&p.beforeSha256===lineage.before_project_sha256&&p.afterSha256===lineage.after_project_sha256&&p.planSha256===lineage.plan_sha256,fail,'Stinger publication summary changed.');}
        if(marker&&parsed(marker).status==='observed')assert(observed&&isDeepStrictEqual(parsed(marker).receipt,observed),fail,'Stinger immutable receipts disagree.');
        if(op.status==='succeeded'){
          const registration=fields(parsed(attachRegistration),['schema','operationId','instanceId','terminalReceiptSha256']);
          assert(registration.schema==='bugu.sme.web-stinger-attach-registration/v1'&&registration.operationId===op.id&&registration.instanceId===instanceId&&registration.terminalReceiptSha256===sha256(bytes),fail,'Stinger terminal registration seal is missing or invalid.');
          assert(observed&&attachReceipt&&checked&&marker&&op.publication&&publications.every(p=>p.status==='observed')&&record(op.publication).registered===true&&op.receiptStatus==='persisted'&&op.phase==='complete'&&op.cancellable===false&&op.cancelRequested===false,fail,'Successful Stinger attachment lost durable closure.');
          const next=record(op.session),location=prefix+'stinger-attach-project';
          assert(record(op.project).location===location&&record(op.project).derived===true&&next.projectLocation===location,fail,'Stinger copy registered at an unrelated location.');
          checkpointRegistrations.set(path.join(root,location),{sessionId:uuid(next.id),projectId:identity(record(op.project).id),revision:positive(next.revision)});
          assert(next.id===prior.id&&next.revision===Number(prior.revision)+1&&next.actionCount===0&&next.artifact===null&&next.projectId===record(op.project).id,fail,'Stinger replacement session changed.');
          validateStingerAttachReopened(record(next.draft) as unknown as DraftV3,draft,observed!);
          const output=path.join(root,location);validateAttachedSource(await readBounded(path.join(input,'project.toml'),128*1024),await readBounded(path.join(output,'project.toml'),128*1024),record(record(next.draft).stinger_overlay).definition as string);for(const [file,key] of [['project.toml','after_project_sha256'],['author-spec.json','after_policy_sha256'],['source-provenance-v3.json','after_provenance_sha256'],['.sme-v3-history/journal.json','after_journal_sha256']])assert(sha256(await readBounded(path.join(output,file),1024*1024))===lineage![key],fail,'Stinger output differs from native receipt.');
          assert(sha256(await readBounded(path.join(output,'audio/stinger-attached-v1.wav'),96044))===request.inputSha256,fail,'Stinger output audio changed.');
          async function retained(folder:string,dir=''):Promise<string[]>{const result:string[]=[];for(const name of (await fs.readdir(path.join(folder,dir))).sort()){const rel=path.posix.join(dir,name);if(rel==='.sme-v3-history'||rel==='project.toml'||rel==='source-provenance-v3.json'||rel==='audio/stinger-attached-v1.wav')continue;const stat=await fs.lstat(path.join(folder,rel));assert(!stat.isSymbolicLink(),fail,'Retained Stinger data became a symlink.');if(stat.isDirectory()){const children=await retained(folder,rel);if(rel!=='audio'||children.length)result.push(rel+'/',...children);}else{assert(stat.isFile(),fail,'Retained Stinger data changed type.');result.push(rel+':'+sha256(await readBounded(path.join(folder,rel),32*1024*1024)));}}return result;}
          assert(isDeepStrictEqual(await retained(input),await retained(output)),fail,'Stinger copy changed pre-existing retained files.');
        }
      }else assert(op.status!=='succeeded'&&!publications.length&&!attachReceipt&&!attachPlan&&!attachCheck&&!attachRequest&&!attachRegistration&&!attachRejection&&!attachmentOutputs.has(String(op.id)),fail,'Stinger publication lost its acknowledged intent.');
      if(op.status!=='succeeded'&&!confirmedAttachRejection){unresolved=true;view.issues.push({code:'prior_stinger_attach_unregistered',operationId:String(op.id)});}
    }
    {
    const attachIntent=rows.get(prefix+'stinger-media-replace-intent.json'),attachReceipt=rows.get(prefix+'stinger-media-replace-receipt.json'),attachPlan=rows.get(prefix+'stinger-media-replace-plan.json'),attachCheck=rows.get(prefix+'stinger-media-replace-check.json'),attachRequest=rows.get(prefix+'stinger-media-replace-request.json'),attachRegistration=rows.get(prefix+'stinger-media-replace-registration.json'),attachRejection=rows.get(prefix+'stinger-media-replace-rejection.json');let confirmedAttachRejection=false;
    if(op.kind==='stinger-media-replace'||attachIntent||attachReceipt||attachPlan||attachCheck||attachRequest||attachRegistration||attachRejection||replacementOutputs.has(String(op.id))||publications.some(p=>p.purpose==='stinger-media-replace')){
      const fail='invalid_stinger_media_replace_publication';
      assert(op.kind==='stinger-media-replace',fail,'Stinger attachment evidence belongs only to its explicit operation.');
      const intent=attachIntent?parsed(attachIntent):null;
      if(intent){
        assert(intent.schema==='bugu.sme.web-stinger-media-replace-intent/v1'&&intent.operationId===op.id&&intent.instanceId===instanceId&&attachPlan&&attachRequest,fail,'Stinger attachment lost its owner or frozen inputs.');
        hashString(intent.nativeToolSha256);
        const request=parseReplaceManifest(intent.request);
        const prior=record(intent.session),draft=record(intent.draft) as unknown as DraftV3,plan=parseV3Plan(intent.plan);
        identity(request.requestId);displayName(request.name);
        assert(request.schema==='bugu.sme.constant-tempo-stinger-media-replace-upload/v1'&&request.instanceId===instanceId&&request.license==='user-declared'&&typeof request.filename==='string'&&request.filename.length>0&&request.filename.length<=255,fail,'Stinger upload provenance changed.');
        assert(request.acknowledged===true&&request.expectedRevision===prior.revision&&request.expectedDraftSha256===draft.draft_sha256&&request.expectedPlanSha256===draft.plan_sha256&&draft.schema==='bugu.sme.web-draft/v3'&&draft.constant_tempo&&!draft.cue_timing&&!draft.fixed_sidechain&&draft.stinger_overlay&&!draft.dirty&&!draft.source_dirty&&!draft.history_dirty&&plan.actions.length===0&&isDeepStrictEqual(prior.draft,draft)&&prior.id===op.sessionId,fail,'Stinger acknowledged clean source snapshot changed.');
        assertReplaceSource(prior as unknown as import('./contracts.ts').SessionSnapshot,request,plan);
        const text=attachPlan!.toString('utf8');assert(text===JSON.stringify(intent.plan)+'\n'&&isDeepStrictEqual(JSON.parse(text),plan)&&sha256(text)===intent.planSha256&&sha256(text)===request.expectedPlanSha256,fail,'Stinger complete plan changed.');
        const input=path.join(root,prefix,'input-project');assert(hashString(record(intent.originalProject).seal)===intent.capturedSeal&&prior.projectId===record(intent.originalProject).id&&sha256(await readBounded(path.join(input,'project.toml'),128*1024))===plan.expected_project_sha256&&sha256(await readBounded(path.join(input,'author-spec.json'),16*1024))===plan.expected_policy_sha256&&sha256(await readBounded(path.join(input,'source-provenance-v3.json'),256*1024))===plan.expected_provenance_sha256,fail,'Captured Stinger authority changed.');
        assert((await scanTree(input,32*1024*1024)).hash===intent.capturedSeal,fail,'Captured Stinger source changed.');
        const journal=await readBounded(path.join(input,'.sme-v3-history/journal.json'),1024*1024);assert(sha256(journal)===intent.beforeJournalSha256&&checkpointHistoryActions(journal)===intent.sourceHistoryActions,fail,'Stinger source history changed.');
        const wav=await readBounded(path.join(root,prefix,'stinger-media-replace-input.wav'),96044),native=parsed(attachRequest),nativeText=attachRequest!.toString('utf8');
        assert(nativeText===JSON.stringify(native)+'\n'&&wav.length===request.inputBytes&&sha256(wav)===request.inputSha256&&intent.inputSha256===request.inputSha256,fail,'Stinger input bytes or request changed.');
        await readStingerMediaReplaceBody((async function*(){yield wav;})(),request);
        const expected=nativeReplaceRequest(request,draft);
        assert(isDeepStrictEqual(native,expected)&&expected.expected_project_sha256===plan.expected_project_sha256&&expected.expected_policy_sha256===plan.expected_policy_sha256&&expected.expected_provenance_sha256===plan.expected_provenance_sha256,fail,'Stinger native request differs from acknowledged input.');
        const observed=attachReceipt?parsed(attachReceipt):marker&&parsed(marker).status==='observed'?record(parsed(marker).receipt):null,checked=attachCheck?parsed(attachCheck):null;
        if(attachRejection){
          const rejection=fields(parsed(attachRejection),['schema','operationId','instanceId','toolSha256','requestSha256','planSha256','inputSha256','capturedSeal','exitCode','signal','stdoutSha256','stderrSha256']);
          assert(rejection.schema==='bugu.sme.web-stinger-media-replace-rejection/v1'&&rejection.operationId===op.id&&rejection.instanceId===instanceId&&rejection.toolSha256===intent.nativeToolSha256&&rejection.requestSha256===sha256(nativeText)&&rejection.planSha256===sha256(text)&&rejection.inputSha256===sha256(wav)&&rejection.capturedSeal===intent.capturedSeal&&rejection.exitCode===1&&rejection.signal===null,fail,'Stinger rejection lost its input or execution binding.');
          const stdout=await readBounded(path.join(root,prefix,'stinger-media-replace-check.stdout.log'),LIMITS.logBytes),stderr=await readBounded(path.join(root,prefix,'stinger-media-replace-check.stderr.log'),LIMITS.logBytes);
          assert(stdout.length===0&&sha256(stdout)===rejection.stdoutSha256&&sha256(stderr)===rejection.stderrSha256&&/^constant-tempo-stinger-media-replace-v1\.[A-Za-z0-9_]+: stage=[a-z_]+, compiler_stage=[a-z_]+, published=false, allocator_leak=false$/.test(stderr.toString('utf8').split('\n')[0]),fail,'Stinger rejection has no clean nonpublishing native closure.');
          assert(!checked&&!observed&&!attachCheck&&!attachReceipt&&!attachRegistration&&!marker&&!publications.length&&!replacementOutputs.has(String(op.id))&&!op.project&&op.status==='failed'&&op.phase==='failed'&&op.receiptStatus==='persisted'&&op.cancelRequested===false&&op.cancellable===false&&typeof op.finishedAt==='string'&&Number.isFinite(Date.parse(op.finishedAt)),fail,'Rejected Stinger check cannot authorize publication or registration.');
          const retained=record(op.session);assert(retained.id===prior.id&&retained.projectId===prior.projectId&&retained.revision===prior.revision&&retained.actionCount===prior.actionCount&&isDeepStrictEqual(retained.draft,draft)&&isDeepStrictEqual(retained.artifact,prior.artifact),fail,'Rejected Stinger check changed the original session.');
          const allowed=['operation.json','quarantine.json','input-project','stinger-media-replace-input.wav','stinger-media-replace-request.json','stinger-media-replace-plan.json','stinger-media-replace-intent.json','stinger-media-replace-check.stdout.log','stinger-media-replace-check.stderr.log','stinger-media-replace-rejection.json'];
          assert((await fs.readdir(path.join(root,prefix))).every(name=>allowed.includes(name)),fail,'Rejected Stinger check contains unexpected outputs.');
          confirmedAttachRejection=true;
        }
        if(checked){validateStingerMediaReplaceReceipt(checked,draft,plan,text,hashString(intent.beforeJournalSha256),Number(intent.sourceHistoryActions),expected,wav,false);assert(isDeepStrictEqual(parsed(await readBounded(path.join(root,prefix,'stinger-media-replace-check.stdout.log'),LIMITS.logBytes)),checked),fail,'Stinger raw check receipt changed.');}
        if(observed){
          validateStingerMediaReplaceReceipt(observed,draft,plan,text,hashString(intent.beforeJournalSha256),Number(intent.sourceHistoryActions),expected,wav,true);
          assert(checked,fail,'Stinger publication lost its successful nonpublishing check.');
          const normalized=structuredClone(checked);normalized.schema=observed.schema;record(normalized.lineage).history_reset=true;record(normalized.lineage).project_published=true;
          assert(isDeepStrictEqual(normalized,observed),fail,'Stinger check and publication differ.');
        }
        const lineage=observed?record(observed.lineage):null;
        for(const p of publications){assert(p.purpose==='stinger-media-replace'&&p.outputId===publications[0].outputId&&p.receiptId===op.id&&p.outputRelativePath===prefix+'stinger-media-replace-project'&&p.receiptRelativePath===prefix+'publication.json',fail,'Stinger publication identity or path changed.');if(p.status==='observed')assert(lineage&&p.beforeSha256===lineage.before_project_sha256&&p.afterSha256===lineage.after_project_sha256&&p.planSha256===lineage.plan_sha256,fail,'Stinger publication summary changed.');}
        if(marker&&parsed(marker).status==='observed')assert(observed&&isDeepStrictEqual(parsed(marker).receipt,observed),fail,'Stinger immutable receipts disagree.');
        if(op.status==='succeeded'){
          const registration=fields(parsed(attachRegistration),['schema','operationId','instanceId','terminalReceiptSha256']);
          assert(registration.schema==='bugu.sme.web-stinger-media-replace-registration/v1'&&registration.operationId===op.id&&registration.instanceId===instanceId&&registration.terminalReceiptSha256===sha256(bytes),fail,'Stinger terminal registration seal is missing or invalid.');
          assert(observed&&attachReceipt&&checked&&marker&&op.publication&&publications.every(p=>p.status==='observed')&&record(op.publication).registered===true&&op.receiptStatus==='persisted'&&op.phase==='complete'&&op.cancellable===false&&op.cancelRequested===false,fail,'Successful Stinger attachment lost durable closure.');
          const next=record(op.session),location=prefix+'stinger-media-replace-project';
          assert(record(op.project).location===location&&record(op.project).derived===true&&next.projectLocation===location,fail,'Stinger copy registered at an unrelated location.');
          checkpointRegistrations.set(path.join(root,location),{sessionId:uuid(next.id),projectId:identity(record(op.project).id),revision:positive(next.revision)});
          assert(next.id===prior.id&&next.revision===Number(prior.revision)+1&&next.actionCount===0&&next.artifact===null&&next.projectId===record(op.project).id,fail,'Stinger replacement session changed.');
          validateStingerMediaReplaceReopened(record(next.draft) as unknown as DraftV3,draft,observed!);
          const output=path.join(root,location);await validateReplacementSourceTree(output,record(next.draft) as unknown as DraftV3);validateReplacedSource(await readBounded(path.join(input,'project.toml'),128*1024),await readBounded(path.join(output,'project.toml'),128*1024),draft.stinger_overlay!.definition,record(record(next.draft).stinger_overlay).definition as string);for(const [file,key] of [['project.toml','after_project_sha256'],['author-spec.json','after_policy_sha256'],['source-provenance-v3.json','after_provenance_sha256'],['.sme-v3-history/journal.json','after_journal_sha256']])assert(sha256(await readBounded(path.join(output,file),1024*1024))===lineage![key],fail,'Stinger output differs from native receipt.');
          assert(sha256(await readBounded(path.join(output,parseOverlayDefinition(draft.stinger_overlay!.definition).source_path),96044))===request.inputSha256,fail,'Stinger output audio changed.');
          async function retained(folder:string,dir=''):Promise<string[]>{const result:string[]=[];for(const name of (await fs.readdir(path.join(folder,dir))).sort()){const rel=path.posix.join(dir,name);if(rel==='.sme-v3-history'||rel==='project.toml'||rel==='source-provenance-v3.json'||rel===parseOverlayDefinition(draft.stinger_overlay!.definition).source_path)continue;const stat=await fs.lstat(path.join(folder,rel));assert(!stat.isSymbolicLink(),fail,'Retained Stinger data became a symlink.');if(stat.isDirectory()){const children=await retained(folder,rel);result.push(rel+'/',...children);}else{assert(stat.isFile(),fail,'Retained Stinger data changed type.');result.push(rel+':'+sha256(await readBounded(path.join(folder,rel),32*1024*1024)));}}return result;}
          assert(isDeepStrictEqual(await retained(input),await retained(output)),fail,'Stinger copy changed pre-existing retained files.');
        }
      }else assert(op.status!=='succeeded'&&!publications.length&&!attachReceipt&&!attachPlan&&!attachCheck&&!attachRequest&&!attachRegistration&&!attachRejection&&!replacementOutputs.has(String(op.id)),fail,'Stinger publication lost its acknowledged intent.');
      if(op.status!=='succeeded'&&!confirmedAttachRejection){unresolved=true;view.issues.push({code:'prior_stinger_media_replace_unregistered',operationId:String(op.id)});}
    }
    }
    {
    const attachIntent=rows.get(prefix+'stinger-checkpoint-intent.json'),attachReceipt=rows.get(prefix+'stinger-checkpoint-receipt.json'),attachPlan=rows.get(prefix+'stinger-checkpoint-plan.json'),attachCheck=rows.get(prefix+'stinger-checkpoint-check.json'),attachRequest=rows.get(prefix+'stinger-checkpoint-request.json'),attachRegistration=rows.get(prefix+'stinger-checkpoint-registration.json'),attachRejection=rows.get(prefix+'stinger-checkpoint-rejection.json');let confirmedAttachRejection=false;
    if(op.kind==='stinger-checkpoint'||attachIntent||attachReceipt||attachPlan||attachCheck||attachRequest||attachRegistration||attachRejection||stingerCheckpointOutputs.has(String(op.id))||publications.some(p=>p.purpose==='stinger-checkpoint')){
      const fail='invalid_stinger_checkpoint_publication';
      assert(op.kind==='stinger-checkpoint',fail,'Stinger checkpoint evidence belongs only to its explicit operation.');
      const intent=attachIntent?parsed(attachIntent):null;
      if(intent){
        assert(intent.schema==='bugu.sme.web-stinger-checkpoint-intent/v1'&&intent.operationId===op.id&&intent.instanceId===instanceId&&attachPlan&&attachRequest,fail,'Stinger checkpoint lost its owner or frozen inputs.');
        hashString(intent.nativeToolSha256);
        const request=parseStingerCheckpointRequest(intent.request);
        const prior=record(intent.session),draft=record(intent.draft) as unknown as DraftV3,plan=parseV3Plan(intent.plan);
        identity(request.requestId);displayName(request.name);
        assert(request.instanceId===instanceId&&isDeepStrictEqual(prior.draft,draft)&&prior.id===op.sessionId,fail,'Checkpoint owner or current draft changed.');
        assertStingerCheckpointSource(prior as unknown as import('./contracts.ts').SessionSnapshot,request,plan);
        const text=attachPlan!.toString('utf8');assert(text===JSON.stringify(intent.plan)+'\n'&&isDeepStrictEqual(JSON.parse(text),plan)&&sha256(text)===intent.planSha256&&sha256(text)===request.expectedPlanSha256,fail,'Stinger complete plan changed.');
        const input=path.join(root,prefix,'input-project');assert(hashString(record(intent.originalProject).seal)===intent.capturedSeal&&prior.projectId===record(intent.originalProject).id&&sha256(await readBounded(path.join(input,'project.toml'),128*1024))===plan.expected_project_sha256&&sha256(await readBounded(path.join(input,'author-spec.json'),16*1024))===plan.expected_policy_sha256&&sha256(await readBounded(path.join(input,'source-provenance-v3.json'),256*1024))===plan.expected_provenance_sha256,fail,'Captured Stinger authority changed.');
        assert((await scanTree(input,32*1024*1024)).hash===intent.capturedSeal,fail,'Captured Stinger source changed.');
        const journal=await readBounded(path.join(input,'.sme-v3-history/journal.json'),1024*1024);assert(sha256(journal)===intent.beforeJournalSha256&&checkpointHistoryActions(journal)===intent.sourceHistoryActions,fail,'Stinger source history changed.');
        const native=parsed(attachRequest),nativeText=attachRequest!.toString('utf8');
        assert(nativeText===JSON.stringify(native)+'\n',fail,'Checkpoint native request bytes changed.');
        const expected=nativeStingerCheckpointRequest(draft,text,hashString(intent.beforeJournalSha256));
        assert(isDeepStrictEqual(native,expected)&&expected.expected_project_sha256===plan.expected_project_sha256&&expected.expected_policy_sha256===plan.expected_policy_sha256&&expected.expected_provenance_sha256===plan.expected_provenance_sha256,fail,'Stinger native request differs from acknowledged input.');
        const observed=attachReceipt?parsed(attachReceipt):marker&&parsed(marker).status==='observed'?record(parsed(marker).receipt):null,checked=attachCheck?parsed(attachCheck):null;
        if(attachRejection){
          const rejection=fields(parsed(attachRejection),['schema','operationId','instanceId','toolSha256','requestSha256','planSha256','capturedSeal','exitCode','signal','stdoutSha256','stderrSha256']);
          assert(rejection.schema==='bugu.sme.web-stinger-checkpoint-rejection/v1'&&rejection.operationId===op.id&&rejection.instanceId===instanceId&&rejection.toolSha256===intent.nativeToolSha256&&rejection.requestSha256===sha256(nativeText)&&rejection.planSha256===sha256(text)&&rejection.capturedSeal===intent.capturedSeal&&rejection.exitCode===1&&rejection.signal===null,fail,'Stinger rejection lost its input or execution binding.');
          const stdout=await readBounded(path.join(root,prefix,'stinger-checkpoint-check.stdout.log'),LIMITS.logBytes),stderr=await readBounded(path.join(root,prefix,'stinger-checkpoint-check.stderr.log'),LIMITS.logBytes);
          assert(stdout.length===0&&sha256(stdout)===rejection.stdoutSha256&&sha256(stderr)===rejection.stderrSha256&&/^constant-tempo-stinger-checkpoint-v1\.[A-Za-z0-9_]+: stage=[a-z_]+, compiler_stage=[a-z_]+, published=false, allocator_leak=false$/.test(stderr.toString('utf8').split('\n')[0]),fail,'Stinger rejection has no clean nonpublishing native closure.');
          assert(!checked&&!observed&&!attachCheck&&!attachReceipt&&!attachRegistration&&!marker&&!publications.length&&!stingerCheckpointOutputs.has(String(op.id))&&!op.project&&op.status==='failed'&&op.phase==='failed'&&op.receiptStatus==='persisted'&&op.cancelRequested===false&&op.cancellable===false&&typeof op.finishedAt==='string'&&Number.isFinite(Date.parse(op.finishedAt)),fail,'Rejected Stinger check cannot authorize publication or registration.');
          const retained=record(op.session);assert(retained.id===prior.id&&retained.projectId===prior.projectId&&retained.revision===prior.revision&&retained.actionCount===prior.actionCount&&isDeepStrictEqual(retained.draft,draft)&&isDeepStrictEqual(retained.artifact,prior.artifact),fail,'Rejected Stinger check changed the original session.');
          const allowed=['operation.json','quarantine.json','input-project','stinger-checkpoint-request.json','stinger-checkpoint-plan.json','stinger-checkpoint-intent.json','stinger-checkpoint-check.stdout.log','stinger-checkpoint-check.stderr.log','stinger-checkpoint-rejection.json'];
          assert((await fs.readdir(path.join(root,prefix))).every(name=>allowed.includes(name)),fail,'Rejected Stinger check contains unexpected outputs.');
          confirmedAttachRejection=true;
        }
        if(checked){validateStingerCheckpointReceipt(checked,draft,plan,text,hashString(intent.beforeJournalSha256),Number(intent.sourceHistoryActions),expected,false);assert(isDeepStrictEqual(parsed(await readBounded(path.join(root,prefix,'stinger-checkpoint-check.stdout.log'),LIMITS.logBytes)),checked),fail,'Stinger raw check receipt changed.');}
        if(observed){
          validateStingerCheckpointReceipt(observed,draft,plan,text,hashString(intent.beforeJournalSha256),Number(intent.sourceHistoryActions),expected,true);
          assert(isDeepStrictEqual(parsed(rows.get(prefix+'stinger-checkpoint.stdout.log')),observed),fail,'Stinger raw publication receipt changed.');
          assert(checked,fail,'Stinger publication lost its successful nonpublishing check.');
          const normalized=structuredClone(checked);normalized.schema=observed.schema;record(normalized.lineage).history_reset=true;record(normalized.lineage).project_published=true;
          assert(isDeepStrictEqual(normalized,observed),fail,'Stinger check and publication differ.');
        }
        const lineage=observed?record(observed.lineage):null;
        for(const p of publications){assert(p.purpose==='stinger-checkpoint'&&p.outputId===publications[0].outputId&&p.receiptId===op.id&&p.outputRelativePath===prefix+'stinger-checkpoint-project'&&p.receiptRelativePath===prefix+'publication.json',fail,'Stinger publication identity or path changed.');if(p.status==='observed')assert(lineage&&p.beforeSha256===lineage.before_project_sha256&&p.afterSha256===lineage.after_project_sha256&&p.planSha256===lineage.plan_sha256,fail,'Stinger publication summary changed.');}
        if(marker&&parsed(marker).status==='observed')assert(observed&&isDeepStrictEqual(parsed(marker).receipt,observed),fail,'Stinger immutable receipts disagree.');
        if(op.status==='succeeded'){
          const registration=fields(parsed(attachRegistration),['schema','operationId','instanceId','terminalReceiptSha256']);
          assert(registration.schema==='bugu.sme.web-stinger-checkpoint-registration/v1'&&registration.operationId===op.id&&registration.instanceId===instanceId&&registration.terminalReceiptSha256===sha256(bytes),fail,'Stinger terminal registration seal is missing or invalid.');
          assert(observed&&attachReceipt&&checked&&marker&&op.publication&&publications.every(p=>p.status==='observed')&&record(op.publication).registered===true&&op.receiptStatus==='persisted'&&op.phase==='complete'&&op.cancellable===false&&op.cancelRequested===false,fail,'Successful Stinger checkpoint lost durable closure.');
          const next=record(op.session),location=prefix+'stinger-checkpoint-project';
          assert(record(op.project).location===location&&record(op.project).derived===true&&next.projectLocation===location,fail,'Stinger copy registered at an unrelated location.');
          checkpointRegistrations.set(path.join(root,location),{sessionId:uuid(next.id),projectId:identity(record(op.project).id),revision:positive(next.revision)});
          assert(next.id===prior.id&&next.revision===Number(prior.revision)+1&&next.actionCount===0&&next.artifact===null&&next.projectId===record(op.project).id,fail,'Stinger checkpoint session changed.');
          validateStingerCheckpointReopened(record(next.draft) as unknown as DraftV3,draft,observed!);
          const output=path.join(root,location);await validateStingerCheckpointMedia(output,record(next.draft) as unknown as DraftV3);for(const [file,key] of [['project.toml','after_project_sha256'],['author-spec.json','after_policy_sha256'],['source-provenance-v3.json','after_provenance_sha256'],['.sme-v3-history/journal.json','after_journal_sha256']])assert(sha256(await readBounded(path.join(output,file),1024*1024))===lineage![key],fail,'Stinger output differs from native receipt.');
          async function retained(folder:string,dir=''):Promise<string[]>{const result:string[]=[];for(const name of (await fs.readdir(path.join(folder,dir))).sort()){const rel=path.posix.join(dir,name);if(rel==='.sme-v3-history'||rel==='project.toml'||rel==='source-provenance-v3.json')continue;const stat=await fs.lstat(path.join(folder,rel));assert(!stat.isSymbolicLink(),fail,'Retained Stinger data became a symlink.');if(stat.isDirectory()){const children=await retained(folder,rel);result.push(rel+'/',...children);}else{assert(stat.isFile(),fail,'Retained Stinger data changed type.');result.push(rel+':'+sha256(await readBounded(path.join(folder,rel),32*1024*1024)));}}return result;}
          assert(isDeepStrictEqual(await retained(input),await retained(output)),fail,'Stinger copy changed pre-existing retained files.');
        }
      }else assert(op.status!=='succeeded'&&!publications.length&&!attachReceipt&&!attachPlan&&!attachCheck&&!attachRequest&&!attachRegistration&&!attachRejection&&!stingerCheckpointOutputs.has(String(op.id)),fail,'Stinger publication lost its acknowledged intent.');
      if(op.status!=='succeeded'&&!confirmedAttachRejection){unresolved=true;view.issues.push({code:'prior_stinger_checkpoint_unregistered',operationId:String(op.id)});}
    }
    }
    {
    const attachIntent=rows.get(prefix+'stinger-sidechain-attach-intent.json'),attachReceipt=rows.get(prefix+'stinger-sidechain-attach-receipt.json'),attachPlan=rows.get(prefix+'stinger-sidechain-attach-plan.json'),attachCheck=rows.get(prefix+'stinger-sidechain-attach-check.json'),attachRequest=rows.get(prefix+'stinger-sidechain-attach-request.json'),attachRegistration=rows.get(prefix+'stinger-sidechain-attach-registration.json'),attachRejection=rows.get(prefix+'stinger-sidechain-attach-rejection.json');let confirmedAttachRejection=false;
    if(op.kind==='stinger-sidechain-attach'||attachIntent||attachReceipt||attachPlan||attachCheck||attachRequest||attachRegistration||attachRejection||stingerSidechainAttachOutputs.has(String(op.id))||publications.some(p=>p.purpose==='stinger-sidechain-attach')){
      const fail='invalid_stinger_sidechain_attach_publication';
      assert(op.kind==='stinger-sidechain-attach',fail,'Stinger checkpoint evidence belongs only to its explicit operation.');
      const intent=attachIntent?parsed(attachIntent):null;
      if(intent){
        assert(intent.schema==='bugu.sme.web-stinger-sidechain-attach-intent/v1'&&intent.operationId===op.id&&intent.instanceId===instanceId&&attachPlan&&attachRequest,fail,'Stinger checkpoint lost its owner or frozen inputs.');
        hashString(intent.nativeToolSha256);
        const request=parseStingerSidechainAttachRequest(intent.request);
        const prior=record(intent.session),draft=record(intent.draft) as unknown as DraftV3,plan=parseV3Plan(intent.plan);
        identity(request.requestId);displayName(request.name);
        assert(request.instanceId===instanceId&&isDeepStrictEqual(prior.draft,draft)&&prior.id===op.sessionId,fail,'Checkpoint owner or current draft changed.');
        assertStingerSidechainAttachSource(prior as unknown as import('./contracts.ts').SessionSnapshot,request,plan);
        const text=attachPlan!.toString('utf8');assert(text===JSON.stringify(intent.plan)+'\n'&&isDeepStrictEqual(JSON.parse(text),plan)&&sha256(text)===intent.planSha256&&sha256(text)===request.expectedPlanSha256,fail,'Stinger complete plan changed.');
        const input=path.join(root,prefix,'input-project');assert(hashString(record(intent.originalProject).seal)===intent.capturedSeal&&prior.projectId===record(intent.originalProject).id&&sha256(await readBounded(path.join(input,'project.toml'),128*1024))===plan.expected_project_sha256&&sha256(await readBounded(path.join(input,'author-spec.json'),16*1024))===plan.expected_policy_sha256&&sha256(await readBounded(path.join(input,'source-provenance-v3.json'),256*1024))===plan.expected_provenance_sha256,fail,'Captured Stinger authority changed.');
        assert((await scanTree(input,32*1024*1024)).hash===intent.capturedSeal,fail,'Captured Stinger source changed.');
        const journal=await readBounded(path.join(input,'.sme-v3-history/journal.json'),1024*1024);assert(sha256(journal)===intent.beforeJournalSha256&&checkpointHistoryActions(journal)===intent.sourceHistoryActions,fail,'Stinger source history changed.');
        const native=parsed(attachRequest),nativeText=attachRequest!.toString('utf8');
        assert(nativeText===JSON.stringify(native)+'\n',fail,'Checkpoint native request bytes changed.');
        const expected=nativeStingerSidechainAttachRequest(request,draft,text,hashString(intent.beforeJournalSha256));
        assert(isDeepStrictEqual(native,expected)&&expected.expected_project_sha256===plan.expected_project_sha256&&expected.expected_policy_sha256===plan.expected_policy_sha256&&expected.expected_provenance_sha256===plan.expected_provenance_sha256,fail,'Stinger native request differs from acknowledged input.');
        const observed=attachReceipt?parsed(attachReceipt):marker&&parsed(marker).status==='observed'?record(parsed(marker).receipt):null,checked=attachCheck?parsed(attachCheck):null;
        if(attachRejection){
          const rejection=fields(parsed(attachRejection),['schema','operationId','instanceId','toolSha256','requestSha256','planSha256','capturedSeal','exitCode','signal','stdoutSha256','stderrSha256']);
          assert(rejection.schema==='bugu.sme.web-stinger-sidechain-attach-rejection/v1'&&rejection.operationId===op.id&&rejection.instanceId===instanceId&&rejection.toolSha256===intent.nativeToolSha256&&rejection.requestSha256===sha256(nativeText)&&rejection.planSha256===sha256(text)&&rejection.capturedSeal===intent.capturedSeal&&rejection.exitCode===1&&rejection.signal===null,fail,'Stinger rejection lost its input or execution binding.');
          const stdout=await readBounded(path.join(root,prefix,'stinger-sidechain-attach-check.stdout.log'),LIMITS.logBytes),stderr=await readBounded(path.join(root,prefix,'stinger-sidechain-attach-check.stderr.log'),LIMITS.logBytes);
          assert(stdout.length===0&&sha256(stdout)===rejection.stdoutSha256&&sha256(stderr)===rejection.stderrSha256&&/^constant-tempo-stinger-sidechain-attach-v1\.[A-Za-z0-9_]+: stage=[a-z_]+, compiler_stage=[a-z_]+, published=false, allocator_leak=false$/.test(stderr.toString('utf8').split('\n')[0]),fail,'Stinger rejection has no clean nonpublishing native closure.');
          assert(!checked&&!observed&&!attachCheck&&!attachReceipt&&!attachRegistration&&!marker&&!publications.length&&!stingerSidechainAttachOutputs.has(String(op.id))&&!op.project&&op.status==='failed'&&op.phase==='failed'&&op.receiptStatus==='persisted'&&op.cancelRequested===false&&op.cancellable===false&&typeof op.finishedAt==='string'&&Number.isFinite(Date.parse(op.finishedAt)),fail,'Rejected Stinger check cannot authorize publication or registration.');
          const retained=record(op.session);assert(retained.id===prior.id&&retained.projectId===prior.projectId&&retained.revision===prior.revision&&retained.actionCount===prior.actionCount&&isDeepStrictEqual(retained.draft,draft)&&isDeepStrictEqual(retained.artifact,prior.artifact),fail,'Rejected Stinger check changed the original session.');
          const allowed=['operation.json','quarantine.json','input-project','stinger-sidechain-attach-request.json','stinger-sidechain-attach-plan.json','stinger-sidechain-attach-intent.json','stinger-sidechain-attach-check.stdout.log','stinger-sidechain-attach-check.stderr.log','stinger-sidechain-attach-rejection.json'];
          assert((await fs.readdir(path.join(root,prefix))).every(name=>allowed.includes(name)),fail,'Rejected Stinger check contains unexpected outputs.');
          confirmedAttachRejection=true;
        }
        if(checked){validateStingerSidechainAttachReceipt(checked,draft,plan,text,hashString(intent.beforeJournalSha256),Number(intent.sourceHistoryActions),expected,false);assert(isDeepStrictEqual(parsed(await readBounded(path.join(root,prefix,'stinger-sidechain-attach-check.stdout.log'),LIMITS.logBytes)),checked),fail,'Stinger raw check receipt changed.');}
        if(observed){
          validateStingerSidechainAttachReceipt(observed,draft,plan,text,hashString(intent.beforeJournalSha256),Number(intent.sourceHistoryActions),expected,true);
          assert(isDeepStrictEqual(parsed(rows.get(prefix+'stinger-sidechain-attach.stdout.log')),observed),fail,'Stinger raw publication receipt changed.');
          assert(checked,fail,'Stinger publication lost its successful nonpublishing check.');
          const normalized=structuredClone(checked);normalized.schema=observed.schema;record(normalized.lineage).history_reset=true;record(normalized.lineage).project_published=true;
          assert(isDeepStrictEqual(normalized,observed),fail,'Stinger check and publication differ.');
        }
        const lineage=observed?record(observed.lineage):null;
        for(const p of publications){assert(p.purpose==='stinger-sidechain-attach'&&p.outputId===publications[0].outputId&&p.receiptId===op.id&&p.outputRelativePath===prefix+'stinger-sidechain-attach-project'&&p.receiptRelativePath===prefix+'publication.json',fail,'Stinger publication identity or path changed.');if(p.status==='observed')assert(lineage&&p.beforeSha256===lineage.before_project_sha256&&p.afterSha256===lineage.after_project_sha256&&p.planSha256===lineage.plan_sha256,fail,'Stinger publication summary changed.');}
        if(marker&&parsed(marker).status==='observed')assert(observed&&isDeepStrictEqual(parsed(marker).receipt,observed),fail,'Stinger immutable receipts disagree.');
        if(op.status==='succeeded'){
          const registration=fields(parsed(attachRegistration),['schema','operationId','instanceId','terminalReceiptSha256']);
          assert(registration.schema==='bugu.sme.web-stinger-sidechain-attach-registration/v1'&&registration.operationId===op.id&&registration.instanceId===instanceId&&registration.terminalReceiptSha256===sha256(bytes),fail,'Stinger terminal registration seal is missing or invalid.');
          assert(observed&&attachReceipt&&checked&&marker&&op.publication&&publications.every(p=>p.status==='observed')&&record(op.publication).registered===true&&op.receiptStatus==='persisted'&&op.phase==='complete'&&op.cancellable===false&&op.cancelRequested===false,fail,'Successful Stinger checkpoint lost durable closure.');
          const next=record(op.session),location=prefix+'stinger-sidechain-attach-project';
          assert(record(op.project).location===location&&record(op.project).derived===true&&next.projectLocation===location,fail,'Stinger copy registered at an unrelated location.');
          checkpointRegistrations.set(path.join(root,location),{sessionId:uuid(next.id),projectId:identity(record(op.project).id),revision:positive(next.revision)});
          assert(next.id===prior.id&&next.revision===Number(prior.revision)+1&&next.actionCount===0&&next.artifact===null&&next.projectId===record(op.project).id,fail,'Stinger checkpoint session changed.');
          validateStingerSidechainAttachReopened(record(next.draft) as unknown as DraftV3,draft,observed!);
          const output=path.join(root,location);validateSidechainAttachedSource(await readBounded(path.join(input,'project.toml'),64*1024),await readBounded(path.join(output,'project.toml'),64*1024),expected.sidechain_definition);await validateStingerSidechainAttachMedia(output,record(next.draft) as unknown as DraftV3);for(const [file,key] of [['project.toml','after_project_sha256'],['author-spec.json','after_policy_sha256'],['source-provenance-v3.json','after_provenance_sha256'],['.sme-v3-history/journal.json','after_journal_sha256']])assert(sha256(await readBounded(path.join(output,file),1024*1024))===lineage![key],fail,'Stinger output differs from native receipt.');
          async function retained(folder:string,dir=''):Promise<string[]>{const result:string[]=[];for(const name of (await fs.readdir(path.join(folder,dir))).sort()){const rel=path.posix.join(dir,name);if(rel==='.sme-v3-history'||rel==='project.toml'||rel==='source-provenance-v3.json')continue;const stat=await fs.lstat(path.join(folder,rel));assert(!stat.isSymbolicLink(),fail,'Retained Stinger data became a symlink.');if(stat.isDirectory()){const children=await retained(folder,rel);result.push(rel+'/',...children);}else{assert(stat.isFile(),fail,'Retained Stinger data changed type.');result.push(rel+':'+sha256(await readBounded(path.join(folder,rel),32*1024*1024)));}}return result;}
          assert(isDeepStrictEqual(await retained(input),await retained(output)),fail,'Stinger copy changed pre-existing retained files.');
        }
      }else assert(op.status!=='succeeded'&&!publications.length&&!attachReceipt&&!attachPlan&&!attachCheck&&!attachRequest&&!attachRegistration&&!attachRejection&&!stingerSidechainAttachOutputs.has(String(op.id)),fail,'Stinger publication lost its acknowledged intent.');
      if(op.status!=='succeeded'&&!confirmedAttachRejection){unresolved=true;view.issues.push({code:'prior_stinger_sidechain_attach_unregistered',operationId:String(op.id)});}
    }
    }
    const mediaIntent=rows.get(prefix+'media-update-intent.json'),mediaReceipt=rows.get(prefix+'media-update-receipt.json'),mediaPlan=rows.get(prefix+'media-update-plan.json'),mediaCheck=rows.get(prefix+'media-update-check.json');let confirmedMediaRejection=false;
    if(op.kind==='media-update'||mediaIntent||mediaReceipt||mediaPlan||mediaCheck||publications.some(p=>p.purpose==='media-update')){
      assert(op.kind==='media-update','invalid_media_update_publication','Checkpoint evidence belongs only to checkpoint operations.');
      const intent=mediaIntent?parsed(mediaIntent):null;
      if(intent){
        assert(intent.schema==='bugu.sme.web-media-update-intent/v1'&&intent.operationId===op.id&&intent.instanceId===instanceId&&mediaPlan,'invalid_media_update_publication','Checkpoint owner or frozen plan was lost.');
        const request=parseMediaManifest(intent.request),prior=record(intent.session),draft=record(intent.draft) as unknown as DraftV3,plan=parseV3Plan(intent.plan);
        identity(request.requestId);displayName(request.name);
        assert(request.acknowledged===true&&request.expectedRevision===prior.revision&&request.expectedDraftSha256===draft.draft_sha256&&request.expectedPlanSha256===draft.plan_sha256&&draft.schema==='bugu.sme.web-draft/v3'&&!draft.fixed_sidechain&&!draft.stinger_overlay&&isDeepStrictEqual(prior.draft,draft)&&prior.id===op.sessionId,'invalid_media_update_publication','Checkpoint acknowledgement or snapshot changed.');
        const text=mediaPlan!.toString('utf8');assert(text===JSON.stringify(intent.plan)+'\n'&&isDeepStrictEqual(JSON.parse(text),plan)&&sha256(text)===intent.planSha256&&sha256(text)===request.expectedPlanSha256,'invalid_media_update_publication','Checkpoint complete plan changed.');
        const input=path.join(root,prefix,'input-project');assert(hashString(record(intent.originalProject).seal)===intent.capturedSeal&&prior.projectId===record(intent.originalProject).id&&sha256(await readBounded(path.join(input,'project.toml'),64*1024))===plan.expected_project_sha256&&sha256(await readBounded(path.join(input,'author-spec.json'),16*1024))===plan.expected_policy_sha256&&sha256(await readBounded(path.join(input,'source-provenance-v3.json'),256*1024))===plan.expected_provenance_sha256,'invalid_media_update_publication','Captured checkpoint authority changed.');assert((await scanTree(input,32*1024*1024)).hash===intent.capturedSeal,'invalid_media_update_publication','Captured checkpoint input changed.');
        const journal=await readBounded(path.join(input,'.sme-v3-history/journal.json'),1024*1024);assert(sha256(journal)===intent.beforeJournalSha256&&checkpointHistoryActions(journal)===intent.sourceHistoryActions,'invalid_media_update_publication','Checkpoint journal evidence changed.');
        const observed=mediaReceipt?parsed(mediaReceipt):marker&&parsed(marker).status==='observed'?record(parsed(marker).receipt):null;
        const target=draft.states.flatMap(state=>state.layers).find(layer=>layer.sound_id===request.soundId);assert(target&&target.path===intent.mediaPath,'invalid_media_update_publication','Media target changed.');
        const nativeRequest=nativeMediaRequest(request,sha256(await readBounded(path.join(input,target.path),MEDIA_UPDATE_LIMITS.wavBytes)));
        const requestText=rows.get(prefix+'media-update-request.json')?.toString('utf8');assert(requestText===JSON.stringify(nativeRequest)+'\n'&&sha256(requestText)===intent.requestSha256&&isDeepStrictEqual(nativeRequest,intent.nativeRequest),'invalid_media_update_publication','Native request changed.');
        const uploadRequest=fields(intent.uploadRequest,['requestId','name','archiveSha256','archiveBytes','instanceId']);assert(uploadRequest.requestId===request.requestId&&uploadRequest.name===request.name&&uploadRequest.instanceId===instanceId&&Number.isSafeInteger(uploadRequest.archiveBytes)&&Number(uploadRequest.archiveBytes)<=MEDIA_UPDATE_LIMITS.uploadBytes,'invalid_media_update_publication','Upload owner changed.');
        const upload=await readBounded(path.join(root,prefix,'media-update-input.bin'),MEDIA_UPDATE_LIMITS.uploadBytes);
        await readMediaUpdate((async function*(){yield upload;})(),{request:uploadRequest as unknown as import('./stem_upload_transport.ts').StemUploadRequest,manifest:request});
        assert(sha256(await readBounded(path.join(root,prefix,'replacement.wav'),MEDIA_UPDATE_LIMITS.wavBytes))===request.sha256,'invalid_media_update_publication','Replacement capture changed.');
        let checked:ReturnType<typeof parseMediaCheckRecord>|null=null;
        if(mediaCheck){
          checked=parseMediaCheckRecord(parsed(mediaCheck));
          assert(checked.operationId===op.id&&checked.instanceId===instanceId&&checked.toolSha256===hashString(intent.mediaToolSha256)&&checked.requestSha256===sha256(requestText)&&checked.planSha256===sha256(text)&&checked.inputSha256===request.sha256&&checked.capturedSeal===intent.capturedSeal,'invalid_media_update_check','Nonpublishing check binding changed.');
          const stdout=await readBounded(path.join(root,prefix,'media-update-check.stdout.log'),LIMITS.logBytes),stderr=await readBounded(path.join(root,prefix,'media-update-check.stderr.log'),LIMITS.logBytes);
          assert(sha256(stdout)===checked.stdoutSha256&&sha256(stderr)===checked.stderrSha256,'invalid_media_update_check','Raw check evidence changed.');
          if(checked.status==='passed'){
            assert(isDeepStrictEqual(JSON.parse(stdout.toString('utf8')),checked.receipt),'invalid_media_update_check','Native check result changed.');
            validateMediaCheckReceipt(checked.receipt,draft,plan,text,hashString(intent.beforeJournalSha256),Number(intent.sourceHistoryActions),nativeRequest,requestText,target.path);
          }else{
            assert(stdout.length===0&&op.status==='failed'&&op.phase!=='custody-unknown'&&op.receiptStatus==='persisted'&&!publications.length&&!marker&&!mediaReceipt&&!op.project&&op.session,'invalid_media_update_check','Rejected check cannot authorize publication or registration.');
            const retained=record(op.session);assert(retained.projectId===prior.projectId&&retained.revision===prior.revision&&retained.actionCount===prior.actionCount&&isDeepStrictEqual(retained.draft,draft),'invalid_media_update_check','Rejected check changed the original session.');
            const allowed=['operation.json','quarantine.json','input-project','media-update-input.bin','replacement.wav','media-update-request.json','media-update-plan.json','media-update-intent.json','media-update-check.stdout.log','media-update-check.stderr.log','media-update-check.json'];
            assert((await fs.readdir(path.join(root,prefix))).every(name=>allowed.includes(name)),'invalid_media_update_check','Rejected check contains output, private publication state or unexpected evidence.');
            confirmedMediaRejection=true;
          }
        }
        if(observed)validateMediaReceipt(observed,draft,plan,text,hashString(intent.beforeJournalSha256),Number(intent.sourceHistoryActions),nativeRequest,requestText,target.path);if(observed){assert(checked?.status==='passed','invalid_media_update_check','Publication requires the exact passed nonpublishing check.');validateMediaCheckPublication(checked.receipt!,observed);}
        for(const p of publications){assert(p.purpose==='media-update'&&p.outputId===publications[0].outputId&&p.receiptId===op.id&&p.outputRelativePath===prefix+'media-update-project'&&p.receiptRelativePath===prefix+'publication.json','invalid_media_update_publication','Checkpoint publication identity or path changed.');if(p.status==='observed')assert(observed&&p.beforeSha256===observed.before_project_sha256&&p.afterSha256===observed.after_project_sha256&&p.planSha256===observed.plan_sha256,'invalid_media_update_publication','Checkpoint publication summary changed.');}
        if(marker&&parsed(marker).status==='observed')assert(observed&&isDeepStrictEqual(parsed(marker).receipt,observed),'invalid_media_update_publication','Checkpoint receipts disagree.');
        if(op.status==='succeeded'){
          const registration=fields(parsed(rows.get(prefix+'media-update-registration.json')),['schema','operationId','instanceId','terminalReceiptSha256']);
          assert(registration.schema==='bugu.sme.web-media-registration/v1'&&registration.operationId===op.id&&registration.instanceId===instanceId&&registration.terminalReceiptSha256===sha256(bytes),'invalid_media_update_publication','Media registration lacks its final terminal receipt seal.');
          assert(observed&&mediaReceipt&&marker&&op.publication&&publications.every(p=>p.status==='observed')&&record(op.publication).registered===true,'invalid_media_update_publication','Successful checkpoint lost complete publication evidence.');
          const next=record(op.session);assert(record(op.project).location===prefix+'media-update-project'&&record(op.project).derived===true&&next.projectLocation===prefix+'media-update-project','invalid_media_update_publication','Checkpoint registered at an unrelated location.');checkpointRegistrations.set(path.join(root,prefix,'media-update-project'),{sessionId:uuid(next.id),projectId:identity(record(op.project).id),revision:positive(next.revision)});assert(next.id===prior.id&&next.revision===Number(prior.revision)+1&&next.actionCount===0&&next.artifact===null&&next.projectId===record(op.project).id,'invalid_media_update_publication','Checkpoint replacement session changed.');validateMediaReopened(record(next.draft) as unknown as DraftV3,draft,observed!);
          const output=path.join(root,prefix,'media-update-project');assert(sha256(await readBounded(path.join(output,'project.toml'),64*1024))===observed!.after_project_sha256&&sha256(await readBounded(path.join(output,'author-spec.json'),16*1024))===observed!.after_policy_sha256&&sha256(await readBounded(path.join(output,'source-provenance-v3.json'),256*1024))===observed!.after_provenance_sha256&&sha256(await readBounded(path.join(output,'.sme-v3-history/journal.json'),1024*1024))===observed!.after_journal_sha256,'invalid_media_update_publication','Checkpoint output does not match native receipt.');
          assert(sha256(await readBounded(path.join(output,target.path),MEDIA_UPDATE_LIMITS.wavBytes))===request.sha256&&sha256(await readBounded(path.join(output,'media-source-ledger.json'),64*1024))===observed!.ledger_sha256,'invalid_media_update_publication','Media output or ledger changed.');await validateCurrentMediaLedger(output,record(next.draft) as unknown as DraftV3);await validateMediaLedgerTransfer(input,output,request);
        }
      }else assert(op.status!=='succeeded'&&!publications.length&&!mediaReceipt&&!mediaCheck,'invalid_media_update_publication','Media publication lost its acknowledged intent.');
      if(op.status!=='succeeded'&&(publications.length||mediaIntent||mediaReceipt||mediaPlan||mediaCheck)&&!confirmedMediaRejection){unresolved=true;view.issues.push({code:'prior_media_update_unregistered',operationId:String(op.id)});}
    }
    for(const p of publications){assert(['unknown','observed'].includes(String(p.status)),'invalid_recovery_operation','Invalid publication state.');if(p.status==='unknown'||op.status!=='succeeded'){const code=p.status==='unknown'?'prior_publication_unknown':'prior_publication_retained';if(!view.issues.some(i=>i.code===code&&i.operationId===op.id))view.issues.push({code,operationId:String(op.id)});}}
  }
  for(const [name,bytes] of rows)if(name.startsWith('sessions/')&&name.endsWith('.restart.json')){
    try{const state=parseDurable(parsed(bytes),root,instanceId);if(state.project.derived&&['authored-project','checkpoint-project','media-update-project','stinger-attach-project','stinger-media-replace-project','stinger-sidechain-attach-project','stinger-checkpoint-project'].includes(path.basename(state.project.path))){const registered=checkpointRegistrations.get(state.project.path);assert(registered&&registered.projectId===state.project.id,'invalid_checkpoint_publication','Checkpoint candidate has no exact successful registration.');}assert(name===`sessions/${state.sessionId}.restart.json`,'invalid_recovery_identity','Session filename mismatch.');assert(sha256(rows.get(`sessions/${state.sessionId}.json`)!)===state.snapshotHash,'recovery_torn_state','Session snapshot does not match restart state.');const registeredCheckpoint=[...checkpointRegistrations].find(([,r])=>r.sessionId===state.sessionId&&(r.projectId===state.project.id||r.revision===state.revision));if(registeredCheckpoint)assert(state.project.path===registeredCheckpoint[0]&&state.project.id===registeredCheckpoint[1].projectId,'invalid_checkpoint_publication','Checkpoint candidate path changed.');const final=latest.get(state.sessionId);assert(!final||(state.revision===final.revision&&state.draftHash===final.draftHash),'recovery_torn_state','Persisted session does not match its latest operation receipt.');candidates.set(state.sessionId,state);view.candidates.push({id:state.sessionId,name:state.project.name,revision:state.revision,dirty:state.dirty,blocked:unresolved||state.operationId!==null});}
    catch(error){if((error as {code?:string}).code==='invalid_checkpoint_publication'){unresolved=true;view.issues.push({code:'invalid_checkpoint_publication'});}view.issues.push({code:'prior_session_invalid'});}
  }
  if(unresolved)view.status='blocked';
  view.preparations=[...preparations].map(([id,e])=>({id,filename:e.request.filename,blocked:unresolved,originalSha256:e.receipt.originalSha256,preparedSha256:e.receipt.preparedSha256}));
  return {root,fingerprint,candidates,preparations,view};
}
export async function verifyCatalog(catalog:Catalog):Promise<void> {
  let fingerprint:string;
  try{fingerprint=(await loadCatalog(catalog.root)).fingerprint;}catch{assert(false,'recovery_changed','Prior recovery evidence changed or became unreadable after discovery. Restart after inspection.',409);}
  assert(fingerprint===catalog.fingerprint,'recovery_changed','Prior recovery metadata changed after discovery. Restart after inspection.',409);
}
