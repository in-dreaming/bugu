/** Authored-scene saved Build handoff. Offline execution, not shipping admission. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import {isDeepStrictEqual as equal} from 'node:util';
import {assert,hashString,readBounded,scanTree,sha256,writeFresh} from './safety.ts';
import {authoredBundleFiles,authoredRenderFiles,validateAuthoredBundle,validateAuthoredRender} from './authored_scene_bundle.ts';
import {supportsAuthoredTimingEdit} from './graph_v3.ts';
import {parseOverlayDefinition} from './stinger_source.ts';
import {storedZip} from './portable_export.ts';
import {RUNTIME_EXPORT_LIMITS} from './runtime_export.ts';
import type {Artifact,DraftV3,ExecutablePin,OperationSnapshot,RuntimeExport,SessionSnapshot} from './contracts.ts';

export const AUTHORED_RUNTIME_SCHEMA='bugu.sme.authored-runtime-export/v1';
export interface AuthoredRuntimeEvidence {
  draft:DraftV3; inputPath:string; inputSha256:string; bundlePath:string; bundleSha256:string;
  renderPath:string; renderSha256:string; receiptPath:string; receiptSha256:string;
  tools:{publisherSha256:string;runtimeSha256:string};
}

function saved(s:SessionSnapshot):s is SessionSnapshot&{draft:DraftV3}{
  return s.draft.schema==='bugu.sme.web-draft/v3'&&supportsAuthoredTimingEdit(s.draft)&&s.saved&&!s.draft.dirty&&!s.draft.source_dirty&&!s.draft.history_dirty&&s.actionCount===0;
}
function matches(s:SessionSnapshot&{draft:DraftV3},a:Artifact):boolean{
  const p=a.authoredTiming;
  return !!p&&p.schema==='bugu.sme.authored-scene-artifact/v1'&&a.revision===s.revision&&!a.draftAudition&&!a.routeAudition&&!a.constantTempoStinger&&!a.constantTempoStingerSidechain&&equal(a,s.artifact)&&p.projectSha256===s.draft.draft_sha256&&p.policySha256===s.draft.policy_sha256&&p.sourceProvenanceSha256===s.draft.provenance_sha256;
}
export function assertAuthoredRuntimeExportBinding(s:SessionSnapshot,a:Artifact,op:OperationSnapshot|undefined,b:Record<string,unknown>):asserts s is SessionSnapshot&{draft:DraftV3}{
  assert(saved(s)&&matches(s,a)&&op?.kind==='build'&&op.status==='succeeded'&&op.receiptStatus==='persisted'&&op.sessionId===s.id&&equal(op.artifact,a),'stale_artifact','A persisted current saved authored Build is required.',409);
  assert(b.expectedRevision===s.revision&&b.artifactId===a.id&&hashString(b.expectedSourceSha256)===s.draft.draft_sha256&&hashString(b.expectedPolicySha256)===s.draft.policy_sha256,'stale_export','Authored export input identity changed.',409);
}
export function assertCurrentAuthoredRuntimeExport(v:RuntimeExport,s:SessionSnapshot,op:OperationSnapshot|undefined):void{
  assert(saved(s)&&s.artifact&&matches(s,s.artifact)&&v.schema===AUTHORED_RUNTIME_SCHEMA&&op?.kind==='runtime-export'&&op.status==='succeeded'&&op.receiptStatus==='persisted'&&op.sessionId===s.id&&equal(op.runtimeExport,v)&&v.revision===s.revision&&v.artifactId===s.artifact.id&&v.sourceSha256===s.draft.draft_sha256&&v.routeBindingSha256===s.draft.script_sha256,'stale_export','Authored runtime package is no longer current.',409);
}
export async function readVerifiedAuthoredRuntimeBundle(e:AuthoredRuntimeEvidence,a:Artifact,check=()=>{}):Promise<Record<string,Buffer>>{
  const seal=async()=>{check();assert((await scanTree(e.inputPath,20*1024*1024)).hash===e.inputSha256&&(await scanTree(e.bundlePath,RUNTIME_EXPORT_LIMITS.bundleBytes)).hash===e.bundleSha256&&(await scanTree(e.renderPath,8*1024*1024)).hash===e.renderSha256,'runtime_bundle_changed','Captured authored Build changed.',409);check();};
  await seal();
  const read=async(root:string,names:string[],wavLimit:number)=>{
    assert(equal((await fs.readdir(root)).sort(),[...names].sort()),'runtime_bundle_changed','Authored native inventory changed.',409);
    const out:Record<string,Buffer>={};for(const n of names){check();out[n]=await readBounded(path.join(root,n),n==='bank.smebank'?16*1024*1024:n==='output.wav'?wavLimit:2*1024*1024);}return out;
  };
  const d=e.draft,files=await read(e.bundlePath,authoredBundleFiles(d),0),render=await read(e.renderPath,authoredRenderFiles(d),8*1024*1024);
  const project=await readBounded(path.join(e.inputPath,'project.toml'),128*1024),policy=await readBounded(path.join(e.inputPath,'author-spec.json'),16*1024),receipt=await readBounded(e.receiptPath,64*1024);
  const audio=d.stinger_overlay?await readBounded(path.join(e.inputPath,parseOverlayDefinition(d.stinger_overlay.definition).source_path),96044):undefined;
  assert(sha256(receipt)===e.receiptSha256,'runtime_bundle_changed','Authored publisher receipt changed.',409);
  const facts=validateAuthoredBundle(JSON.parse(receipt.toString('utf8')),d,files,project,policy,audio);
  validateAuthoredRender(d,files,render);
  assert(equal(facts,a.authoredTiming)&&!a.draftAudition&&render['output.wav'].length===a.bytes&&sha256(render['output.wav'])===a.sha256,'runtime_bundle_changed','Authored Build proof differs from saved preview.',409);
  await seal();return files;
}
const README=Buffer.from('Bugu authored-scene runtime handoff\n\nKeep bundle/ intact. Verify ZIP SHA-256 independently and every handoff.json inventory entry. Use a trusted separately installed pinned authored-scene runtime (tools.runtime.sha256). Run sme-authored-scene-project-v1 --bundle /ABS/EXTRACTED/bundle --output-dir /ABS/NEW-OUTPUT. Output directory must be fresh. Compare output.wav bytes and SHA-256 against preview. No loose editable stems, history, credentials, executable or SDK are included. When present the native overlay WAV is included. This is bounded saved offline execution, not shipping, device, Live or PCM qualification. The manifest includes native source metadata, not an editable project. Do not use the legacy five-file kit.\n');
export async function packageAuthoredRuntimeBundle(input:{evidence:AuthoredRuntimeEvidence;artifact:Artifact;revision:number;output:string;tools:{publisher:ExecutablePin;runtime:ExecutablePin};check?:()=>void}):Promise<{sha256:string;bytes:number;manifest:Record<string,unknown>}>{
  const e=input.evidence,check=input.check||(()=>{}),tools={publisher:{sha256:hashString(input.tools.publisher.sha256)},runtime:{sha256:hashString(input.tools.runtime.sha256)}};
  assert(tools.publisher.sha256===e.tools.publisherSha256&&tools.runtime.sha256===e.tools.runtimeSha256,'runtime_bundle_changed','Authored Build tool identity changed.',409);
  const files=await readVerifiedAuthoredRuntimeBundle(e,input.artifact,check);
  const entries=[{path:'bundle',data:Buffer.alloc(0),directory:true},...authoredBundleFiles(e.draft).map(n=>({path:'bundle/'+n,data:files[n],directory:false})),{path:'README.txt',data:README,directory:false}];
  const manifest={schema:'bugu.sme.authored-runtime-handoff/v1',scope:'saved_bounded_authored_offline_runtime_not_shipping',project:{sourceSha256:e.draft.draft_sha256,policySha256:e.draft.policy_sha256,authoritySha256:e.draft.authority_sha256,savedRevision:e.draft.saved_revision,documentRevision:e.draft.document_revision,generation:e.draft.generation},sessionRevision:input.revision,bundle:{root:'bundle/',treeSha256:e.bundleSha256,manifestSha256:sha256(files['manifest.json']),scriptSha256:e.draft.script_sha256},authoredTiming:input.artifact.authoredTiming,preview:{sha256:input.artifact.sha256,bytes:input.artifact.bytes,renderTreeSha256:e.renderSha256,buildReceiptSha256:e.receiptSha256,scope:'completed_offline_render_not_physical_audio'},tools,inventoryScope:'all entries except handoff.json',inventory:entries.map(x=>({path:x.path,kind:x.directory?'directory':'file',bytes:x.data.length,sha256:sha256(x.data)}))};
  entries.push({path:'handoff.json',data:Buffer.from(JSON.stringify(manifest,null,2)+'\n'),directory:false});
  check();const zip=storedZip(entries,check);assert(zip.length<=RUNTIME_EXPORT_LIMITS.zipBytes,'export_limit','Authored runtime ZIP exceeds its 24 MiB bound.',409);await writeFresh(input.output,zip);check();assert((await readBounded(input.output,RUNTIME_EXPORT_LIMITS.zipBytes)).equals(zip),'export_changed','Written authored runtime ZIP changed.',409);
  await readVerifiedAuthoredRuntimeBundle(e,input.artifact,check);
  return {sha256:sha256(zip),bytes:zip.length,manifest};
}
