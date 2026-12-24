import test from 'node:test';
import assert from 'node:assert/strict';
import {classifyWindowsTerminal} from '../windows_supervisor.mjs';
const terminal={schema:'bugu.sme.windows-supervisor/v1',status:'normal',reason:'completed',pid:42,exitCode:0,active:0,stdoutBytes:4,stderrBytes:0};
const input={terminal:JSON.stringify(terminal),supervisorExit:0,signal:null,stderr:'',stdoutLength:4,stderrLength:0,cap:8};
const run=(fields={},override={})=>classifyWindowsTerminal({...input,terminal:JSON.stringify({...terminal,...fields}),...override});
test('normal status retains native rejection without publishing or unknown custody',()=>{assert.equal(run().publishEligible,true);assert.deepEqual(run({exitCode:1}),{status:'normal',reason:'completed',exitCode:1,custodyUnknown:false,publishEligible:false});});
test('interrupted exit zero never becomes publication eligible',()=>{const r=run({status:'interrupted',reason:'control_eof'});assert.equal(r.status,'interrupted');assert.equal(r.exitCode,0);assert.equal(r.publishEligible,false);assert.equal(r.custodyUnknown,false);assert.equal(run({}, {localCancel:true}).status,'interrupted');});
test('lost or inconsistent terminal fails closed regardless of child output',()=>{for(const r of [run({}, {terminal:''}),run({active:1}),run({stdoutBytes:3}),run({status:'interrupted',reason:'completed'}),run({}, {supervisorExit:2}),run({}, {signal:'SIGTERM'}),run({}, {stderr:'unexpected'}),run({extra:1})]){assert.equal(r.custodyUnknown,true);assert.equal(r.publishEligible,false);}});
