// Windows supervisor transport. Existing standalone probe and explicit private
// native runner share terminal parsing; HTTP server remains separately gated.
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import * as fs from 'node:fs/promises';
import path from 'node:path';

const SCHEMA='bugu.sme.windows-supervisor/v1';
const MAX_TERMINAL=1024;
const REASONS=new Set(['cancelled','control_eof','control_error','invalid_control','timeout','descendants_remaining','log_limit','log_write_failed','pipe_error','work_limit','workspace_changed']);
const PRIVATE_REJECTIONS=new Set(['workspace_rejected','pin_rejected','argv_limit','work_limit','workspace_changed']);
const digest=(bytes)=>createHash('sha256').update(bytes).digest('hex');
const exactKeys=(r,keys)=>Object.keys(r).sort().join('|')===keys.sort().join('|');
const uint=(n,max)=>Number.isSafeInteger(n)&&n>=0&&n<=max;

/** Trusted supervisor's terminal stream, parsed only after actual close and log
 * inventory confirmation. A normal nonzero worker status remains normal, not a
 * successful business operation. A missing/invalid receipt never becomes known
 * cleanup merely from supervisor exit/EOF. Child output is a different stream. */
export function classifyWindowsTerminal({terminal,supervisorExit,signal,stderr,stdoutLength,stderrLength,cap,localCancel=false,allowPrivateRejection=false,logsAbsent=false}) {
  const unknown=(reason)=>({status:'unknown',reason,exitCode:null,custodyUnknown:true,publishEligible:false});
  if(supervisorExit!==0||signal!==null||stderr!==''||Buffer.byteLength(terminal)>MAX_TERMINAL)return unknown('supervisor_unconfirmed');
  let r;try{r=JSON.parse(terminal);}catch{return unknown('terminal_invalid');}
  if(!r||typeof r!=='object'||Array.isArray(r)||!exactKeys(r,['schema','status','reason','pid','exitCode','active','stdoutBytes','stderrBytes'])||
      r.schema!==SCHEMA||!uint(r.pid,0xffffffff)||!uint(r.exitCode,0xffffffff)||r.active!==0||
      !uint(r.stdoutBytes,cap)||!uint(r.stderrBytes,cap)||r.stdoutBytes+r.stderrBytes>cap||
      r.stdoutBytes!==stdoutLength||r.stderrBytes!==stderrLength)return unknown('terminal_invalid');
  if(allowPrivateRejection&&logsAbsent&&r.status==='rejected'&&PRIVATE_REJECTIONS.has(r.reason)&&r.pid===0&&r.exitCode===0&&r.stdoutBytes===0&&r.stderrBytes===0)
    return {status:'rejected',reason:r.reason,exitCode:null,custodyUnknown:false,publishEligible:false};
  if(r.status==='normal'&&r.reason==='completed'&&r.pid>0){
    if(localCancel)return {status:'interrupted',reason:'cancelled_after_drain',exitCode:r.exitCode,custodyUnknown:false,publishEligible:false};
    return {status:'normal',reason:r.reason,exitCode:r.exitCode,custodyUnknown:false,publishEligible:r.exitCode===0};
  }
  if(r.status==='interrupted'&&REASONS.has(r.reason))return {status:'interrupted',reason:r.reason,exitCode:r.exitCode,custodyUnknown:false,publishEligible:false};
  return unknown('terminal_invalid');
}
export async function verifyWindowsPin(pin){
  if(!path.win32.isAbsolute(pin.path)||!/^[a-f0-9]{64}$/.test(pin.sha256))throw new Error('invalid executable pin');
  const stat=await fs.lstat(pin.path); if(!stat.isFile()||stat.isSymbolicLink()||stat.size>128*1024*1024)throw new Error('invalid executable');
  const bytes=await fs.readFile(pin.path); if(bytes.subarray(0,2).toString('ascii')!=='MZ'||digest(bytes)!==pin.sha256)throw new Error('executable pin changed');
}
async function boundedLog(file,cap){
  const s=await fs.lstat(file);if(!s.isFile()||s.isSymbolicLink()||s.size>cap)throw new Error('log not bounded');
  const bytes=await fs.readFile(file);if(bytes.length!==s.size)throw new Error('log changed');return bytes;
}
/** Launch only from trusted native-adapter code. No shell or arbitrary web input.
 * stdout is supervisor-only terminal; worker outputs use exclusive log files.
 * Close/kill of supervisor without its valid terminal is unknown. This does
 * not qualify private file publication or secure ancestor-path ownership. */
export async function startWindowsSupervisor({supervisor,child,argv,cwd,logDir,timeoutMs,cap,privateBinding}){
  if(process.platform!=='win32')throw new Error('Windows supervisor requires native Windows');
  if(!uint(timeoutMs,300000)||timeoutMs===0||!uint(cap,8*1024*1024)||!cap)throw new Error('invalid limits');
  if(!path.win32.isAbsolute(cwd)||!path.win32.isAbsolute(logDir)||!(await fs.lstat(logDir)).isDirectory())throw new Error('absolute log directory required');
  if(!privateBinding&&(await fs.readdir(logDir)).length)throw new Error('log directory is not fresh');
  await verifyWindowsPin(supervisor);await verifyWindowsPin(child);
  const label=privateBinding?.label??'worker';
  if(!/^[A-Za-z0-9_-]{1,64}$/.test(label))throw new Error('invalid log label');
  if(privateBinding&&(!/^[a-f0-9]{48}$/.test(privateBinding.rootId)||!/^[a-f0-9]{48}$/.test(privateBinding.cwdId)||
      !uint(privateBinding.workCap,256*1024*1024)||!privateBinding.workCap||cwd!==logDir))throw new Error('invalid private binding');
  const stdoutPath=path.join(logDir,`${label}.stdout.log`),stderrPath=path.join(logDir,`${label}.stderr.log`);
  if(privateBinding)for(const file of [stdoutPath,stderrPath]){
    try{await fs.lstat(file);throw new Error('log file already exists');}catch(e){if(e.code!=='ENOENT')throw e;}
  }
  const args=privateBinding?['--self-sha',supervisor.sha256,'--run-private-v1',String(timeoutMs),String(cap),String(privateBinding.workCap),privateBinding.workRoot,privateBinding.rootId,cwd,privateBinding.cwdId,label,child.sha256,child.path,...argv]:
    [String(timeoutMs),String(cap),stdoutPath,stderrPath,cwd,child.sha256,child.path,...argv];
  const proc=spawn(supervisor.path,args,{cwd,shell:false,windowsHide:true,stdio:['pipe','pipe','pipe']});
  let localCancel=false,overflow=false,closed=false,spawnFailed=false;const out=[],err=[];let totalOut=0,totalErr=0;
  proc.stdin.on('error',()=>{});proc.once('error',()=>{spawnFailed=true;});
  const cancel=()=>{localCancel=true;if(!closed&&!proc.stdin.destroyed)proc.stdin.write('C');};
  const disconnect=()=>{localCancel=true;if(!closed)proc.stdin.end();};
  const collect=(list,chunk,isOut)=>{if(isOut)totalOut+=chunk.length;else totalErr+=chunk.length;if(totalOut>MAX_TERMINAL||totalErr>MAX_TERMINAL){overflow=true;disconnect();return;}list.push(chunk);};
  proc.stdout.on('data',b=>collect(out,b,true));proc.stderr.on('data',b=>collect(err,b,false));
  const completion=new Promise(resolve=>{
    // Supervisor must own cleanup. If it fails to return bounded terminal after
    // its time budget, killing only our own supervisor leaves custody unknown.
    const deadline=setTimeout(()=>{disconnect();proc.kill();},timeoutMs+8000);
    proc.once('close',async(code,signal)=>{
      closed=true;clearTimeout(deadline);proc.stdin.destroy();const terminal=Buffer.concat(out).toString('utf8'),diagnostic=Buffer.concat(err).toString('utf8');
      let stdout=Buffer.alloc(0),stderr=Buffer.alloc(0),logOk=true,missing=0;
      try{stdout=await boundedLog(stdoutPath,cap);}catch(e){logOk=false;if(e.code==='ENOENT')missing++;}
      try{stderr=await boundedLog(stderrPath,cap);}catch(e){logOk=false;if(e.code==='ENOENT')missing++;}
      const logsAbsent=Boolean(privateBinding&&missing===2);
      const result=classifyWindowsTerminal({terminal,supervisorExit:overflow||spawnFailed||(!logOk&&!logsAbsent)?null:code,signal,stderr:diagnostic,stdoutLength:stdout.length,stderrLength:stderr.length,cap,localCancel,allowPrivateRejection:Boolean(privateBinding),logsAbsent});
      resolve({...result,stdout,stderr,terminal,supervisorExit:code,supervisorSignal:signal,diagnostic,stdoutPath,stderrPath});
    });
  });
  // proc only exposed to the internal caller for direct supervisor custody (not
  // worker PID killing). The Web endpoint is not enabled by this module.
  return {completion,cancel,disconnect,supervisorProcess:proc};
}
