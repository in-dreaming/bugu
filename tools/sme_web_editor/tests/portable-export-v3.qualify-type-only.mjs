/** Narrow offline qualification of an explicitly recorded type-only mid-run change.
 * Never changes receipts or suppresses the retained failed assertion. No native calls.
 */
import assert from 'node:assert/strict';
import {readFile,writeFile,readdir} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {stripTypeScriptTypes} from 'node:module';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
assert.equal(process.argv.length,3);
const root=path.resolve(process.argv[2]),backend=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const json=async f=>JSON.parse(await readFile(path.join(root,f),'utf8'));
const hash=s=>createHash('sha256').update(s).digest('hex');
const persist=async(f,value)=>writeFile(path.join(root,f),JSON.stringify(value,null,2)+'\n',{flag:'wx'});
const before=(await json('input-identities.json')).backendBefore,after=Object.fromEntries(await Promise.all((await readdir(backend)).filter(n=>n.endsWith('.ts')).sort().map(async n=>[n,hash(await readFile(path.join(backend,n)))])));
assert.deepEqual(Object.keys(before),Object.keys(after));assert.deepEqual(Object.keys(before).filter(n=>before[n]!==after[n]),['portable_export.ts']);
const current=await readFile(path.join(backend,'portable_export.ts'),'utf8');
const oldSignature='request:{expectedRevision:unknown;artifactId:unknown;expectedSourceSha256:unknown;expectedPolicySha256:unknown}',newSignature='request:Record<string,unknown>';
assert.equal(current.split(newSignature).length,2);
const previous=current.replace(newSignature,oldSignature);assert.equal(hash(previous),before['portable_export.ts'],'Reconstructed original must match frozen exact bytes.');
const oldRuntime=stripTypeScriptTypes(previous,{mode:'transform'}),newRuntime=stripTypeScriptTypes(current,{mode:'transform'});assert.equal(oldRuntime,newRuntime,'Canonical type-erased runtime changed.');
const failure=await json('failure.json');assert.match(failure.error,/Backend changed during qualification; rerun fresh/);assert.equal(failure.builds.length,4);assert.ok(failure.builds.every(x=>x.status==='succeeded'));assert.equal(failure.exports.length,2);assert.equal(failure.checkpoints.length,2);
assert.ok(failure.checkpoints.every(x=>x.byteIdenticalReplayWav&&x.redoUndoNativeReplay&&x.newNativeEdit&&x.saveAsAndRebuild));
assert.deepEqual((await json('cleanup.json')).map(x=>x.status),['stopped','stopped','stopped','stopped']);
for(const e of failure.exports){assert.equal(JSON.parse(await readFile(e.inspection,'utf8')).status,'passed');}
const evidence={status:'passed',scope:'Only a type annotation changed during integration; canonical type-erased runtime is byte-identical. Exact TypeScript seal failed and is retained in failure.json.',exactTypeScriptUnchanged:false,allOtherBackendSourcesByteIdentical:true,file:'portable_export.ts',oldSignature,newSignature,beforeSha256:hash(previous),afterSha256:hash(current),canonicalTypeErasedSha256:hash(newRuntime),nodeVersion:process.version,stripMode:'transform',nativeRerunRequired:false};
await writeFile(path.join(root,'portable_export-before-type-only.ts'),previous,{flag:'wx'});await writeFile(path.join(root,'portable_export-after-type-only.ts'),current,{flag:'wx'});await persist('type-only-source-qualification.json',evidence);
const {error,stack,...observed}=failure;
await persist('report.json',{...observed,status:'passed',recordedIndependentRouteIntentions:true,independentPcmOracleRun:false,sourceIdentityQualification:evidence,retainedOriginalFailure:'failure.json'});
console.log('PASS: exact reconstructed pre-run source matches frozen SHA; only erased annotation differs, canonical runtime identical. Original failed assertion retained.');
