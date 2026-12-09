/** A live child has sole ownership until its native cleanup receipt AND process exit.
 * HTTP/socket queues are bounded. Slow/disconnected browsers terminate the source,
 * rather than accumulating audio or pretending recorded output is live. */
import {spawn} from 'node:child_process';
import type {ServerResponse} from 'node:http';
import type {ExecutablePin,LiveNativeResult,LiveNativeError,LiveNativeReason,GraphEdgeLiveOperation,GraphEdgeLiveCommand,Artifact} from './contracts.ts';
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
const HEX=/^[0-9a-f]{16}$/;
const exact=(v:Record<string,unknown>,keys:string[])=>Object.keys(v).sort().join()===keys.sort().join();
const frame=(v:unknown)=>Number.isSafeInteger(v)&&Number(v)>=0;
export function validGraphLiveEvent(value:unknown,binding:{edgeNativeId:string;sourceNativeId:string;targetNativeId:string}):value is Record<string,unknown> {
 if(!value||typeof value!=='object'||Array.isArray(value))return false;const e=value as Record<string,unknown>;
 if(e.event==='ready')return exact(e,['event','profile','sample_rate','channels','block_frames','format','initial_only','selected_edge','backend','edge_id','source_state_id','target_state_id'])&&e.profile==='bugu.sme.ordinary-graph-edge-live/v1'&&e.sample_rate===48000&&e.channels===2&&e.block_frames===256&&e.format==='f32le'&&e.initial_only===false&&e.selected_edge===true&&e.backend==='null_callback'&&e.edge_id===binding.edgeNativeId&&e.source_state_id===binding.sourceNativeId&&e.target_state_id===binding.targetNativeId;
 if(e.event==='transition')return exact(e,['event','sequence','edge_id','terminal','frame'])&&e.sequence===1&&e.edge_id===binding.edgeNativeId&&['executed','cancelled_before_entry','unchanged'].includes(String(e.terminal))&&(e.frame===null||frame(e.frame))&&(e.terminal!=='executed'||e.frame!==null);
 if(e.event==='command_not_submitted')return exact(e,['event','sequence','edge_id','reason'])&&e.sequence===1&&e.edge_id===binding.edgeNativeId&&e.reason==='stopped_before_ticket';
 if(e.event==='settled')return exact(e,['event','sequence','edge_id','frame'])&&e.sequence===1&&e.edge_id===binding.edgeNativeId&&frame(e.frame);
 if(e.event==='start'||e.event==='stop')return exact(e,['event','terminal','frame'])&&['executed','cancelled_before_entry','unchanged'].includes(String(e.terminal))&&(e.frame===null||frame(e.frame))&&(e.terminal!=='executed'||e.frame!==null);
 if(e.event==='closed')return exact(e,['event','cleanup_complete','worker_joined','provider_live'])&&e.cleanup_complete===true&&e.worker_joined===true&&e.provider_live===0;
 if(e.event==='error')return typeof e.error==='string'&&e.error.length<=256&&(e.cleanup_complete===undefined||typeof e.cleanup_complete==='boolean')&&(e.custody_retained===undefined||typeof e.custody_retained==='boolean')&&Object.keys(e).every(k=>['event','error','cleanup_complete','custody_retained'].includes(k));
 return false;
}
export function graphLiveLabel(value:unknown):string {assert(typeof value==='string'&&Buffer.byteLength(value)>0&&Buffer.byteLength(value)<=255&&!/[\x00-\x1f\x7f]/.test(value),'invalid_graph_live_identity','Invalid authored graph identity.');return value;}
/** Exact compiler FNV-1a UTF-8 identity, subsequently matched to verified manifest. */
export function graphMusicId(label:string):string {let h=14695981039346656037n;for(const b of Buffer.from(label))h=BigInt.asUintN(64,(h^BigInt(b))*1099511628211n);const id=h.toString(16).padStart(16,'0');assert(HEX.test(id)&&h!==0n,'invalid_graph_live_identity','Invalid stable music identity.');return id;}
/** Ordinary V3 Builds carry route metadata even for the saved default route.
 * The source-bound current-artifact check remains mandatory at the caller. */
export function graphLiveBuildSeal(artifact:Artifact,evidence:{bundleSha256:string}|undefined):string {
 assert(artifact.draftAudition===undefined,'draft_audition_not_live','Current-draft audition audio cannot be used for Live.',409);
 assert(artifact.routeAudition?.schema==='bugu.sme.route-audition/v1'&&artifact.routeAudition.mode==='default','graph_live_build','Use a saved default-route Build, not a temporary route audition.',409);
 assert(evidence&&/^[a-f0-9]{64}$/.test(evidence.bundleSha256),'live_bundle_changed','The current V3 Build has no bound Live bundle identity.',409);
 return evidence.bundleSha256;
}
export class GraphEdgeControl {
 private send: (()=>Promise<void>)|null=null;private stopped=false;private failure=false;private flight:Promise<void>|null=null;private events:Promise<void>=Promise.resolve();private fingerprint:string|null=null;
 readonly view:GraphEdgeLiveOperation;readonly dir:string;private fail:()=>void;
 constructor(view:GraphEdgeLiveOperation,dir:string,fail:()=>void){this.view=view;this.dir=dir;this.fail=fail;}
 bind(send:()=>Promise<void>){this.send=send;}
 stop(){this.stopped=true;}
 private bad(){this.failure=true;this.stopped=true;if(this.view.command)this.view.command.status='unknown';this.fail();}
 async command(body:{requestId:string;instanceId:string;expectedRevision:number;artifactId:string;edgeId:string}):Promise<GraphEdgeLiveCommand>{
  const fp=JSON.stringify(body);if(this.view.command){assert(body.requestId===this.view.command.requestId&&fp===this.fingerprint,'graph_live_command_conflict','Only an exact retry of the single command is allowed.',409);if(this.flight)await this.flight;return {...this.view.command};}
  assert(!this.stopped&&this.send&&this.view.started,'graph_live_not_started','An executed Start and active stream are required.',409);
  assert(body.instanceId===this.view.instanceId&&body.expectedRevision===this.view.revision&&body.artifactId===this.view.artifactId&&body.edgeId===this.view.edgeId,'graph_live_command_stale','Command does not match the frozen Play identity.',409);
  this.fingerprint=fp;this.view.command={requestId:body.requestId,sequence:1,status:'intent'};
  this.flight=(async()=>{try{await writeFresh(path.join(this.dir,'graph-command-intent.json'),fp+'\n');if(this.stopped){await writeFresh(path.join(this.dir,'graph-command-not-sent.json'),JSON.stringify({...this.view.command,status:'cancelled-before-send'})+'\n');this.view.command!.status='cancelled-before-send';return;}await this.send!();if(this.view.command!.status==='intent')this.view.command!.status='sent';}catch(e){this.bad();throw e;}})();await this.flight;return {...this.view.command};
 }
 observe(e:Record<string,unknown>){
  if(e.event==='start'&&e.terminal==='executed')this.view.started=true;
  if(e.event==='stop'||e.event==='closed'||e.event==='error')this.stopped=true;
  if(e.event==='transition'||e.event==='settled'||e.event==='command_not_submitted'){
   if(!this.view.command||this.view.command.status==='cancelled-before-send'){this.bad();return;}
   this.events=this.events.then(async()=>{if(this.failure)return;const update=e.event==='command_not_submitted'?{status:'not-submitted' as const}:e.event==='transition'?{status:'terminal' as const,terminal:String(e.terminal),frame:e.frame as number|null}:{status:'settled' as const,settledFrame:Number(e.frame)};await writeFresh(path.join(this.dir,`graph-command-${e.event}.json`),JSON.stringify({...this.view.command,...update})+'\n');if(!this.failure)Object.assign(this.view.command!,update);}).catch(()=>this.bad());
  }
 }
 async finish():Promise<boolean>{this.stopped=true;try{await this.flight;}catch{this.bad();}await this.events;const c=this.view.command;if(c&&(c.status==='intent'||c.status==='sent'||c.status==='unknown'))this.bad();return !this.failure;}
}
export interface LiveResult extends LiveNativeResult {events:unknown[]}
import {nativeErrorNames,unresolvedLiveCustody,requireLiveOutcome} from './live.ts';
export {unresolvedLiveCustody,requireLiveOutcome};
export async function streamGraphEdgeLive(pin:ExecutablePin,bundle:string,dir:string,res:ServerResponse,signal:AbortSignal,control:GraphEdgeControl,durationMs=120_000):Promise<LiveResult> {
  // Internal callers may shorten the deadline, never extend the production cap.
  if(!Number.isSafeInteger(durationMs)||durationMs<1||durationMs>120_000)throw new Error('Invalid live duration');
  await verifyExecutable(pin);
  if(signal.aborted||res.destroyed) {res.destroy();return {nativeStarted:false,nativeClosed:false,cleanupComplete:false,playbackSucceeded:false,processReaped:false,receiptValid:false,reason:'cancelled_before_spawn',exitCode:null,exitSignal:null,bytes:0,nativeErrors:[],events:[]};}
  return await new Promise<LiveResult>(resolve=>{
    const child=spawn(pin.path,['--bundle',bundle,'--edge',control.view.edgeNativeId],{cwd:dir,shell:false,detached:true,stdio:['pipe','pipe','pipe'],env:{PATH:'/usr/bin:/bin',LANG:'C',LC_ALL:'C',TZ:'UTC',HOME:dir,TMPDIR:dir}});
    let reason:LiveNativeReason='stream_complete',stopping=false,done=false,log='',bytes=0,receiptValid=true;const rate=new PcmRateBudget();
    let killTimer:ReturnType<typeof setTimeout>|undefined,hardTimer:ReturnType<typeof setTimeout>|undefined,unknownTimer:ReturnType<typeof setTimeout>|undefined;
    const events:unknown[]=[];
    function signalGroup(sig:NodeJS.Signals){if(child.pid)try{process.kill(-child.pid,sig);}catch{}}
    function groupExists(){if(!child.pid)return false;try{process.kill(-child.pid,0);return true;}catch(e){return (e as NodeJS.ErrnoException).code!=='ESRCH';}}
    async function finish(reaped:boolean,code:number|null,exitSignal:string|null=null){
      if(done)return;done=true;control.stop();if(!await control.finish()){receiptValid=false;reason='receipt_write_failed';}clearTimeout(deadline);clearTimeout(killTimer);clearTimeout(hardTimer);clearTimeout(unknownTimer);signal.removeEventListener('abort',aborted);res.off('close',disconnected);
      const nativeClosed=events.some((e:any)=>e.event==='closed'&&e.cleanup_complete===true&&e.worker_joined===true&&e.provider_live===0);
      const cleanup=nativeClosed&&!events.some((e:any)=>e.cleanup_complete===false||e.custody_retained===true);
      if(partial.length){receiptValid=false;if(reason==='stream_complete')reason='incomplete_receipt';}
      if(code!==0&&reason==='stream_complete')reason='native_failed';
      if(['stream_complete','duration_limit'].includes(reason)&&control.view.command?.terminal==='executed'&&control.view.command.status!=='settled'){receiptValid=false;reason='incomplete_receipt';}
      const playbackSucceeded=receiptValid&&code===0&&partial.length===0&&bytes%2048===0&&['stream_complete','cancelled','browser_disconnected','server_shutdown','duration_limit'].includes(reason)&&events.some((e:any)=>e.event==='start'&&e.terminal==='executed')&&!events.some((e:any)=>e.event==='error');
      const result:LiveResult={nativeStarted:Boolean(child.pid),nativeClosed,cleanupComplete:cleanup,playbackSucceeded,processReaped:reaped,receiptValid,reason,exitCode:code,exitSignal,bytes,nativeErrors:nativeErrorNames(events),events};
      try{await writeFresh(path.join(dir,'native.stderr.log'),log);await writeFresh(path.join(dir,'live-receipt.json'),JSON.stringify(result)+'\n');}catch{result.reason='receipt_write_failed';}
      if(!res.destroyed){if(result.cleanupComplete&&reaped&&result.playbackSucceeded&&receiptValid&&result.reason!=='receipt_write_failed')res.end();else res.destroy();}
      resolve(result);
    }
    function stop(why:LiveNativeReason){
      if(stopping||done)return;stopping=true;control.stop();reason=why;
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
    control.bind(()=>new Promise<void>((ok,bad)=>{if(stopping||done||child.stdin.destroyed){bad(new Error('Graph Live stdin closed'));return;}child.stdin.write('transition 1\n',error=>error?bad(error):ok());}));
    child.stdin.on('error',()=>stop('stdin_failed'));
    child.once('error',()=>{reason='spawn_failed';});
    function packet(kind:number,payload:Buffer){
      if(!forwarding()||res.destroyed)return;
      const head=Buffer.alloc(5);head[0]=kind;head.writeUInt32LE(payload.length,1);
      if(res.writableLength+payload.length+5>65536){transportFailure('browser_backpressure');return;}
      if(!res.headersSent)res.writeHead(200,{'Content-Type':'application/x-bugu-graph-edge-live-v1','X-Bugu-Audio-Output':'browser'});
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
      let index;while((index=partial.indexOf('\n'))>=0){const line=partial.slice(0,index);partial=partial.slice(index+1);try{const event:unknown=JSON.parse(line);if(!validGraphLiveEvent(event,control.view)){transportFailure('invalid_receipt');continue;}if(events.length>=64){transportFailure('event_limit');break;}
        const duplicate=event.event!=='error'&&events.some((e:any)=>e.event===event.event);
        const startEvent=events.find((e:any)=>e.event==='start'&&e.terminal==='executed') as any;
        const offGrid=event.event==='transition'&&event.terminal==='executed'&&(!startEvent||Number(event.frame)<Number(startEvent.frame)+96000||(Number(event.frame)-Number(startEvent.frame)-96000)%384000!==0);
        const notSubmittedOrder=event.event==='command_not_submitted'&&(!control.view.command||!startEvent||events.some((e:any)=>['transition','settled'].includes(e.event)));
        const badGraphOrder=offGrid||notSubmittedOrder||event.event==='transition'&&events.some((e:any)=>e.event==='command_not_submitted')||event.event==='transition'&&(!control.view.command||!events.some((e:any)=>e.event==='start'&&e.terminal==='executed')||events.some((e:any)=>e.event==='stop'))||event.event==='settled'&&(!events.some((e:any)=>e.event==='transition'&&e.terminal==='executed'&&Number(event.frame)>=Number(e.frame)+6000)||events.some((e:any)=>e.event==='stop'));
        const badOrder=badGraphOrder||event.event==='stop'&&!events.some((e:any)=>e.event==='start')||event.event==='start'&&!events.some((e:any)=>e.event==='ready')||event.event!=='error'&&events.some((e:any)=>e.event==='closed');
        if(duplicate||badOrder){transportFailure('invalid_event_order');continue;}
        events.push(event);control.observe(event);packet(2,Buffer.from(line));}catch{transportFailure('invalid_receipt');}}
    });
    child.once('close',(code,exitSignal)=>{
      if(groupExists()){signalGroup('SIGKILL');reason='process_group_retained';void finish(false,code,exitSignal);}
      else void finish(true,code,exitSignal);
    });
    if(signal.aborted||res.destroyed)stop('browser_disconnected');
  });
}
