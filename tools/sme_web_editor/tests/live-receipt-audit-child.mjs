/** Test-only observation around the unchanged real integration harness.
 * Does not substitute commands, alter deadlines, synthesize receipts or replay PCM.
 * Native output and actually consumed HTTP bytes are buffered, then preserved.
 */
import cp from 'node:child_process';
import {syncBuiltinESMExports} from 'node:module';
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import {createHash} from 'node:crypto';
const [harness,configFile,auditRoot]=process.argv.slice(2);
if(!harness||!configFile||!auditRoot)throw Error('Expected HARNESS CONFIG AUDIT_ROOT');
fs.mkdirSync(auditRoot,{mode:0o700});
const hash=b=>createHash('sha256').update(b).digest('hex');
const events=[],requests=[],children=[];
const append=row=>{events.push(row);fs.appendFileSync(path.join(auditRoot,'events.ndjson'),JSON.stringify(row)+'\n');};
const gone=id=>{try{process.kill(id,0);return false;}catch(e){return e.code==='ESRCH';}};
function identity(pid){try{const s=fs.readFileSync(`/proc/${pid}/stat`,'utf8'),parts=s.slice(s.lastIndexOf(')')+2).split(' ');return {pid,ppid:Number(parts[1]),pgid:Number(parts[2]),startTicks:parts[19],pidNamespace:fs.readlinkSync(`/proc/${pid}/ns/pid`)};}catch{return {pid,absent:true};}}
const originalSpawn=cp.spawn;
cp.spawn=function(command,args,options){
 const child=originalSpawn.call(this,command,args,options),index=children.length,row={index,command,args,cwd:options?.cwd,detached:options?.detached===true,pid:child.pid,startedAt:new Date().toISOString(),process:identity(child.pid),stdout:[],stderr:[],stdoutBytes:0,stderrBytes:0};children.push(row);
 append({event:'native-spawn',...Object.fromEntries(Object.entries(row).filter(([k])=>!['stdout','stderr'].includes(k)))});
 for(const kind of ['stdout','stderr'])child[kind]?.on('data',chunk=>{row[kind+'Bytes']+=chunk.length;if(row[kind+'Bytes']<=64*1024*1024)row[kind].push(Buffer.from(chunk));else row[kind+'Truncated']=true;});
 child.once('error',error=>append({event:'native-spawn-error',index,error:String(error)}));
 child.once('close',(code,signal)=>{row.code=code;row.signal=signal;row.closedAt=new Date().toISOString();row.pidAbsent=gone(child.pid);row.groupAbsent=gone(-child.pid);for(const kind of ['stdout','stderr']){const b=Buffer.concat(row[kind]);fs.writeFileSync(path.join(auditRoot,`native-${index}.${kind}.bin`),b,{flag:'wx'});row[kind+'Sha256']=hash(b);row[kind]=[];}append({event:'native-close',index,pid:child.pid,code,signal,pidAbsent:row.pidAbsent,groupAbsent:row.groupAbsent,closedAt:row.closedAt,stdoutBytes:row.stdoutBytes,stderrBytes:row.stderrBytes,stdoutSha256:row.stdoutSha256,stderrSha256:row.stderrSha256});});
 return child;
};syncBuiltinESMExports();
const originalFetch=globalThis.fetch;
globalThis.fetch=async function(input,init){
 const url=String(input),id=requests.length,headers=Object.fromEntries(new Headers(init?.headers).entries());
 for(const key of Object.keys(headers))if(/token|authorization|cookie/i.test(key))headers[key]='[redacted]';
 const row={id,url,method:init?.method||'GET',requestHeaders:headers,requestBody:init?.body??null,startedAt:new Date().toISOString(),nativeCountBefore:children.length,chunks:[]};requests.push(row);
 try{
  const response=await originalFetch(input,init);row.status=response.status;row.responseHeaders=Object.fromEntries(response.headers.entries());row.responseAt=new Date().toISOString();row.nativeCountAtHeaders=children.length;
  if(response.headers.get('content-type')==='application/x-bugu-live-v1'){
   row.streaming=true;row.bodyScope='Only bytes consumed by the genuine harness reader; disconnect may leave an unconsumed tail.';
   const originalReader=response.body.getReader.bind(response.body);
   response.body.getReader=function(...args){const reader=originalReader(...args),read=reader.read.bind(reader),cancel=reader.cancel.bind(reader);reader.read=async function(...a){try{const value=await read(...a);if(value.value)row.chunks.push(Buffer.from(value.value));if(value.done)row.eofObserved=true;return value;}catch(error){row.readError=String(error);throw error;}};reader.cancel=async function(...a){row.readerCancelled=true;return cancel(...a);};return reader;};
  }else row.chunks=[Buffer.from(await response.clone().arrayBuffer())];
  return response;
 }catch(error){row.error=String(error);throw error;}
};
append({event:'owner-start',process:identity(process.pid),node:process.version,argv:process.argv});
let failure;
try{process.argv=[process.execPath,harness,configFile];await import(pathToFileURL(harness).href);}catch(error){failure={error:String(error),stack:error.stack};process.exitCode=1;}
finally{
 for(const row of requests){const b=Buffer.concat(row.chunks);row.responseBytes=b.length;row.responseSha256=hash(b);row.responseFile=`http-${String(row.id).padStart(4,'0')}.body.bin`;fs.writeFileSync(path.join(auditRoot,row.responseFile),b,{flag:'wx'});delete row.chunks;}
 const native=children.map(({stdout,stderr,...row})=>({...row,finalPidAbsent:gone(row.pid),finalGroupAbsent:gone(-row.pid)}));
 fs.writeFileSync(path.join(auditRoot,'http.json'),JSON.stringify(requests,null,2)+'\n',{flag:'wx'});
 fs.writeFileSync(path.join(auditRoot,'native.json'),JSON.stringify(native,null,2)+'\n',{flag:'wx'});
 if(failure)fs.writeFileSync(path.join(auditRoot,'failure.json'),JSON.stringify(failure,null,2)+'\n',{flag:'wx'});
 append({event:'owner-finish',failure:failure||null,nativeCount:children.length,requestCount:requests.length});
}
