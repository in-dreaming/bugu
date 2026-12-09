import test from 'node:test';
import assert from 'node:assert/strict';
import {parseAuthoredScenePolicy} from '../authored_scene_http.ts';
const policy={schema:'bugu.sme.authored-scene-policy/v1',max_regions:8,max_source_frames:384000};
test('authored HTTP policy accepts only explicit bounded integer budgets',()=>{
 assert.deepEqual(parseAuthoredScenePolicy(JSON.stringify(policy)),policy);
 for(const change of [{max_regions:9},{max_regions:0},{max_regions:'8'},{max_regions:1.5},{max_source_frames:384001},{max_source_frames:0},{schema:'bugu.sme.scene-author/v3'},{extra:true}])assert.throws(()=>parseAuthoredScenePolicy(JSON.stringify({...policy,...change})));
});
test('authored HTTP policy rejects duplicate fields rather than choosing a budget',()=>{
 assert.throws(()=>parseAuthoredScenePolicy('{"schema":"bugu.sme.authored-scene-policy/v1","max_regions":8,"max_regions":1,"max_source_frames":384000}'));
});

test('authored init policy selection is explicit and cannot traverse directories',async()=>{
 const {authoredPolicyPath}=await import('../authored_scene_http.ts');assert.equal(authoredPolicyPath('policies/authored.json'),'policies/authored.json');
 for(const v of ['',null,'/etc/passwd','../policy','a/../b','a//b','a\\b','a\0b'])assert.throws(()=>authoredPolicyPath(v));
});

test('authored browser modules have exact production static routes, not a filesystem wildcard',async()=>{
 const {STATIC_FILES}=await import('../server.ts'),{WEB_ASSETS}=await import('../web_assets.mjs');
 assert.deepEqual(Object.keys(STATIC_FILES).sort(),['/',...WEB_ASSETS.map(n=>'/'+n)].sort());
 for(const name of ['authored_timing.js','authored_timing_table.js'])assert.deepEqual(STATIC_FILES['/'+name],{name,type:'text/javascript; charset=utf-8'});
 for(const route of ['/../server.ts','/server.ts','/authored_timing.ts','/anything.js'])assert.equal(STATIC_FILES[route],undefined);
});

test('authored malformed client input becomes an API 400, not a generic server failure',async()=>{
 const {parseCommand}=await import('../server.ts');const {ApiError}=await import('../safety.ts');assert.throws(()=>parseCommand({type:'set-authored-timing',expectedSourceSha256:'a'.repeat(64),expectedPolicySha256:'b'.repeat(64),timing:{}}),e=>e instanceof ApiError&&e.status===400&&e.code==='invalid_authored_timing');
});

test('legacy plan conversion explicitly rejects authored timing commands',async()=>{
 const {commandToPlanAction}=await import('../server.ts');
 assert.throws(()=>commandToPlanAction({type:'set-authored-timing',timing:{}},1),e=>e.status===409&&e.code==='unsupported_command');
});
