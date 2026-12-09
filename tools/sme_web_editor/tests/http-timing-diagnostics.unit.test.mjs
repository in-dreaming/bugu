import test from 'node:test';
import assert from 'node:assert/strict';
import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import {readFile,readdir,writeFile} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {fixtureDirectory} from './test-helpers.mjs';
import {argumentMetadata,traceBudgetAllows,TRACE_LIMITS} from '../diagnostics/http_timing.mjs';

test('timing probe describes string, Buffer and TypedArray sizes without their contents',()=>{
 assert.deepEqual(argumentMetadata('DO_NOT_RECORD_秘密'),{kind:'string',bytes:20});
 assert.deepEqual(argumentMetadata(Buffer.from('DO_NOT_RECORD')),{kind:'Buffer',bytes:13});
 assert.deepEqual(argumentMetadata(new Uint16Array(30)),{kind:'Uint16Array',bytes:60});
 assert.equal(JSON.stringify(argumentMetadata('private')).includes('private'),false);
 assert.equal(traceBudgetAllows(TRACE_LIMITS.lineBytes,0),true);
 assert.equal(traceBudgetAllows(TRACE_LIMITS.lineBytes+1,0),false);
 assert.equal(traceBudgetAllows(1,TRACE_LIMITS.fileBytes-TRACE_LIMITS.lineBytes),false);
});

test('opt-in timing probe retains bounded metadata, never file payload or HTTP secrets',async()=>{
 const root=await fixtureDirectory('http-timing-probe'),script=path.join(root,'probe.mjs'),marker='DO_NOT_RECORD_'+'z'.repeat(2048);
 await writeFile(script,`import {open} from 'node:fs/promises';import http from 'node:http';import {spawn} from 'node:child_process';import assert from 'node:assert/strict';
const marker=${JSON.stringify(marker)},file=${JSON.stringify(path.join(root,'payload.bin'))};
for(const input of [marker,Buffer.from(marker),new Uint8Array(Buffer.from(marker))]){const h=await open(file,'w+');await h.writeFile(input);await h.sync();const bytes=Buffer.alloc(8192);await h.read(bytes,0,bytes.length,0);await h.stat();await h.close();}
const unknownPathHandle=await open(Buffer.from(file),'w+');await unknownPathHandle.writeFile(marker);await unknownPathHandle.close();
const child=spawn(process.execPath,['-e','process.stdout.write('+JSON.stringify(marker)+')']);assert.notEqual(child.stdout.readableFlowing,true,'Probe must not resume a paused child stdout');let captured='';for await(const chunk of child.stdout)captured+=chunk;assert.equal(captured,marker);
const server=http.createServer((req,res)=>res.end(marker));await new Promise(r=>server.listen(0,'127.0.0.1',r));
const response=await fetch('http://127.0.0.1:'+server.address().port+'/probe?token='+marker,{method:'POST',headers:{'X-Private-Token':marker},body:marker});await response.text();await new Promise(r=>server.close(r));
`);
 const probe=fileURLToPath(new URL('../diagnostics/http_timing.mjs',import.meta.url));
 await promisify(execFile)(process.execPath,['--import='+probe,script],{env:{...process.env,BUGU_HTTP_TRACE_DIR:root,BUGU_HTTP_TRACE_ALL_IO:'1'},timeout:15000});
 const trace=(await readdir(root)).find(name=>name.startsWith('http-timing-'));assert.ok(trace);
 const bytes=await readFile(path.join(root,trace));assert.ok(bytes.length<=TRACE_LIMITS.fileBytes);
 assert.equal(bytes.includes(Buffer.from('DO_NOT_RECORD')),false);assert.equal(bytes.includes(Buffer.from('token=')),false);
 const lines=bytes.toString('utf8').trimEnd().split('\n');for(const line of lines)assert.ok(Buffer.byteLength(line)+1<=TRACE_LIMITS.lineBytes);
 const events=lines.map(JSON.parse);assert.ok(events.some(x=>x.type==='io'&&x.op==='handle.read'));assert.ok(events.some(x=>x.type==='io'&&x.op==='handle.writeFile'));assert.ok(events.some(x=>x.type==='http-finish'));assert.equal(events.at(-1).type,'exit');assert.equal(events.at(-1).code,0);
});
