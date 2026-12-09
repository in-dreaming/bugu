import test from 'node:test';
import assert from 'node:assert/strict';
import {EventEmitter} from 'node:events';
import {LiveAdmission,LIVE_ADMISSION_MS} from '../live_admission.ts';
import {apiError} from './test-helpers.mjs';
class Response extends EventEmitter{destroyed=false;}
test('a stream claim is synchronous and cannot be duplicated or replayed',async()=>{
 const now=Date.now(),owner=new LiveAdmission(now),response=new Response();try{owner.claim(response,now);assert.equal(await owner.wait(),response);assert.throws(()=>owner.claim(new Response(),now),apiError('live_already_consumed',409));owner.stop('cancelled');assert.equal(owner.abort.signal.aborted,true);assert.throws(()=>owner.claim(new Response(),now),apiError('live_already_consumed',409));}finally{owner.dispose();}
});
test('expiry and cancellation wake unconsumed ownership without any stream',async()=>{
 for(const reason of ['cancelled','live_admission_expired','server_shutdown']){const owner=new LiveAdmission(Date.now());owner.stop(reason);assert.equal(owner.consumedAt,null);assert.equal(owner.response,null);assert.equal(owner.abort.signal.aborted,true);await assert.rejects(owner.wait(),apiError(reason==='live_admission_expired'?reason:'cancelled',409));assert.throws(()=>owner.claim(new Response()),apiError('live_admission_closed',409));owner.dispose();}
});
test('late explicit claim cannot beat the bounded admission deadline',async()=>{
 const now=Date.now(),owner=new LiveAdmission(now);try{assert.throws(()=>owner.claim(new Response(),now+LIVE_ADMISSION_MS),apiError('live_admission_closed',409));await assert.rejects(owner.wait(),apiError('live_admission_expired',409));assert.equal(owner.consumedAt,null);}finally{owner.dispose();}
});
test('claim consumes expiry and response disconnect aborts the same owner',async()=>{
 const now=Date.now(),owner=new LiveAdmission(now),response=new Response();owner.claim(response,now);assert.equal(owner.abort.signal.aborted,false);response.emit('close');assert.equal(owner.abort.signal.reason,'browser_disconnected');owner.dispose();assert.equal(response.listenerCount('close'),0);
});
test('admission deadline can only be shortened internally, never extended',()=>{
 for(const duration of [0,-1,LIVE_ADMISSION_MS+1,Infinity,1.5])assert.throws(()=>new LiveAdmission(Date.now(),duration),apiError('live_admission_limit'));
});
