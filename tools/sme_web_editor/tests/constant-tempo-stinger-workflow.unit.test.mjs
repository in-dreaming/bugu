/** Qualification planning only; these tests never start native tools or HTTP servers. */
import test from 'node:test';
import assert from 'node:assert/strict';
import {workflowPlan} from './constant-tempo-stinger-workflow.helpers.mjs';
const projects=bpms=>bpms.map(bpm=>({bpm,path:`/authentic/${bpm}`}));
for(const [bpms,expected] of [[[128,150],58],[[120,125,144],84]]){
 test(`ordered ${bpms.join('/')} batch fits unchanged 96-call ceiling`,()=>{
  const p=projects(bpms),before=structuredClone(p),plan=workflowPlan(p);
  assert.deepEqual(plan,{bpms,missingPinFixtureId:`fixture-${bpms[0]}`,expectedNativeInvocations:expected});
  assert.ok(plan.expectedNativeInvocations<=96);
  assert.deepEqual(p,before);
 });
}
for(const bpms of [[],[120],[150,128],[125,120,144],[120,125,125],[120,125,143],[120,125,128,144,150],['120',125,144]]){
 test(`reject unfrozen batch ${JSON.stringify(bpms)}`,()=>assert.throws(()=>workflowPlan(projects(bpms)),/Require ordered BPM batch/));
}
