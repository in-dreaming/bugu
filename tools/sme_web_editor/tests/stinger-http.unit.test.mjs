// HTTP metadata qualification only. The pinned executable is never invoked.
import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import {readFile,realpath,readdir} from 'node:fs/promises';
import {startServer} from '../server.ts';
import {sha256} from '../safety.ts';
import {fixtureDirectory} from './test-helpers.mjs';
test('explicit Stinger bootstrap capability requires both separately verified pins, independently of old runtimeV3',async()=>{
 const exe=await realpath(process.execPath),pin={path:exe,sha256:sha256(await readFile(exe))};
 for(const [extra,expected] of [[{projectV3:pin,stingerPublisherV1:pin,stingerRuntimeV1:pin},true],[{projectV3:pin,runtimeV3:pin},false],[{projectV3:pin,stingerPublisherV1:pin},false]]){
  const root=await fixtureDirectory('stinger-bootstrap'),workRoot=path.join(root,'work');const server=await startServer({workRoot,executables:{author:pin,preview:pin,runtime:pin,...extra},projects:[]});
  try {assert.equal((await fetch(server.origin+'/api/bootstrap')).status,401);const response=await fetch(server.origin+'/api/bootstrap',{headers:{'X-Bugu-Token':server.token}});assert.equal(response.status,200);const b=await response.json();assert.equal(b.capabilities.stingerOverlayBuildV1,expected);assert.equal(b.capabilities.stingerOverlayEditV1,true);assert.equal(b.capabilities.graphBuildV3,Boolean(extra.runtimeV3));assert.deepEqual(await readdir(path.join(workRoot,'operations')),[]);}finally{await server.close();}
 }
});

test('versioned Stinger read-only music bootstrap works with combination author only and never advertises ordinary mutations',async()=>{
 const exe=await realpath(process.execPath),pin={path:exe,sha256:sha256(await readFile(exe))};
 for(const extra of [{},{projectV3:pin},{constantTempoStingerProjectV1:pin},{projectV3:pin,constantTempoStingerProjectV1:pin}]){
  const root=await fixtureDirectory('stinger-music-bootstrap'),workRoot=path.join(root,'work'),server=await startServer({workRoot,executables:{author:pin,preview:pin,runtime:pin,...extra},projects:[]});
  try{const response=await fetch(server.origin+'/api/bootstrap',{headers:{'X-Bugu-Token':server.token}});assert.equal(response.status,200);const b=await response.json();
   assert.equal(b.capabilities.constantTempoStingerMediaCatalogV1,Boolean(extra.constantTempoStingerProjectV1));assert.equal(b.capabilities.constantTempoStingerSourceAuditionV1,Boolean(extra.constantTempoStingerProjectV1));assert.equal(b.capabilities.mediaCatalogV3,Boolean(extra.projectV3));assert.equal(b.capabilities.sourceAuditionV1,Boolean(extra.projectV3));assert.equal(b.capabilities.mediaUpdateV3,false);assert.equal(b.capabilities.graphCheckpointV3,false);assert.equal(b.capabilities.initialLive,false);assert.deepEqual(await readdir(path.join(workRoot,'operations')),[]);
  }finally{await server.close();}
 }
});
