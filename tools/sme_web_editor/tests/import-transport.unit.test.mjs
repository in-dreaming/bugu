import test from 'node:test';
import assert from 'node:assert/strict';
import {importRequest,readImportBody} from '../import_transport.ts';
import {validateRequest} from '../http_guard.ts';
import {sha256} from '../safety.ts';
const instanceId='test-instance',bytes=Buffer.from('ZIP bytes');
function request(){return {headers:{'content-type':'application/zip','content-length':String(bytes.length),'x-bugu-request-id':'import-request','x-bugu-import-name':'Portable%20Project','x-bugu-archive-sha256':sha256(bytes),'x-bugu-archive-bytes':String(bytes.length),'x-bugu-instance-id':instanceId}};}
async function* stream(parts){yield* parts;}
test('binary request accepts exact metadata and verified streamed bytes',async()=>{const meta=importRequest(request(),instanceId);assert.equal(meta.name,'Portable Project');assert.deepEqual(await readImportBody(stream([bytes.subarray(0,3),bytes.subarray(3)]),meta),bytes);});
test('binary metadata rejects wrong owner, hash, size, encoding and names',()=>{for(const [key,value] of [['content-type','application/json'],['content-length','1'],['x-bugu-instance-id','old-server'],['x-bugu-request-id','bad/id'],['x-bugu-import-name','%ZZ'],['x-bugu-import-name','bad%2Fpath'],['x-bugu-archive-bytes','33554433'],['x-bugu-archive-bytes','01'],['x-bugu-archive-sha256','f'],['content-encoding','gzip'],['transfer-encoding','chunked']]){const req=request();req.headers[key]=value;assert.throws(()=>importRequest(req,instanceId),undefined,key);}});
test('binary stream rejects truncation, overflow and content hash mismatch',async()=>{const meta=importRequest(request(),instanceId);for(const list of [[bytes.subarray(1)],[bytes,Buffer.from('x')],[Buffer.alloc(bytes.length)]])await assert.rejects(readImportBody(stream(list),meta));});
test('all import identity headers reject duplicates before body reads',()=>{const authority={host:'127.0.0.1:1234',origin:'http://127.0.0.1:1234',token:'valid'};for(const key of ['x-bugu-request-id','x-bugu-import-name','x-bugu-archive-sha256','x-bugu-archive-bytes','x-bugu-instance-id'])assert.throws(()=>validateRequest({method:'POST',url:'/api/projects/import',headers:{host:authority.host,origin:authority.origin,'x-bugu-token':authority.token},rawHeaders:[key,'a',key.toUpperCase(),'b']},authority),e=>e.code==='duplicate_header');});
