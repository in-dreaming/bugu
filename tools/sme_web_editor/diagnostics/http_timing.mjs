/** Opt-in, metadata-only local HTTP/native timing probe. Not production policy.
 * BUGU_HTTP_TRACE_DIR must be a fresh evidence directory. Use with --import.
 * No request/response body, token, Buffer or write payload is recorded.
 */
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import cp from 'node:child_process';
import http from 'node:http';
import path from 'node:path';
import {syncBuiltinESMExports} from 'node:module';
import {performance} from 'node:perf_hooks';
export const TRACE_LIMITS=Object.freeze({lineBytes:4096,fileBytes:8*1024*1024,labelChars:512});
export function traceBudgetAllows(lineBytes,writtenBytes){
 return lineBytes<=TRACE_LIMITS.lineBytes&&writtenBytes+lineBytes<=TRACE_LIMITS.fileBytes-TRACE_LIMITS.lineBytes;
}
export function argumentMetadata(value){
 if(typeof value==='string')return {kind:'string',bytes:Buffer.byteLength(value)};
 if(Buffer.isBuffer(value))return {kind:'Buffer',bytes:value.byteLength};
 if(ArrayBuffer.isView(value))return {kind:value.constructor.name,bytes:value.byteLength};
 if(value instanceof ArrayBuffer)return {kind:'ArrayBuffer',bytes:value.byteLength};
 return {kind:value===null?'null':typeof value};
}
const label=value=>typeof value==='string'?value.slice(0,TRACE_LIMITS.labelChars):undefined;
const pathLabel=value=>typeof value==='string'?label(value):value instanceof URL?label(value.pathname):undefined;
const urlLabel=value=>{try{return label(new URL(typeof value==='string'?value:value.url).pathname);}catch{return undefined;}};
const dir=process.env.BUGU_HTTP_TRACE_DIR;
if(dir){
 const fd=fs.openSync(path.join(dir,`http-timing-${process.pid}.jsonl`),'wx',0o600);
 const write=fs.writeSync.bind(fs);let bytes=0,seq=0,dropped=0,pending=0;
 const minimumMs=process.env.BUGU_HTTP_TRACE_ALL_IO==='1'?0:100;
 function emit(type,fields={}){
  const record=JSON.stringify({type,seq:seq++,pid:process.pid,wall:Date.now(),mono:performance.now(),...fields})+'\n';
  const size=Buffer.byteLength(record);
  if(!traceBudgetAllows(size,bytes)){dropped++;return;}
  write(fd,record);bytes+=size;
 }
 emit('start',{entry:pathLabel(process.argv[1]),node:process.version,limits:TRACE_LIMITS});
 const stats=new Map(),handles=new WeakSet();
 function timed(obj,key,op,knownPath,pathFromArgument=true){
  const original=obj[key];if(typeof original!=='function')return;
  obj[key]=function(...args){
   const start=performance.now(),file=pathFromArgument?pathLabel(args[0]):knownPath;pending++;
   const finish=error=>{pending--;const ms=performance.now()-start,stat=stats.get(op)??{count:0,totalMs:0,maxMs:0};stat.count++;stat.totalMs+=ms;stat.maxMs=Math.max(stat.maxMs,ms);stats.set(op,stat);if(ms>=minimumMs)emit('io',{op,ms,pending,file,error:label(error?.code)});};
   let result;try{result=original.apply(this,args);}catch(error){finish(error);throw error;}
   return Promise.resolve(result).then(value=>{
    finish();if(key==='open'&&value&&!handles.has(value)){handles.add(value);for(const method of ['read','write','writeFile','sync','datasync','stat','close'])timed(value,method,'handle.'+method,file,false);}
    return value;
   },error=>{finish(error);throw error;});
  };
 }
 for(const key of ['lstat','stat','open','readFile','writeFile','appendFile','mkdir','readdir','opendir','rename','realpath','access','unlink'])timed(fsp,key,'fs.'+key);
 const spawn=cp.spawn;
 cp.spawn=function(command,args,options){
  const start=performance.now(),child=spawn.apply(this,arguments);
  emit('spawn',{child:child.pid,command:pathLabel(command),cwd:pathLabel(options?.cwd),argc:args?.length});
  child.once('error',error=>emit('child-error',{child:child.pid,error:label(error.code)}));
  // Observe emitted chunks without adding a data listener or resuming a paused pipe.
  if(child.stdout){const streamEmit=child.stdout.emit;let seen=false;child.stdout.emit=function(event,...values){if(event==='data'&&!seen){seen=true;emit('child-output',{child:child.pid,ms:performance.now()-start});}return streamEmit.call(this,event,...values);};}
  child.once('exit',(code,signal)=>emit('child-exit',{child:child.pid,ms:performance.now()-start,code,signal}));
  child.once('close',(code,signal)=>emit('child-close',{child:child.pid,ms:performance.now()-start,code,signal}));return child;
 };
 const createServer=http.createServer;
 http.createServer=function(...args){
  const server=createServer.apply(this,args);
  server.on('request',(req,res)=>{const start=performance.now(),url=label(req.url?.split('?')[0]),method=label(req.method);emit('http-request',{url,method,port:req.socket.localPort,remotePort:req.socket.remotePort});res.once('finish',()=>emit('http-finish',{url,method,status:res.statusCode,ms:performance.now()-start}));res.once('close',()=>{if(!res.writableFinished)emit('http-aborted',{url,method,ms:performance.now()-start});});});
  server.on('connection',socket=>{const port=socket.localPort,remotePort=socket.remotePort;emit('socket-open',{port,remotePort});socket.once('timeout',()=>emit('socket-timeout',{port,remotePort}));socket.once('error',error=>emit('socket-error',{port,remotePort,error:label(error.code)}));socket.once('close',hadError=>emit('socket-close',{port,remotePort,hadError}));});return server;
 };
 syncBuiltinESMExports();
 const fetch=globalThis.fetch;
 globalThis.fetch=async function(url,options){const start=performance.now();try{const response=await fetch.apply(this,arguments);if(performance.now()-start>=minimumMs)emit('fetch',{url:urlLabel(url),method:label(options?.method??'GET'),status:response.status,ms:performance.now()-start});return response;}catch(error){emit('fetch-error',{url:urlLabel(url),method:label(options?.method??'GET'),error:label(error.name),cause:label(error.cause?.code),ms:performance.now()-start});throw error;}};
 let tick=performance.now(),cpu=process.cpuUsage();
 const timer=setInterval(()=>{const now=performance.now(),usage=process.cpuUsage(cpu),resource=process.resourceUsage();cpu=process.cpuUsage();emit('tick',{elapsedMs:now-tick,cpuUserMs:usage.user/1000,cpuSystemMs:usage.system/1000,maxRssKiB:resource.maxRSS,involuntaryContextSwitches:resource.involuntaryContextSwitches,pending});tick=now;},1000);timer.unref();
 process.on('exit',code=>{
  for(const [op,value]of stats)emit('io-summary',{op,...value});
  const final=JSON.stringify({type:'exit',pid:process.pid,code,dropped,bytes,wall:Date.now(),mono:performance.now()})+'\n';write(fd,final);fs.closeSync(fd);
 });
}
