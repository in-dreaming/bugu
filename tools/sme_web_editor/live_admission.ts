/** One bounded, native-free admission. Only an explicit stream claim can wake it. */
import type {ServerResponse} from 'node:http';
import {ApiError,assert} from './safety.ts';
export const LIVE_ADMISSION_MS=15_000;
type EndReason='cancelled'|'server_shutdown'|'browser_disconnected'|'live_admission_expired';
export class LiveAdmission {
  readonly abort=new AbortController();
  readonly expiresAt:string;
  consumedAt:string|null=null;
  response:ServerResponse|null=null;
  private timer:ReturnType<typeof setTimeout>;
  private resolve!:(response:ServerResponse|null)=>void;
  private waiting:Promise<ServerResponse|null>;
  private ended:EndReason|null=null;
  private disconnected=()=>this.stop('browser_disconnected');
  constructor(admittedAt:number,durationMs=LIVE_ADMISSION_MS){
    assert(Number.isSafeInteger(durationMs)&&durationMs>=1&&durationMs<=LIVE_ADMISSION_MS,'live_admission_limit','Invalid Live admission deadline.');
    this.expiresAt=new Date(admittedAt+durationMs).toISOString();
    this.waiting=new Promise(resolve=>{this.resolve=resolve;});
    this.timer=setTimeout(()=>this.stop('live_admission_expired'),durationMs);
  }
  claim(response:ServerResponse,now=Date.now()):void {
    assert(this.consumedAt===null,'live_already_consumed','This Live stream was already consumed. Recheck its operation receipt; do not replay it.',409);
    if(now>=Date.parse(this.expiresAt))this.stop('live_admission_expired');
    assert(!this.ended,'live_admission_closed','This Live admission is cancelled or expired. Recheck its operation receipt.',409);
    assert(!response.destroyed,'live_stream_closed','The stream connection closed before consumption.',409);
    // No await separates the check and claim. A second GET can never Play again.
    this.consumedAt=new Date(now).toISOString();this.response=response;clearTimeout(this.timer);
    response.once('close',this.disconnected);this.resolve(response);
  }
  stop(reason:EndReason):void {
    if(this.ended)return;this.ended=reason;clearTimeout(this.timer);this.abort.abort(reason);this.resolve(null);
  }
  async wait():Promise<ServerResponse>{
    const response=await this.waiting;
    if(this.ended)throw new ApiError(409,this.ended==='live_admission_expired'?'live_admission_expired':'cancelled',this.ended==='live_admission_expired'?'The unconsumed Live admission expired without starting native playback.':'Live was cancelled before starting native playback.');
    assert(response,'live_admission_closed','Live admission has no stream.',409);return response;
  }
  dispose():void {clearTimeout(this.timer);this.response?.off('close',this.disconnected);}
}
