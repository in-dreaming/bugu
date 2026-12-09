/** Directory readiness and ordered durable operation views; no child/process authority. */
import {writeReceipt,ApiError} from './safety.ts';
export class OperationReceipt {
  private tail:Promise<void>=Promise.resolve();
  readonly ready:Promise<void>;
  private file:string;
  constructor(ready:Promise<void>,file:string) {this.ready=ready;this.file=file;}
  write(value:unknown):Promise<void> {
    // Capture at enqueue time. An earlier in-flight write must never overwrite a
    // later cancellation or terminal receipt after that later write resolves.
    const snapshot=structuredClone(value);
    const next=this.tail.then(async()=>{await this.ready;await writeReceipt(this.file,snapshot);});
    this.tail=next.catch(()=>{}); // Retry can persist a later result; caller still sees failure.
    return next;
  }
}
export interface CancellationOwner {
  view:{status:string;cancelRequested:boolean};
  control:{cancelRequested:boolean;terminate?:(reason:string)=>void};
}
export async function requestOperationCancellation(op:CancellationOwner,persist:()=>Promise<void>):Promise<void> {
  if(op.view.status!=='running')return;
  // Cancellation takes effect immediately, even if its durable acknowledgment
  // is still waiting for directory initialization or fails with a real I/O error.
  op.control.cancelRequested=true;op.view.cancelRequested=true;
  op.control.terminate?.('cancelled');
  await persist();
}
export function requireOperationNotCancelled(control:{cancelRequested:boolean}):void {
  if(control.cancelRequested)throw new ApiError(409,'cancelled','Operation cancelled before work started.');
}
