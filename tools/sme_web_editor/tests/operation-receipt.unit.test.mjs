// Deterministic production-helper scheduling. No sleeps, subprocesses or native evidence.
import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import {mkdir,readFile,stat,readdir} from 'node:fs/promises';
import {OperationReceipt,requestOperationCancellation,requireOperationNotCancelled} from '../operation_receipt.ts';
import {AdmissionGate} from '../operation_guard.ts';
import {fixtureDirectory,apiError} from './test-helpers.mjs';
function latch(){let resolve;const promise=new Promise(r=>{resolve=r;});return {promise,resolve};}
test('cancel before directory exists immediately changes intent then awaits durable readiness without starting work',async()=>{
 const root=await fixtureDirectory('early-cancel'),dir=path.join(root,'operation'),file=path.join(dir,'operation.json'),release=latch();
 const ready=release.promise.then(()=>mkdir(dir,{mode:0o700}));const receipt=new OperationReceipt(ready,file);
 const gate=new AdmissionGate(),admission={requestId:'request',fingerprint:'frozen-build-body',operationId:'operation'};gate.reserve(admission);
 let starts=0,terminated=0;const op={view:{status:'running',cancelRequested:false,phase:'admitting'},control:{cancelRequested:false,terminate(){terminated++;}}};
 const initial=receipt.write(op.view);const cancelled=requestOperationCancellation(op,()=>receipt.write(op.view));
 assert.equal(op.control.cancelRequested,true);assert.equal(op.view.cancelRequested,true);assert.equal(terminated,1);
 await assert.rejects(stat(dir),{code:'ENOENT'});assert.equal(gate.reserve({...admission,operationId:'never-start'}).duplicate,true);
 const work=(async()=>{await ready;await initial;requireOperationNotCancelled(op.control);starts++;})();
 // Attach rejection before releasing the explicit readiness barrier.
 const stopped=assert.rejects(work,apiError('cancelled',409));release.resolve();await cancelled;await stopped;
 assert.equal(starts,0);assert.equal(JSON.parse(await readFile(file)).cancelRequested,true);
 op.view.status='cancelled';op.view.phase='cancelled';await receipt.write(op.view);
 assert.deepEqual(JSON.parse(await readFile(file)),op.view);assert.deepEqual(await readdir(dir),['operation.json']);gate.release('operation');assert.equal(gate.existing('request','frozen-build-body'),'operation');
 assert.throws(()=>gate.existing('request','changed-body'),apiError('request_id_conflict',409));
});
test('queued initial cancel and terminal snapshots persist in order without mutable aliasing',async()=>{
 const root=await fixtureDirectory('ordered-receipts'),dir=path.join(root,'operation'),release=latch(),file=path.join(dir,'operation.json');const receipt=new OperationReceipt(release.promise.then(()=>mkdir(dir)),file);const view={status:'running',cancelRequested:false};
 const initial=receipt.write(view);view.cancelRequested=true;const cancel=receipt.write(view);view.status='cancelled';const terminal=receipt.write(view);view.status='must-not-leak';release.resolve();await Promise.all([initial,cancel,terminal]);assert.deepEqual(JSON.parse(await readFile(file)),{status:'cancelled',cancelRequested:true});
});
test('real directory failure remains an error while cancellation intent stays set',async()=>{
 const release=latch();const ready=release.promise.then(()=>{throw Object.assign(new Error('mkdir denied'),{code:'EACCES'});});const receipt=new OperationReceipt(ready,'/not-used/operation.json');const op={view:{status:'running',cancelRequested:false},control:{cancelRequested:false}};
 const cancelled=requestOperationCancellation(op,()=>receipt.write(op.view));const rejected=assert.rejects(cancelled,{code:'EACCES'});release.resolve();await rejected;assert.equal(op.control.cancelRequested,true);assert.equal(op.view.cancelRequested,true);
});
test('failure after directory readiness can persist a final failed receipt behind early cancellation',async()=>{
 const root=await fixtureDirectory('admission-scan-failure'),dir=path.join(root,'operation'),file=path.join(dir,'operation.json'),release=latch();
 const ready=release.promise.then(()=>mkdir(dir));const receipt=new OperationReceipt(ready,file);const op={view:{status:'running',cancelRequested:false,phase:'admitting'},control:{cancelRequested:false}};
 const cancelled=requestOperationCancellation(op,()=>receipt.write(op.view));
 const complete=(async()=>{await ready;try{throw Object.assign(new Error('scan failed'),{code:'EIO'});}catch{op.view.status='failed';op.view.phase='failed';await receipt.write(op.view);}})();
 release.resolve();await Promise.all([cancelled,complete]);assert.deepEqual(JSON.parse(await readFile(file)),{status:'failed',cancelRequested:true,phase:'failed'});
 let lateWrite=false;await requestOperationCancellation(op,async()=>{lateWrite=true;});assert.equal(lateWrite,false);
});
