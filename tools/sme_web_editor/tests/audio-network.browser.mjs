/** Isolated real Chromium regression for production WAV loading, not native/UI qualification.
 * Usage: node audio-network.browser.mjs EVIDENCE_DIR PLAYWRIGHT_MODULE ACCEPTED_BUILD_JSON [healthy-only]
 * No install, browser security switches, transport interception or request exemptions.
 */
import assert from 'node:assert/strict';
import {readFile,writeFile,mkdir} from 'node:fs/promises';
import {stripTypeScriptTypes} from 'node:module';
import {createHash} from 'node:crypto';
import {gzipSync} from 'node:zlib';
import {once} from 'node:events';
import path from 'node:path';
import http from 'node:http';
const [root,modulePath,buildPath,mode]=process.argv.slice(2);assert.ok(root&&modulePath&&buildPath);
const {chromium}=await import(modulePath);await mkdir(root,{mode:0o700});
const build=JSON.parse(await readFile(buildPath)),wav=await readFile(path.join(build.render,'output.wav'));
assert.equal(createHash('sha256').update(wav).digest('hex'),build.artifact.sha256);
const appBytes=await readFile(new URL('../web/app.ts',import.meta.url),'utf8'),app=stripTypeScriptTypes(appBytes,{mode:'strip'});
const functions=app.slice(app.indexOf('function invalidateAudio('),app.indexOf('function timeLabel('));assert.ok(functions.includes('async function loadAudio'));
const htmlSource=await readFile(new URL('../web/index.html',import.meta.url),'utf8');
const audioTag=htmlSource.match(/<audio id="audio-player"[^>]*>/)[0];
const cases=mode==='healthy-only'?['healthy']:['healthy','healthy','healthy','missing-length','wrong-length','encoded-body','oversize','wrong-hash','truncated'];
const results=[],requests=[];let currentCase='healthy';
const server=http.createServer((req,res)=>{
 if(req.url===build.artifact.url){
  requests.push({case:currentCase,method:req.method,path:req.url,tokenPresent:req.headers['x-bugu-token']==='diagnostic-only'});
  const headers={'Content-Type':'audio/wav','Content-Length':wav.length,'Cache-Control':'no-store'};
  let data=wav;
  if(currentCase==='missing-length')delete headers['Content-Length'];
  if(currentCase==='wrong-length')headers['Content-Length']=wav.length+1;
  if(currentCase==='oversize')headers['Content-Length']=8388609;
  if(currentCase==='encoded-body'){const compressed=gzipSync(wav);data=Buffer.alloc(wav.length);compressed.copy(data);headers['Content-Encoding']='gzip';}
  if(currentCase==='wrong-hash'){data=Buffer.from(wav);data[100]^=0x7f;}
  res.writeHead(200,headers);
  if(currentCase==='truncated'){res.write(wav.subarray(0,4096));setTimeout(()=>res.destroy(),10);return;}
  res.end(data);return;
 }
 const html=`<!doctype html><meta charset="utf-8"><title>Production WAV network regression</title><button id="load">Load exact accepted WAV</button>${audioTag}</audio><output id="status"></output><script>
const artifact=${JSON.stringify(build.artifact)},session={revision:artifact.revision,artifact},bootstrap={limits:{wavBytes:8388608}},MAX_WAV_BYTES=8388608,token='diagnostic-only';
let renderedArtifact=null,playedArtifactId=null,audioRequest=null,audioLoading=false,audioError=null,audioUrl=null;
const ui={audio:document.querySelector('audio'),audioArt:{classList:{remove(){}}}};
window.observations=[];function record(o){observations.push({...o,at:performance.now()});}
const nativeBody=Response.prototype.arrayBuffer;Response.prototype.arrayBuffer=function(...args){record({kind:'native-body-start'});return nativeBody.apply(this,args).then(data=>{record({kind:'native-body-complete',bytes:data.byteLength});return data;});};
const nativeAbort=AbortController.prototype.abort;AbortController.prototype.abort=function(...args){record({kind:'explicit-abort'});return nativeAbort.apply(this,args);};
function renderAudio(){}function setNotice(){}function log(message,code){record({kind:'app-log',message,code});document.querySelector('#status').textContent=code;}function errorText(e){return String(e)}
${functions}
document.querySelector('#load').addEventListener('click',()=>loadAudio(artifact));</script>`;
 res.writeHead(200,{'Content-Type':'text/html','Content-Length':Buffer.byteLength(html),'Cache-Control':'no-store'});res.end(html);
});
await new Promise(r=>server.listen(0,'127.0.0.1',r));const origin='http://127.0.0.1:'+server.address().port;
let context;const evidence={scope:'production audio functions and real index audio attributes in isolated Chromium fixture; no native runtime evidence inferred',browser:{headless:true,chromiumSandbox:true},appSourceSha256:createHash('sha256').update(appBytes).digest('hex'),audioTag,results,requests};
async function save(){await writeFile(path.join(root,'report.json'),JSON.stringify(evidence,null,2)+'\n');}
try{
 context=await chromium.launchPersistentContext(path.join(root,'private-profile'),{headless:true,chromiumSandbox:true,ignoreDefaultArgs:['--mute-audio']});evidence.browser.version=context.browser().version();
 for(let index=0;index<cases.length;index++){
  currentCase=cases[index];const result={index,case:currentCase,failures:[],pageErrors:[],httpErrors:[],finished:[]};results.push(result);
  const page=await context.newPage();page.on('pageerror',e=>result.pageErrors.push(String(e)));
  page.on('requestfailed',r=>result.failures.push({type:r.resourceType(),protocol:new URL(r.url()).protocol,path:new URL(r.url()).pathname,error:r.failure()?.errorText}));
  page.on('requestfinished',r=>result.finished.push({type:r.resourceType(),path:new URL(r.url()).pathname}));
  page.on('response',r=>{if(r.status()>=400)result.httpErrors.push({path:new URL(r.url()).pathname,status:r.status()});});
  let cdp;if(index===0){cdp=await context.newCDPSession(page);await cdp.send('Tracing.start',{categories:'blink,devtools.timeline',transferMode:'ReturnAsStream'});}
  await page.goto(origin);await page.locator('#load').click();await page.waitForFunction(()=>['wav_loaded','wav_load_failed'].includes(document.querySelector('#status').textContent));
  result.appOutcome=await page.locator('#status').innerText();
  if(result.appOutcome==='wav_loaded')await page.waitForFunction(()=>document.querySelector('audio').readyState>=2);
  await page.waitForTimeout(100);result.observations=await page.evaluate(()=>window.observations);result.audio=await page.locator('audio').evaluate(a=>({readyState:a.readyState,networkState:a.networkState,duration:Number.isFinite(a.duration)?a.duration:null,paused:a.paused,error:a.error?.code||null,hasSource:!!a.getAttribute('src')}));
  if(cdp){
   const complete=once(cdp,'Tracing.tracingComplete');await cdp.send('Tracing.end');const [done]=await complete;let trace='';
   while(true){const part=await cdp.send('IO.read',{handle:done.stream});trace+=part.base64Encoded?Buffer.from(part.data,'base64').toString():part.data;if(part.eof)break;}
   await cdp.send('IO.close',{handle:done.stream});
   const parsed=JSON.parse(trace);result.nativeTrace=parsed.traceEvents.filter(e=>/ResponseBodyLoader::Did(Finish|Cancel|Fail)LoadingBody|ResourceFinish/.test(e.name));
  }
  result.strictNetworkGatePassed=result.failures.length===0&&result.pageErrors.length===0&&result.httpErrors.length===0;
  await save();
  if(currentCase==='healthy'){
   assert.equal(result.appOutcome,'wav_loaded');assert.equal(result.audio.error,null);assert.equal(result.audio.paused,true);
   assert.equal(result.strictNetworkGatePassed,true,JSON.stringify(result));
  }else{
   assert.equal(result.appOutcome,'wav_load_failed',currentCase);assert.equal(result.audio.hasSource,false,currentCase);assert.equal(result.audio.paused,true,currentCase);
   if(['missing-length','wrong-length','encoded-body','oversize'].includes(currentCase))assert.equal(result.observations.some(o=>o.kind==='native-body-start'),false,'invalid framing must be rejected before body allocation');
   if(currentCase==='encoded-body')assert.ok(result.observations.some(o=>o.kind==='app-log'&&o.message.includes('未编码')),'encoding guard must reject the body');
   if(currentCase==='wrong-hash')assert.ok(result.observations.some(o=>o.kind==='app-log'&&o.message.includes('哈希')),'digest guard must reject changed bytes');
   if(currentCase==='truncated')assert.equal(result.strictNetworkGatePassed,false,'strict network gate must detect the real transport failure');
   result.negativeRejected=true;
  }
  await page.close();console.log(JSON.stringify({index,case:currentCase,appOutcome:result.appOutcome,strictNetworkGatePassed:result.strictNetworkGatePassed,negativeRejected:result.negativeRejected}));
 }
 evidence.status='passed';
}catch(e){evidence.status='failed';evidence.error=String(e.stack||e);process.exitCode=1;}
finally{if(context)await context.close();await new Promise(r=>server.close(r));await save();console.log(JSON.stringify({status:evidence.status,error:evidence.error,report:path.join(root,'report.json')}));}
