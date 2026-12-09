// Deterministic launch harness regression: no server, process, filesystem writes or native tools.
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {EventEmitter} from 'node:events';
import vm from 'node:vm';
import path from 'node:path';
for(const name of ['runtime-timeline-workflow.integration.mjs','runtime-timeline-space-readback.integration.mjs']){
 test(name+' buffers early IPC readiness while the ownership receipt yields',async()=>{
  const source=await readFile(new URL(name,import.meta.url),'utf8'),start=source.indexOf('async function launch('),end=source.indexOf('async function terminal(',start);assert.ok(start>=0&&end>start);
  let child,launches=0,earlyMessages=0;const contexts=[],events=[];
  const environment=vm.createContext({assert,path,pins:{},root:'/owned-test-only',childEntry:'never-executed.mjs',contexts,events,
   fork(){launches++;child=new EventEmitter();child.pid=42;child.stdout=new EventEmitter();child.stderr=new EventEmitter();return child;},
   writeFile:async()=>{},persist:async(name)=>{if(name==='owners.json'){earlyMessages++;child.emit('message',{origin:'http://127.0.0.1:12345',token:'test-only-token',pid:42});await Promise.resolve();}},
   deadline:promise=>Promise.race([promise,new Promise((_,reject)=>setTimeout(()=>reject(Error('Lost early readiness')),100))]),
   api:async()=>({instanceId:'test-only-instance'}),hash:()=> 'test-only-token-hash'});
  vm.runInContext(source.slice(start,end)+'\nglobalThis.launch=launch;',environment);
  const result=await environment.launch('early-ready');assert.equal(launches,1);assert.equal(earlyMessages,1);assert.equal(result.origin,'http://127.0.0.1:12345');assert.equal(result.token,'test-only-token');assert.equal(result.instanceId,'test-only-instance');assert.equal(contexts.length,1);assert.equal(events.at(-1).event,'launch');
 });
}
