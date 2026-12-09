// Test-only completion waits and controlled WebCrypto-latency witness.
// No product code, crypto result, assertion, or production timeout changes.
import assert from 'node:assert/strict';
import {webcrypto} from 'node:crypto';
export async function waitForUi(predicate, label='expected UI completion', timeoutMs=10000) {
 const deadline=Date.now()+timeoutMs;
 while(!predicate()) { assert.ok(Date.now()<deadline, `Timed out waiting for ${label}`); await new Promise(resolve=>setTimeout(resolve,1)); }
}
const delay=Number(process.env.BUGU_TEST_DIGEST_DELAY_MS||0);
assert.ok(Number.isInteger(delay)&&delay>=0&&delay<=1000);
let started=0,completed=0;
export function digestForUiTest(...args) {
 if(!delay)return webcrypto.subtle.digest(...args);
 started++;
 return new Promise(resolve=>setTimeout(resolve,delay)).then(()=>webcrypto.subtle.digest(...args)).then(result=>{completed++;return result;});
}
if(delay)process.on('exit',()=>console.log(JSON.stringify({testOnlyDigestDelayMs:delay,started,completed})));

// Explicit, single-call gate; computes the real SHA before withholding delivery.
// Used only by controlled witnesses, never the default harness path.
export function controlledDigestGate(callNumber) {
 let release;const barrier=new Promise(resolve=>{release=resolve;});
 const events=[];let calls=0,entered=false,completed=false;
 const digest=async(...args)=>{
  const call=++calls;events.push({event:'digest-start',call});
  const result=await webcrypto.subtle.digest(...args);
  events.push({event:'real-digest-computed',call,sha256:Buffer.from(result).toString('hex')});
  if(call===callNumber){entered=true;events.push({event:'gate-entered',call});await barrier;events.push({event:'gate-released',call});}
  events.push({event:'digest-return',call});if(call===callNumber)completed=true;return result;
 };
 return {digest,events,release:()=>release(),entered:()=>entered,completed:()=>completed,calls:()=>calls};
}
