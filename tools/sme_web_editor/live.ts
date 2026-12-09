/** A live child has sole ownership until its native cleanup receipt AND process exit.
 * HTTP/socket queues are bounded. Slow/disconnected browsers terminate the source,
 * rather than accumulating audio or pretending recorded output is live. */
import {spawn} from 'node:child_process';
import type {ServerResponse} from 'node:http';
import type {ExecutablePin,LiveNativeResult,LiveNativeError,LiveNativeReason} from './contracts.ts';
import {verifyExecutable} from './runner.ts';
import {writeFresh,ApiError,assert} from './safety.ts';
import path from 'node:path';
/** A true token bucket: idle time never accumulates more than 64 KiB credit. */
export class PcmRateBudget {
  private credit=65536;
  private previous:number|null=null;
  allow(bytes:number,now:number):boolean{
    if(this.previous!==null)this.credit=Math.min(65536,this.credit+Math.max(0,now-this.previous)*384);
    this.previous=now;
    if(bytes>this.credit)return false;
    this.credit-=bytes;return true;
  }
}
export function validLiveEvent(value:unknown):value is Record<string,unknown> {
  if(value===null||typeof value!=='object'||Array.isArray(value))return false;
  const e=value as Record<string,unknown>;
  if(e.event==='ready')return e.sample_rate===48000&&e.channels===2&&e.block_frames===256&&e.format==='f32le'&&e.initial_only===true&&e.backend==='null_callback';
  if(e.event==='start'||e.event==='stop')return ['executed','cancelled_before_entry','unchanged'].includes(String(e.terminal))&&(e.frame===null||Number.isSafeInteger(e.frame)&&Number(e.frame)>=0)&&(e.terminal!=='executed'||e.frame!==null);
  if(e.event==='closed')return e.cleanup_complete===true&&e.worker_joined===true&&e.provider_live===0;
  if(e.event==='error')return typeof e.error==='string'&&e.error.length<=256&&(e.cleanup_complete===undefined||typeof e.cleanup_complete==='boolean')&&(e.custody_retained===undefined||typeof e.custody_retained==='boolean');
  return false;
}
export interface LiveResult extends LiveNativeResult {events:unknown[]}
const KNOWN_NATIVE_ERRORS:readonly LiveNativeError[]=['PipeConfiguration','PcmTapIncomplete','OutputBackpressure','CloseTimeout','CleanupIncomplete','PrepareTimeout','LoadFailed','StopTimeout','LiveRuntimeFailure','CleanupUncertain'];
export function nativeErrorNames(events:unknown[]):LiveNativeError[]{
  // Unknown native text stays in the bounded raw log, never becomes UI copy.
  return [...new Set(events.filter((e:any)=>e?.event==='error').map((e:any)=>KNOWN_NATIVE_ERRORS.includes(e.error)?e.error as LiveNativeError:'UnknownNativeError' as const))].slice(0,8);
}
export function unresolvedLiveCustody(result:LiveNativeResult):boolean {
  return result.nativeStarted&&(!result.cleanupComplete||!result.nativeClosed||!result.processReaped||!result.receiptValid)||result.reason==='receipt_write_failed';
}
/** Faults outrank a concurrent Stop. Cancellation cannot turn failed native work
 * into success, but early Stop need not have an executed Start to cancel. */
export function requireLiveOutcome(result:LiveResult,cancelRequested:boolean):void {
  if(unresolvedLiveCustody(result))throw new ApiError(503,'custody_unknown','Live cleanup or evidence persistence is unresolved. Admission remains locked.');
  const executedStart=result.events.some((e:any)=>e.event==='start'&&e.terminal==='executed');
  const cleanNative=result.nativeStarted&&result.exitCode===0&&result.exitSignal===null&&result.nativeErrors.length===0&&!result.events.some((e:any)=>e.event==='error')&&result.bytes%2048===0&&['stream_complete','cancelled','browser_disconnected','server_shutdown','duration_limit'].includes(result.reason);
  const beforeSpawn=!result.nativeStarted&&result.reason==='cancelled_before_spawn'&&result.bytes===0&&result.events.length===0&&result.nativeErrors.length===0&&result.exitCode===null&&result.exitSignal===null;
  // Native play() can return during preparation or before queuing Start, so a
  // clean stop may contain no Start event. Only an actual supervisor stop reason
  // qualifies; missing Start on natural completion remains a failed run.
  const beforeStart=cleanNative&&!executedStart&&['cancelled','browser_disconnected','server_shutdown'].includes(result.reason);
  assert(cleanNative&&executedStart&&result.playbackSucceeded||cancelRequested&&(beforeSpawn||beforeStart),'live_failed','The native Live run did not complete successfully. Its bounded native result and raw logs are retained.',422);
  if(cancelRequested)throw new ApiError(409,'cancelled',beforeSpawn?'Live was cancelled before a native process started.':!executedStart?'Live was cancelled before an executed Start; native cleanup and process exit were confirmed.':'Live stopped after native cleanup and process exit were confirmed.');
}
export async function streamLive(pin:ExecutablePin,bundle:string,dir:string,res:ServerResponse,signal:AbortSignal,durationMs=120_000):Promise<LiveResult> {
  // Internal callers may shorten the deadline, never extend the production cap.
  if(!Number.isSafeInteger(durationMs)||durationMs<1||durationMs>120_000)throw new Error('Invalid live duration');
  await verifyExecutable(pin);
  if(signal.aborted||res.destroyed) {res.destroy();return {nativeStarted:false,nativeClosed:false,cleanupComplete:false,playbackSucceeded:false,processReaped:false,receiptValid:false,reason:'cancelled_before_spawn',exitCode:null,exitSignal:null,bytes:0,nativeErrors:[],events:[]};}
  return await new Promise<LiveResult>(resolve=>{
    const child=spawn(pin.path,['--bundle',bundle],{cwd:dir,shell:false,detached:true,stdio:['pipe','pipe','pipe'],env:{PATH:'/usr/bin:/bin',LANG:'C',LC_ALL:'C',TZ:'UTC',HOME:dir,TMPDIR:dir}});
    let reason:LiveNativeReason='stream_complete',stopping=false,done=false,log='',bytes=0,receiptValid=true;const rate=new PcmRateBudget();
    let killTimer:ReturnType<typeof setTimeout>|undefined,hardTimer:ReturnType<typeof setTimeout>|undefined,unknownTimer:ReturnType<typeof setTimeout>|undefined;
    const events:unknown[]=[];
    function signalGroup(sig:NodeJS.Signals){if(child.pid)try{process.kill(-child.pid,sig);}catch{}}
    function groupExists(){if(!child.pid)return false;try{process.kill(-child.pid,0);return true;}catch(e){return (e as NodeJS.ErrnoException).code!=='ESRCH';}}
    async function finish(reaped:boolean,code:number|null,exitSignal:string|null=null){
      if(done)return;done=true;clearTimeout(deadline);clearTimeout(killTimer);clearTimeout(hardTimer);clearTimeout(unknownTimer);signal.removeEventListener('abort',aborted);res.off('close',disconnected);
      const nativeClosed=events.some((e:any)=>e.event==='closed'&&e.cleanup_complete===true&&e.worker_joined===true&&e.provider_live===0);
      const cleanup=nativeClosed&&!events.some((e:any)=>e.cleanup_complete===false||e.custody_retained===true);
      if(partial.length){receiptValid=false;if(reason==='stream_complete')reason='incomplete_receipt';}
      if(code!==0&&reason==='stream_complete')reason='native_failed';
      const playbackSucceeded=receiptValid&&code===0&&partial.length===0&&bytes%2048===0&&['stream_complete','cancelled','browser_disconnected','server_shutdown','duration_limit'].includes(reason)&&events.some((e:any)=>e.event==='start'&&e.terminal==='executed')&&!events.some((e:any)=>e.event==='error');
      const result:LiveResult={nativeStarted:Boolean(child.pid),nativeClosed,cleanupComplete:cleanup,playbackSucceeded,processReaped:reaped,receiptValid,reason,exitCode:code,exitSignal,bytes,nativeErrors:nativeErrorNames(events),events};
      try{await writeFresh(path.join(dir,'native.stderr.log'),log);await writeFresh(path.join(dir,'live-receipt.json'),JSON.stringify(result)+'\n');}catch{result.reason='receipt_write_failed';}
      if(!res.destroyed){if(result.cleanupComplete&&reaped&&result.playbackSucceeded&&receiptValid&&result.reason!=='receipt_write_failed')res.end();else res.destroy();}
      resolve(result);
    }
    function stop(why:LiveNativeReason){
      if(stopping||done)return;stopping=true;reason=why;
      // EOF is the documented native safe-close command. Continue draining PCM
      // while native Stop/Close completes so shutdown never waits on this pipe.
      child.stdin.end();
      killTimer=setTimeout(()=>{signalGroup('SIGTERM');hardTimer=setTimeout(()=>{signalGroup('SIGKILL');unknownTimer=setTimeout(()=>{child.stdout.destroy();child.stderr.destroy();void finish(false,null);},1000);},1000);},32_000);
    }
    const aborted=()=>stop(signal.reason==='browser_disconnected'?'browser_disconnected':signal.reason==='cancelled'?'cancelled':'server_shutdown'),disconnected=()=>stop('browser_disconnected');
    signal.addEventListener('abort',aborted,{once:true});res.once('close',disconnected);
    const deadline=setTimeout(()=>stop('duration_limit'),durationMs);
    const forwarding=()=>!stopping||reason==='duration_limit'||reason==='server_shutdown'||reason==='cancelled';
    function transportFailure(why:LiveNativeReason){
      if(['invalid_receipt','invalid_event_order','receipt_limit','event_limit'].includes(why))receiptValid=false;
      // A fatal tail error overrides graceful stopping, never an earlier failure.
      const replace=!stopping||reason==='duration_limit'||reason==='server_shutdown'||reason==='cancelled';
      stop(why);if(replace)reason=why;res.destroy();
    }
    child.stdin.on('error',()=>stop('stdin_failed'));
    child.once('error',()=>{reason='spawn_failed';});
    function packet(kind:number,payload:Buffer){
      if(!forwarding()||res.destroyed)return;
      const head=Buffer.alloc(5);head[0]=kind;head.writeUInt32LE(payload.length,1);
      if(res.writableLength+payload.length+5>65536){transportFailure('browser_backpressure');return;}
      if(!res.headersSent)res.writeHead(200,{'Content-Type':'application/x-bugu-live-v1','X-Bugu-Audio-Output':'browser'});
      res.cork();const accepted=res.write(head)&&res.write(payload);res.uncork();
      if(!accepted){transportFailure('browser_backpressure');}
    }
    child.stdout.on('data',(chunk:Buffer)=>{
      bytes+=chunk.length;
      if(forwarding()&&!rate.allow(chunk.length,performance.now())){transportFailure('pcm_rate_limit');return;}
      if(bytes>48_000*8*122){transportFailure('pcm_limit');return;}
      for(let at=0;at<chunk.length;at+=8192)packet(1,chunk.subarray(at,at+8192));
    });
    let partial='';
    child.stderr.on('data',(chunk:Buffer)=>{
      if(Buffer.byteLength(log)+chunk.length>65536){transportFailure('receipt_limit');return;}
      log+=chunk.toString('utf8');partial+=chunk.toString('utf8');
      let index;while((index=partial.indexOf('\n'))>=0){const line=partial.slice(0,index);partial=partial.slice(index+1);try{const event:unknown=JSON.parse(line);if(!validLiveEvent(event)){transportFailure('invalid_receipt');continue;}if(events.length>=64){transportFailure('event_limit');break;}
        const duplicate=event.event!=='error'&&events.some((e:any)=>e.event===event.event);
        const badOrder=event.event==='stop'&&!events.some((e:any)=>e.event==='start')||event.event==='start'&&!events.some((e:any)=>e.event==='ready')||event.event!=='error'&&events.some((e:any)=>e.event==='closed');
        if(duplicate||badOrder){transportFailure('invalid_event_order');continue;}
        events.push(event);packet(2,Buffer.from(line));}catch{transportFailure('invalid_receipt');}}
    });
    child.once('close',(code,exitSignal)=>{
      if(groupExists()){signalGroup('SIGKILL');reason='process_group_retained';void finish(false,code,exitSignal);}
      else void finish(true,code,exitSignal);
    });
    if(signal.aborted||res.destroyed)stop('browser_disconnected');
  });
}
