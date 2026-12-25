import { spawn } from 'node:child_process';
import { constants } from 'node:fs';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import type { ExecutablePin } from './contracts.ts';
import { LIMITS } from './contracts.ts';
import { ApiError, assert, readBounded, sha256, scanTree, writeFresh } from './safety.ts';
import { runWindowsChild, type WindowsRunnerContext } from './windows_runner.ts';
export interface RunControl { cancelRequested: boolean; terminate?: (reason: string) => void; logBytes: number; custodyUnknown?: boolean; publicationUnknown?: boolean }
export interface RunResult { stdout: string; stderr: string }
export async function verifyExecutable(pin: ExecutablePin): Promise<void> {
  const bytes=await readBounded(pin.path,128*1024*1024); assert(sha256(bytes)===pin.sha256,'executable_changed','A registered executable no longer matches its launch pin.',409);
  assert(bytes.subarray(0,4).equals(Buffer.from([0x7f,0x45,0x4c,0x46])),'invalid_executable','Only explicitly pinned Linux ELF executables are supported.');await fs.access(pin.path,constants.X_OK);
}
/** Fixed argv assembled by callers only. No shell, network tools, or browser paths. */
export async function runChild(pin: ExecutablePin, argv: readonly string[], dir: string, label: string, timeout: number, control: RunControl, workRoot: string, windowsContext?:WindowsRunnerContext): Promise<RunResult> {
  if(process.platform==='win32'){
    assert(windowsContext,'unsupported_platform','An explicitly admitted private Windows runner context is required.');
    return runWindowsChild(windowsContext,pin,argv,dir,label,timeout,control,workRoot);
  }
  assert(process.platform==='linux'&&!windowsContext,'unsupported_platform','Linux process groups or admitted Windows custody required.');
  await verifyExecutable(pin); if(control.cancelRequested) throw new ApiError(409,'cancelled','Operation was cancelled.');
  const stdoutFile=path.join(dir,`${label}.stdout.log`),stderrFile=path.join(dir,`${label}.stderr.log`);await writeFresh(stdoutFile,'');await writeFresh(stderrFile,'');
  const stdoutHandle=await fs.open(stdoutFile,'a'),stderrHandle=await fs.open(stderrFile,'a');
  try {
    return await new Promise<RunResult>((resolve,reject)=>{
      const child=spawn(pin.path,[...argv],{cwd:dir,shell:false,detached:true,stdio:['ignore','pipe','pipe'],env:{PATH:'/usr/bin:/bin',LANG:'C',LC_ALL:'C',TZ:'UTC',HOME:dir,TMPDIR:dir}});
      const stdout:Buffer[]=[],stderr:Buffer[]=[];let failure:string|null=null;let chunks=0;let closed=false,settling=false,done=false;let killTimer:ReturnType<typeof setTimeout>|undefined,drainTimer:ReturnType<typeof setTimeout>|undefined;let writes=Promise.resolve(),scan:Promise<unknown>|null=null;
      function groupExists():boolean {if(!child.pid)return false;try{process.kill(-child.pid,0);return true;}catch(e){return (e as NodeJS.ErrnoException).code!=='ESRCH';}}
      function signal(sig:NodeJS.Signals){if(child.pid){try{process.kill(-child.pid,sig);}catch(e){if((e as NodeJS.ErrnoException).code!=='ESRCH')failure||='termination_failed';}}}
      function unknown(){if(done)return;done=true;control.custodyUnknown=true;clearTimeout(deadline);clearInterval(monitor);if(killTimer)clearTimeout(killTimer);if(drainTimer)clearTimeout(drainTimer);delete control.terminate;child.stdout.destroy();child.stderr.destroy();void writes.finally(()=>reject(new ApiError(503,'custody_unknown','Process cleanup could not be confirmed. The engine is locked; preserve its working directory and stop the server before restarting.')));}
      function terminate(reason:string){failure||=reason;if(done||closed)return;if(!killTimer){signal('SIGTERM');killTimer=setTimeout(()=>{signal('SIGKILL');drainTimer=setTimeout(()=>{if(!closed||groupExists())unknown();},LIMITS.killGraceMs);},LIMITS.killGraceMs);}}
      control.terminate=terminate;
      const deadline=setTimeout(()=>terminate('timeout'),timeout);
      const monitor=setInterval(()=>{if(scan||closed||done)return;scan=scanTree(workRoot,LIMITS.workBytes,false).catch(()=>terminate('work_limit')).finally(()=>{scan=null;});},250);
      const capture=(which:'stdout'|'stderr',chunk:Buffer)=>{
        if(done)return;if(++chunks>65536){terminate('log_chunk_limit');return;}const remaining=LIMITS.logBytes-control.logBytes,kept=chunk.subarray(0,Math.max(0,remaining));control.logBytes+=kept.length;
        if(kept.length){(which==='stdout'?stdout:stderr).push(kept);const handle=which==='stdout'?stdoutHandle:stderrHandle;writes=writes.then(async()=>{let offset=0;while(offset<kept.length){const result=await handle.write(kept,offset,kept.length-offset);if(!result.bytesWritten)throw new Error('short write');offset+=result.bytesWritten;}}).catch(()=>terminate('log_write_failed'));}
        if(chunk.length>remaining)terminate('log_limit');
      };
      child.stdout.on('data',(b:Buffer)=>capture('stdout',b));child.stderr.on('data',(b:Buffer)=>capture('stderr',b));child.once('error',()=>{failure||='spawn_failed';});
      child.once('close',async(code,signalName)=>{
        closed=true;if(settling||done)return;settling=true;clearTimeout(deadline);clearInterval(monitor);if(killTimer)clearTimeout(killTimer);if(drainTimer)clearTimeout(drainTimer);
        // Trusted executables keep descendants in this process group. This is not
        // isolation against a hostile child that deliberately calls setsid.
        // Reaped direct child is necessary but not sufficient: the group must be gone.
        if(groupExists()){signal('SIGKILL');const end=Date.now()+LIMITS.killGraceMs;while(groupExists()&&Date.now()<end)await new Promise(r=>setTimeout(r,25));if(groupExists()){unknown();return;}}
        await writes;if(scan)await scan;try{await scanTree(workRoot,LIMITS.workBytes,false);}catch{failure||='work_limit';}if(done)return;done=true;delete control.terminate;
        const out={stdout:Buffer.concat(stdout).toString('utf8'),stderr:Buffer.concat(stderr).toString('utf8')};
        if(failure||control.cancelRequested||code!==0)reject(new ApiError(422,control.cancelRequested?'cancelled':failure||'process_failed',control.cancelRequested?'Operation cancelled after process cleanup; partial artifacts remain quarantined.':failure==='timeout'?'Operation exceeded its wall-time limit.':`Executable failed (${failure||signalName||code}); retained logs contain the details.`,{stderr:Buffer.from(out.stderr).subarray(0,2048).toString('utf8'),stderrTruncated:Buffer.byteLength(out.stderr)>2048,exitCode:code,signal:signalName}));else resolve(out);
      });
      if(control.cancelRequested)terminate('cancelled');
    });
  } finally {await stdoutHandle.close();await stderrHandle.close();}
}
