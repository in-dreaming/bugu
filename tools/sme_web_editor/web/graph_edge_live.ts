import type { OperationSnapshot } from '../contracts.ts';

export interface GraphEdgeLiveIdentity {
  schema: 'bugu.sme.browser-graph-edge-live-owner/v1';
  sessionId: string; revision: number; artifactId: string; instanceId: string; requestId: string;
  operationId: string | null; streamIssued: boolean; edgeId: string; commandRequestId: string | null;
}
type NativeBinding={edgeNativeId:string;sourceNativeId:string;targetNativeId:string};
const exact=(v:Record<string,unknown>,keys:string[])=>Object.keys(v).sort().join()===keys.sort().join();
const frame=(v:unknown)=>Number.isSafeInteger(v)&&Number(v)>=0;
function validEvent(e:Record<string,unknown>,b:NativeBinding):boolean {
 if(e.event==='ready')return exact(e,['event','profile','sample_rate','channels','block_frames','format','initial_only','selected_edge','backend','edge_id','source_state_id','target_state_id'])&&e.profile==='bugu.sme.ordinary-graph-edge-live/v1'&&e.sample_rate===48000&&e.channels===2&&e.block_frames===256&&e.format==='f32le'&&e.initial_only===false&&e.selected_edge===true&&e.backend==='null_callback'&&e.edge_id===b.edgeNativeId&&e.source_state_id===b.sourceNativeId&&e.target_state_id===b.targetNativeId;
 if(e.event==='transition')return exact(e,['event','sequence','edge_id','terminal','frame'])&&e.sequence===1&&e.edge_id===b.edgeNativeId&&['executed','cancelled_before_entry','unchanged'].includes(String(e.terminal))&&(e.frame===null||frame(e.frame))&&(e.terminal!=='executed'||e.frame!==null);
 if(e.event==='command_not_submitted')return exact(e,['event','sequence','edge_id','reason'])&&e.sequence===1&&e.edge_id===b.edgeNativeId&&e.reason==='stopped_before_ticket';
 if(e.event==='settled')return exact(e,['event','sequence','edge_id','frame'])&&e.sequence===1&&e.edge_id===b.edgeNativeId&&frame(e.frame);
 if(e.event==='start'||e.event==='stop')return exact(e,['event','terminal','frame'])&&['executed','cancelled_before_entry','unchanged'].includes(String(e.terminal))&&(e.frame===null||frame(e.frame))&&(e.terminal!=='executed'||e.frame!==null);
 if(e.event==='closed')return exact(e,['event','cleanup_complete','worker_joined','provider_live'])&&e.cleanup_complete===true&&e.worker_joined===true&&e.provider_live===0;
 if(e.event==='error')return typeof e.error==='string'&&e.error.length<=256&&Object.keys(e).every(k=>['event','error','cleanup_complete','custody_retained'].includes(k));
 return false;
}
type GraphEdgeLiveAttempt = {
  identity: GraphEdgeLiveIdentity; token: string; mayStartStream: boolean; stopRequested: boolean;
  admissionSent: boolean; admissionPending: boolean; controls: Set<() => void>; localDone: boolean; closed: OperationSnapshot | null;
  issue: string | null; cancelConfirmed: boolean; cancelling: Promise<void> | null; checking: Promise<void> | null; teardown: Promise<void> | null;
};
// Default WebAudio render quantum at the required48kHz output rate.
const RENDER_QUANTUM_SECONDS = 128 / 48000;
// Allow one quantum crossing during submission and retain one full quantum
// afterward plus1ms margin. This does not increase the scheduled queue budget.
const MIN_START_AHEAD_SECONDS = 2 * RENDER_QUANTUM_SECONDS + .001;
// The previous startup watchdog allowed 45s without data. Bound control replies
// (including JSON bodies) independently; elapsed time never proves release.
const CONTROL_REPLY_DEADLINE_MS = 45000;
/** Browser audio and a separate durable server owner. Silence is not closure. */
export class GraphEdgeLivePlayer {
  private context: AudioContext | null = null;
  private abort: AbortController | null = null;
  private generation = 0;
  private watchdog: ReturnType<typeof setInterval> | null = null;
  private sources = new Map<AudioBufferSourceNode, number>();
  private owner: GraphEdgeLiveAttempt | null = null;
  private unknown = false;
  submittedFrames = 0;
  private nativeBinding:NativeBinding|null=null;
  private started=false;
  private transitionPhase:'idle'|'pending'|'executed'|'settled'|'not-executed'|'unknown'='idle';
  get canTransition():boolean{return Boolean(this.owner&&!this.owner.stopRequested&&this.started&&this.nativeBinding&&!this.owner.identity.commandRequestId&&this.transitionPhase==='idle');}
  get transitionStatus():string{return this.transitionPhase;}
  async transition():Promise<void>{
    const owner=this.owner;if(!owner||!this.canTransition)return;
    const id=owner.identity;id.commandRequestId=crypto.randomUUID();this.transitionPhase='pending';this.publish();
    this.report(owner,'单次切换请求处理中；接受请求不等于执行，executed 不等于 settled。');
    const abort=new AbortController();
    try{
      const result=await this.boundedControl(owner,(async()=>{const response=await fetch(`/api/operations/${encodeURIComponent(id.operationId!)}/graph-edge-live-command`,{method:'POST',headers:{'Content-Type':'application/json','X-Bugu-Token':owner.token},body:JSON.stringify({requestId:id.commandRequestId,instanceId:id.instanceId,expectedRevision:id.revision,artifactId:id.artifactId,edgeId:id.edgeId}),signal:abort.signal});const value=await response.json();if(!response.ok)throw new Error(`单次切换请求未确认 (${response.status})`);return value;})(),abort);
      if(this.owner!==owner||owner.stopRequested)return;
      if(!result||result.requestId!==id.commandRequestId||result.sequence!==1||!['intent','sent','terminal','settled','cancelled-before-send','not-submitted','unknown'].includes(result.status))throw new Error('切换回执身份不一致');
      // Only stream-native receipts establish executed/settled in this playback.
      if(result.status==='not-submitted'||result.status==='cancelled-before-send'){this.transitionPhase='not-executed';throw new Error('已停止，转场未提交；不是已执行或已完成切换。');}
      if(result.status==='unknown')throw new Error('切换未获明确执行结果');
    }catch(error){if(this.owner===owner&&!owner.stopRequested){this.transitionPhase='unknown';owner.issue=this.errorText(error);this.stop();}}
    finally{if(this.owner===owner)this.publish();}
  }

  private status: (message: string) => void;
  private changed: (identity: GraphEdgeLiveIdentity | null) => void;
  constructor(status: (message: string) => void, changed: (identity: GraphEdgeLiveIdentity | null) => void = () => {}) { this.status=status;this.changed=changed; }
  get active(): boolean { return this.owner !== null; }
  get canStop(): boolean { return Boolean(this.owner && (!this.owner.stopRequested || (this.owner.identity.operationId && !this.owner.cancelConfirmed && !this.owner.cancelling))); }
  get canRecheck(): boolean { return Boolean(this.owner && this.unknown && !this.owner.checking && !this.owner.admissionPending); }
  get identity(): GraphEdgeLiveIdentity | null { return this.owner ? { ...this.owner.identity } : null; }
  private publish(): void { this.changed(this.identity); }
  private report(owner: GraphEdgeLiveAttempt, message: string): void { if(this.owner === owner)this.status(message); }
  private releaseElapsed(context: AudioContext): void {
    // Audio time and main-thread ended-event delivery are different clocks.
    // A delayed ended task must not retain already-consumed queue capacity.
    for (const [source, end] of this.sources) if (end <= context.currentTime) {
      this.sources.delete(source); source.onended = null; source.disconnect();
    }
  }
  private teardown(owner: GraphEdgeLiveAttempt): Promise<void> {
    if(owner.teardown)return owner.teardown;
    ++this.generation;
    if(this.watchdog!==null)clearInterval(this.watchdog);this.watchdog=null;
    this.abort?.abort(); this.abort = null;
    for (const source of this.sources.keys()) { source.onended=null; try { source.stop(); } catch {} source.disconnect(); }
    this.sources.clear();
    const context = this.context;
    if(context)context.onstatechange=null;
    // Sources are disconnected synchronously. Do not release the identity until
    // close resolves too; context.close can fail or remain pending independently.
    owner.teardown=(async()=>{
      try { if(context)await context.close(); if(this.context===context)this.context=null;owner.localDone=true; }
      catch { owner.issue='浏览器音频上下文关闭尚未确认';owner.localDone=false;owner.teardown=null; }
      this.tryFinish(owner);
    })();
    return owner.teardown;
  }
  stop(): void {
    const owner=this.owner;if(!owner)return;
    owner.stopRequested=true;owner.mayStartStream=false;
    void this.teardown(owner);
    this.report(owner, owner.identity.streamIssued ? '浏览器已静音；正在核对持久回执、原生清理和进程回收。' : '浏览器已静音，未请求音频流；正在确认预约释放。');
    this.publish();
    // Do not abort admission: its response may be the only way to learn the ID.
    if(owner.identity.operationId)void this.checkClosure(owner,true);
  }
  restore(value: unknown, token: string): boolean {
    if(this.owner)return false;
    const saved=value as GraphEdgeLiveIdentity;
    if(!saved||saved.schema!=='bugu.sme.browser-graph-edge-live-owner/v1'||!['sessionId','artifactId','instanceId','requestId','edgeId'].every(key=>typeof saved[key as keyof GraphEdgeLiveIdentity]==='string'&&String(saved[key as keyof GraphEdgeLiveIdentity]).length>0)
      ||!Number.isSafeInteger(saved.revision)||saved.revision<0||(saved.operationId!==null&&typeof saved.operationId!=='string')||typeof saved.streamIssued!=='boolean'||(saved.commandRequestId!==null&&typeof saved.commandRequestId!=='string'))return false;
    this.started=false;this.nativeBinding=null;this.transitionPhase=saved.commandRequestId?'unknown':'idle';this.owner=this.makeOwner({...saved},token);this.owner.mayStartStream=false;this.owner.stopRequested=true;this.owner.localDone=true;this.unknown=true;
    this.status('已保留上次实时操作身份，未自动播放。请重新检查关闭结果；确认前不会开始新操作。');this.publish();return true;
  }
  private makeOwner(identity: GraphEdgeLiveIdentity, token: string): GraphEdgeLiveAttempt {
    return {identity,token,mayStartStream:false,stopRequested:false,admissionSent:false,admissionPending:false,controls:new Set(),localDone:false,closed:null,issue:null,cancelConfirmed:false,cancelling:null,checking:null,teardown:null};
  }
  async recheck(instanceId: string | null): Promise<void> {
    const owner=this.owner;if(!owner||owner.checking||owner.admissionPending)return;
    owner.mayStartStream=false;owner.stopRequested=true;
    if(!owner.identity.operationId){
      if(instanceId!==owner.identity.instanceId){this.markUnknown(owner,'服务实例已改变或无法确认；保留原请求，不能重发预约');return;}
      try { await this.admit(owner); }
      catch(error){this.markUnknown(owner,this.errorText(error));return;}
      // Reconciliation learns an identity, never permission to consume audio.
      await this.checkClosure(owner,true);
    }else await this.checkClosure(owner,false);
  }
  private errorText(error: unknown): string { return error instanceof Error?error.message:'实时操作结果无法确认'; }
  private markUnknown(owner: GraphEdgeLiveAttempt, message: string): void {
    if(this.owner!==owner)return;this.unknown=true;owner.mayStartStream=false;
    this.report(owner,`${message}。浏览器不会自动重播；关闭结果未知，操作仍锁定，请重新检查。`);this.publish();
  }
  private boundedControl<T>(owner: GraphEdgeLiveAttempt, request: Promise<T>, abort: AbortController): Promise<T> {
    const started=performance.now();
    return new Promise((resolve,reject)=>{
      let settled=false;
      const finish=(error: unknown, value?: T)=>{
        if(settled)return;settled=true;clearInterval(timer);owner.controls.delete(retire);
        if(error){abort.abort();reject(error);}else resolve(value as T);
      };
      const retire=()=>{abort.abort();finish(new Error('原实时操作已经结束，忽略过期控制响应'));};
      const expired=()=>{abort.abort();finish(new Error('实时控制请求超时，结果尚未确认'));};
      const timer=setInterval(()=>{
        if(performance.now()-started>=CONTROL_REPLY_DEADLINE_MS)expired();
      },250);
      owner.controls.add(retire);
      request.then(value=>{if(performance.now()-started>=CONTROL_REPLY_DEADLINE_MS)expired();else finish(null,value);},error=>finish(error));
    });
  }
  private async admit(owner: GraphEdgeLiveAttempt): Promise<void> {
    const identity=owner.identity;owner.admissionPending=true;owner.admissionSent=true;this.publish();
    let noLongerPlayable=false;const abort=new AbortController();
    const request=(async()=>{
      const response=await fetch(`/api/sessions/${encodeURIComponent(identity.sessionId)}/graph-edge-live`,{method:'POST',headers:{'Content-Type':'application/json','X-Bugu-Token':owner.token},body:JSON.stringify({expectedRevision:identity.revision,requestId:identity.requestId,instanceId:identity.instanceId,edgeId:identity.edgeId}),signal:abort.signal});
      if(!response.ok)throw new Error(`实时预约未确认 (${response.status})`);
      const result=await response.json();
      if(this.owner!==owner)return;
      if(typeof result.operationId!=='string'||!result.operationId||result.instanceId!==identity.instanceId||(identity.operationId!==null&&identity.operationId!==result.operationId))throw new Error('实时预约返回身份不一致');
      identity.operationId=result.operationId;this.publish();
      // A timed-out request can still return. It may recover its exact ID, but
      // only to cancel/observe, never to resume the original click's stream.
      if(noLongerPlayable||!owner.mayStartStream)void this.checkClosure(owner,true);
    })();
    try { await this.boundedControl(owner,request,abort); }
    catch(error){noLongerPlayable=true;owner.mayStartStream=false;throw error;}
    finally{owner.admissionPending=false;this.publish();}
  }
  private matchingReceipt(owner: GraphEdgeLiveAttempt, result: OperationSnapshot): boolean {
    const identity=owner.identity, binding=result.graphLive;
    return result.id===identity.operationId&&result.kind==='graph-edge-live'&&result.sessionId===identity.sessionId
      &&binding?.schema==='bugu.sme.graph-edge-live-operation/v1'&&binding.requestId===identity.requestId&&binding.instanceId===identity.instanceId
      &&binding.revision===identity.revision&&binding.artifactId===identity.artifactId&&binding.edgeId===identity.edgeId;
  }
  private tryFinish(owner: GraphEdgeLiveAttempt): void {
    if(this.owner!==owner||!owner.localDone||!owner.closed)return;
    const result=owner.closed,native=result.graphLive!.native;
    this.owner=null;this.unknown=false;
    for(const retire of [...owner.controls])retire();
    const cleanup=native?.nativeStarted?'原生清理与进程回收已确认':'原生音频未启动，预约已释放';
    const outcome=`${owner.stopRequested?'浏览器输出已停止；':''}${result.status==='succeeded'?'服务端实时操作已完成':result.status==='cancelled'?'实时操作已停止':'实时操作未成功'}`;
    this.status(`${owner.issue?`${owner.issue}。`:''}${outcome}；持久回执已确认，${cleanup}。浏览器 WebAudio 共接收 ${this.submittedFrames} 帧。`);
    this.publish();
  }
  private sendCancel(owner: GraphEdgeLiveAttempt): Promise<void> {
    if(owner.cancelConfirmed||owner.cancelling||!owner.identity.operationId)return owner.cancelling||Promise.resolve();
    owner.cancelling=Promise.resolve().then(async()=>{
      try {
        const abort=new AbortController();
        owner.cancelConfirmed=await this.boundedControl(owner,(async()=>{
          const response=await fetch(`/api/operations/${encodeURIComponent(owner.identity.operationId!)}/cancel`,{method:'POST',headers:{'Content-Type':'application/json','X-Bugu-Token':owner.token},body:'{}',keepalive:true,signal:abort.signal});
          await response.json();return response.ok;
        })(),abort);
      }catch { /* Unknown cancellation can be retried explicitly; it is never closure. */ }
    }).finally(()=>{owner.cancelling=null;if(this.owner===owner)this.publish();});
    this.publish();return owner.cancelling;
  }
  private async checkClosure(owner: GraphEdgeLiveAttempt, cancel: boolean): Promise<void> {
    if(this.owner!==owner||!owner.identity.operationId)return;
    if(cancel)void this.sendCancel(owner);
    if(owner.checking)return owner.checking;
    const run=async()=>{
      this.unknown=false;
      try {
        for(let attempt=0;attempt<20&&this.owner===owner;attempt++){
          const abort=new AbortController();
          const result=await this.boundedControl(owner,(async()=>{
            const response=await fetch(`/api/operations/${encodeURIComponent(owner.identity.operationId!)}`,{headers:{'X-Bugu-Token':owner.token},cache:'no-store',signal:abort.signal});
            if(!response.ok)throw new Error(`无法读取原实时操作 (${response.status})`);
            return await response.json() as OperationSnapshot;
          })(),abort);
          if(this.owner!==owner)return;
          if(!this.matchingReceipt(owner,result))throw new Error('实时回执与原请求身份不一致');
          if(result.receiptStatus==='failed')throw new Error('实时终态回执持久化失败');
          if(result.status!=='running'&&result.receiptStatus==='persisted'){
            const native=result.graphLive!.native;
            if(!['succeeded','cancelled','failed'].includes(result.status)||result.phase!==(result.status==='succeeded'?'complete':result.status)||result.cancellable!==false||typeof result.finishedAt!=='string'||!Number.isFinite(Date.parse(result.finishedAt))
              ||!result.admission||result.admission.poisoned!==false||!(result.admission.activeOperationId===null||typeof result.admission.activeOperationId==='string')||result.admission.activeOperationId===result.id
              ||(native!==null&&(!native||typeof native.nativeStarted!=='boolean'||(native.nativeStarted&&(native.receiptValid!==true||native.nativeClosed!==true||native.cleanupComplete!==true||native.processReaped!==true))))
              ||(result.status==='succeeded'&&(native?.nativeStarted!==true||native.playbackSucceeded!==true)))throw new Error('持久回执尚不能证明原生清理、进程回收和操作锁释放');
            owner.closed=result;
            if(!owner.localDone){await this.teardown(owner);if(!owner.localDone)throw new Error('浏览器音频关闭尚未确认');}
            this.tryFinish(owner);return;
          }
          await new Promise(resolve=>setTimeout(resolve,500));
        }
        if(this.owner===owner)throw new Error('仍未获得实时操作的持久关闭回执');
      }catch(error){this.markUnknown(owner,this.errorText(error));}
    };
    // Set checking before starting async work so repeated Stop/recheck coalesce.
    owner.checking=Promise.resolve().then(run);this.publish();
    try{await owner.checking;}finally{owner.checking=null;if(this.owner===owner)this.publish();}
  }
  async play(url: string, token: string, revision: number, binding: {instanceId:string;requestId:string;artifactId:string;edgeId:string}): Promise<void> {
    if(this.owner)return;
    const match=/^\/api\/sessions\/([^/]+)\/graph-edge-live$/.exec(url);
    if(!match||!binding?.instanceId||!binding.requestId||!binding.artifactId||!binding.edgeId){this.status('尚未确认实时操作身份，未开始播放。');return;}
    const owner=this.makeOwner({schema:'bugu.sme.browser-graph-edge-live-owner/v1',sessionId:decodeURIComponent(match[1]),revision,...binding,operationId:null,streamIssued:false,commandRequestId:null},token);
    this.owner=owner;this.unknown=false;this.submittedFrames=0;this.started=false;this.nativeBinding=null;this.transitionPhase='idle';owner.mayStartStream=true;this.publish();
    const generation=++this.generation;
    try {
      const context=new AudioContext({sampleRate:48000,latencyHint:'interactive'});this.context=context;
      context.onstatechange=()=>{if(generation===this.generation&&context.state!=='running'){owner.issue='浏览器音频已暂停';this.stop();}};
      // Keep creation/resume in the original click turn, before network I/O.
      await context.resume();
      if(generation!==this.generation)return;
      if(context.sampleRate!==48000||context.state!=='running')throw new Error('浏览器未提供 48 kHz 音频输出');
      this.report(owner,'正在预约单转场实时预览 · 声音输出到当前浏览器');
      await this.admit(owner);
      if(this.owner!==owner||!owner.mayStartStream||generation!==this.generation)return;
      const bindingAbort=new AbortController();
      const bound=await this.boundedControl(owner,(async()=>{const r=await fetch(`/api/operations/${encodeURIComponent(owner.identity.operationId!)}`,{headers:{'X-Bugu-Token':token},cache:'no-store',signal:bindingAbort.signal});if(!r.ok)throw new Error('无法核对单转场预约');return await r.json() as OperationSnapshot;})(),bindingAbort);
      if(this.owner!==owner||!owner.mayStartStream||generation!==this.generation)return;
      const b=bound.graphLive;
      if(!this.matchingReceipt(owner,bound)||bound.status!=='running'||!b||![b.edgeNativeId,b.sourceNativeId,b.targetNativeId].every(v=>typeof v==='string'&&/^[0-9a-f]{16}$/.test(v))||b.sourceNativeId===b.targetNativeId)throw new Error('单转场原生绑定无效');
      this.nativeBinding={edgeNativeId:b.edgeNativeId,sourceNativeId:b.sourceNativeId,targetNativeId:b.targetNativeId};
      owner.mayStartStream=false;owner.identity.streamIssued=true;this.publish();
      const abort=new AbortController();this.abort=abort;
      let lastData=performance.now(),hasData=false;
      this.watchdog=setInterval(()=>{if(performance.now()-lastData>(hasData?1500:45000)){owner.issue='实时音频连接超时';this.stop();}},250);
      const response=await fetch(`/api/operations/${encodeURIComponent(owner.identity.operationId!)}/graph-live-stream`,{headers:{'X-Bugu-Token':token},signal:abort.signal});
      if(generation!==this.generation||abort.signal.aborted)return;
      if(!response.ok)throw new Error(`实时流被拒绝 (${response.status})`);
      if(response.headers.get('Content-Type')!=='application/x-bugu-graph-edge-live-v1'||!response.body)throw new Error('实时音频协议不匹配');
      const reader = response.body.getReader();
      let remainder = new Uint8Array(0), transport = new Uint8Array(0), next = context.currentTime + .03, received = false, nativeClosed = false, started = false;
      const seen=new Set<string>();let transitionFrame:number|null=null;let startFrame:number|null=null;
      while (generation === this.generation) {
        const {value,done} = await reader.read();
        if(generation!==this.generation||abort.signal.aborted)return;
        if (done) break;
        lastData=performance.now();hasData=true;
        // Cap each network chunk before copying. No unbounded reassembly queue.
        if (value.length > 65536) throw new Error('实时音频数据块超过上限');
        const incoming=new Uint8Array(transport.length+value.length);incoming.set(transport);incoming.set(value,transport.length);
        let cursor=0;
        while(incoming.length-cursor>=5){
          const header=new DataView(incoming.buffer,incoming.byteOffset+cursor,5),kind=header.getUint8(0),length=header.getUint32(1,true);
          if((kind!==1&&kind!==2)||length>8192||(kind===2&&length>4096))throw new Error('实时数据包无效');
          if(incoming.length-cursor<5+length)break;
          const payload=incoming.subarray(cursor+5,cursor+5+length);cursor+=5+length;
          if(generation!==this.generation||abort.signal.aborted)return;
          if(kind===2){
            const event=JSON.parse(new TextDecoder().decode(payload));
            if(!event||typeof event!=='object'||Array.isArray(event)||!this.nativeBinding||!validEvent(event,this.nativeBinding))throw new Error('单转场原生事件无效');
            if(event.event!=='error'&&(seen.has(event.event)||seen.has('closed')))throw new Error('单转场事件重复或已关闭');
            if(event.event==='start'&&!seen.has('ready')||event.event==='stop'&&!seen.has('start')||event.event==='transition'&&(!started||!owner.identity.commandRequestId||seen.has('stop'))||event.event==='settled'&&(transitionFrame===null||event.frame<transitionFrame+6000||seen.has('stop')))throw new Error('单转场事件顺序无效');
            seen.add(event.event);
            if(event.event==='start'&&event.terminal==='executed'){startFrame=event.frame;started=true;this.started=true;this.report(owner,'初始状态已启动；可手动触发一次已选出边。');this.publish();}
            if(event.event==='command_not_submitted'){if(!started||!owner.identity.commandRequestId||seen.has('transition'))throw new Error('未提交事件身份无效');this.transitionPhase='not-executed';this.report(owner,'已停止，转场未提交；不是已执行或已完成切换。');this.publish();}
            if(event.event==='transition'){if(seen.has('command_not_submitted'))throw new Error('未提交命令不能再执行');
              if(event.terminal==='executed'){if(startFrame===null||event.frame<startFrame+96000||(event.frame-startFrame-96000)%384000!==0)throw new Error('切换执行不在冻结的音乐边界');transitionFrame=event.frame;this.transitionPhase='executed';this.report(owner,`切换已执行（frame ${event.frame}）；仍等待 settled，尚不能视为淡化完成。`);}
              else{this.transitionPhase='not-executed';this.report(owner,'本次切换没有执行；本次播放不再接受第二条切换。');}
              this.publish();
            }
            if(event.event==='settled'){this.transitionPhase='settled';this.report(owner,`切换已 settled（观测 frame ${event.frame}）；需停止并确认清理后才能新播放。`);this.publish();}
            if(event.event==='closed')nativeClosed=true;
            if(event.event==='error')throw new Error('原生实时引擎失败；已停止浏览器输出');
            continue;
          }
          const bytes = new Uint8Array(remainder.length + payload.length); bytes.set(remainder); bytes.set(payload,remainder.length);
        let offset = 0;
        while (bytes.length - offset >= 2048) {
          if (generation !== this.generation) return;
          // Bound browser scheduled audio to 120ms. Pulling stops while full;
          // native/server budgets fail closed if the browser falls behind.
          while (next > context.currentTime + .12) {
            await new Promise(resolve => setTimeout(resolve, 4));
            if (generation !== this.generation) return;
          }
          if (context.state !== 'running') throw new Error('浏览器音频已暂停');
          if (received && next < context.currentTime - .05) throw new Error('实时音频中断；请重新开始');
          this.releaseElapsed(context);
          // Check before allocating: never retain a 33rd node, even on failure.
          if(this.sources.size>=32)throw new Error('实时音频队列已满');
          const view = new DataView(bytes.buffer, bytes.byteOffset + offset, 2048);
          const buffer = context.createBuffer(2,256,48000);
          for (let channel=0;channel<2;channel++) {
            const data=buffer.getChannelData(channel);
            for(let frame=0;frame<256;frame++) {
              const sample=view.getFloat32((frame*2+channel)*4,true);
              if (!Number.isFinite(sample) || Math.abs(sample)>16) throw new Error('实时音频样本无效');
              data[frame]=sample;
            }
          }
          // Decoding/allocation can be preempted after the earlier clock read.
          // Keep next as the last confirmed end for the second lateness check.
          // Only the actual start selection below may apply the minimum lead.
          if(received&&next<context.currentTime-.05)throw new Error('实时音频中断；请重新开始');
          const scheduledStart=Math.max(next,context.currentTime+MIN_START_AHEAD_SECONDS);
          const source=context.createBufferSource();source.buffer=buffer;source.connect(context.destination);
          this.sources.set(source,Infinity);source.onended=()=>{this.sources.delete(source);source.onended=null;source.disconnect();};
          source.start(scheduledStart);
          // The default render quantum is 128 frames. Retain a full quantum
          // after command submission, including a possible missed control-queue
          // swap. Otherwise fail closed instead of guessing its effective end.
          if(scheduledStart<context.currentTime+RENDER_QUANTUM_SECONDS)throw new Error('实时音频调度延迟；请重新开始');
          next=scheduledStart+256/48000;this.sources.set(source,next);offset+=2048;this.submittedFrames+=256;
          if(started&&this.transitionPhase==='idle'&&this.submittedFrames%12288===0)this.report(owner, `单转场实时预览 · 当前浏览器 WebAudio 已接收 ${this.submittedFrames} 帧 · 每次播放仅允许一次指定出边切换`);
          received=true;
        }
        remainder=bytes.slice(offset);
        }
        transport=incoming.slice(cursor);
      }
      if (generation === this.generation) {
        if(!nativeClosed)throw new Error('实时流中断，仍需核对持久回执与原生清理');
        if(transport.length||remainder.length)throw new Error('实时音频数据不完整');
        // Native cleanup is not browser consumption. Let the already bounded
        // scheduled tail reach its audio-clock end before declaring completion.
        if(this.watchdog!==null)clearInterval(this.watchdog);this.watchdog=null;
        const tailDeadline=performance.now()+1500;
        while(received&&context.currentTime<next){
          await new Promise(resolve=>setTimeout(resolve,4));
          if(generation!==this.generation||abort.signal.aborted)return;
          if(context.state!=='running')throw new Error('浏览器音频已暂停');
          if(performance.now()>tailDeadline)throw new Error('浏览器音频尾部播放超时');
          this.releaseElapsed(context);
        }
        this.report(owner,`浏览器音频尾部已播完；正在核对持久关闭回执。`);
      }
    } catch(error) {
      if(this.owner===owner&&!owner.stopRequested)owner.issue=this.errorText(error);
      owner.mayStartStream=false;
    } finally {
      if(this.owner===owner){
        owner.mayStartStream=false;
        await this.teardown(owner);
        if(!owner.admissionSent){
          this.owner=null;this.status(`${owner.issue||'浏览器已停止'}。未提交实时预约。`);this.publish();
        }else if(owner.identity.operationId)await this.checkClosure(owner,owner.stopRequested||Boolean(owner.issue));
        else this.markUnknown(owner,owner.issue||'实时预约结果尚未确认，未请求音频流');
      }
    }
  }
}
