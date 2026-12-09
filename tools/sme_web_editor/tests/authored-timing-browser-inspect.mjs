/** One real Chromium, read-only existing HTTP session. No author/runtime invocation.
 * No tracing, screenshots, console bodies, headers, URL fragments or profile files.
 * Playwright package and executable are supplied from the frozen execution config.
 */
import assert from 'node:assert/strict';
import {readFile,mkdir,writeFile,lstat} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
// Frozen against the installed Playwright coreBundle chromium defaults. Unknown flags fail closed.
export function validateBrowserLaunch(argv){
 assert(Array.isArray(argv)&&argv.every(a=>typeof a==='string'));
 const features='AvoidUnnecessaryBeforeUnloadCheckSync,BoundaryEventDispatchTracksNodeRemoval,DestroyProfileOnBrowserClose,DialMediaRouteProvider,GlobalMediaControls,HttpsUpgrades,LensOverlay,MediaRouter,PaintHolding,ThirdPartyStoragePartitioning,BlockOriginHeaderModificationOnRedirect,Translate,AutoDeElevate,OptimizationHints,msForceBrowserSignIn,msEdgeUpdateLaunchServicesPreferredVersion';
 const allowed=new Set(['--disable-field-trial-config','--disable-background-networking','--disable-background-timer-throttling','--disable-backgrounding-occluded-windows','--disable-back-forward-cache','--disable-breakpad','--disable-client-side-phishing-detection','--disable-component-extensions-with-background-pages','--disable-component-update','--no-default-browser-check','--disable-default-apps','--disable-dev-shm-usage','--disable-edgeupdater','--disable-extensions','--disable-features='+features,'--enable-features=CDPScreenshotNewSurface','--allow-pre-commit-input','--disable-hang-monitor','--disable-ipc-flooding-protection','--disable-popup-blocking','--disable-prompt-on-repost','--disable-renderer-backgrounding','--disable-updater-scheduler','--force-color-profile=srgb','--metrics-recording-only','--no-first-run','--password-store=basic','--use-mock-keychain','--no-service-autorun','--export-tagged-pdf','--disable-search-engine-choice-screen','--edge-skip-compat-layer-relaunch','--disable-infobars','--disable-sync','--headless','--hide-scrollbars','--mute-audio','--blink-settings=primaryHoverType=2,availableHoverTypes=2,primaryPointerType=4,availablePointerTypes=4','--remote-debugging-pipe','--no-startup-window']);
 const profiles=argv.filter(a=>/^--user-data-dir=\/tmp\/playwright_chromiumdev_profile-[A-Za-z0-9_-]+$/.test(a));assert.equal(profiles.length,1);
 for(const a of argv)assert(allowed.has(a)||profiles.includes(a),'Unapproved browser argument');
 for(const required of ['--headless','--remote-debugging-pipe','--no-startup-window'])assert.equal(argv.filter(a=>a===required).length,1);
 return true;
}
const digest=b=>createHash('sha256').update(b).digest('hex');
async function pin(p){assert(path.isAbsolute(p.path));const st=await lstat(p.path);assert(st.isFile()&&!st.isSymbolicLink());assert.equal(digest(await readFile(p.path)),p.sha256);}
export async function inspectAuthoredSession({origin,token,session,artifact,outputDir,browserExecutable,playwrightModule}) {
 const url=new URL(origin);assert(['127.0.0.1','localhost','[::1]'].includes(url.hostname)&&url.protocol==='http:'&&url.origin===origin);assert(typeof token==='string'&&token.length>0);assert(path.isAbsolute(outputDir));
 assert.equal(session.artifact.id,artifact.id);assert.equal(artifact.authoredTiming.projectSha256,session.draft.draft_sha256);assert.equal(session.draft.authored_timing_edit.schema,'bugu.sme.authored-timing-edit/v1');
 await pin(browserExecutable);await pin(playwrightModule);assert(Array.isArray(playwrightModule.dependencies)&&playwrightModule.dependencies.some(p=>p.path.endsWith('/playwright-core/lib/coreBundle.js')),'Playwright implementation dependency pins required');for(const p of playwrightModule.dependencies)await pin(p);await mkdir(outputDir,{mode:0o700});
 const report={schema:'bugu.sme.authored-timing-browser-readonly/v1',scope:'existing saved session, actual production assets and Build WAV; no UI writes or independent PCM claim',result:'failed',stage:'launch',launches:0,nonGetBlocked:0,foreignRequestsBlocked:0,pageErrors:0,httpErrors:0,artifactId:artifact.id,artifactSha256:artifact.sha256,sourceSha256:session.draft.draft_sha256,browserClosed:false};
 let browser,context;let failure;
 try{
  const {chromium}=await import(pathToFileURL(playwrightModule.path).href);
  report.launches++;browser=await chromium.launch({executablePath:browserExecutable.path,headless:true,chromiumSandbox:true,ignoreDefaultArgs:['--enable-unsafe-swiftshader','--unsafely-disable-devtools-self-xss-warnings'],timeout:30000});
  report.stage='context-setup';context=await browser.newContext({serviceWorkers:'block',acceptDownloads:false});context.setDefaultTimeout(15000);
  await context.route('**/*',async route=>{const req=route.request(),u=new URL(req.url());if(u.origin!==origin){report.foreignRequestsBlocked++;await route.abort();return;}if(req.method()!=='GET'){report.nonGetBlocked++;await route.abort();return;}await route.continue();});
  // Secret values remain solely in memory. Never passed through navigation URLs.
  await context.addInitScript(({origin,token,id})=>{if(location.origin===origin){sessionStorage.clear();sessionStorage.setItem('bugu.editor.token',token);sessionStorage.setItem('bugu.editor.session',id);}},{origin,token,id:session.id});
  const page=await context.newPage();page.on('pageerror',()=>report.pageErrors++);page.on('response',r=>{if(r.status()>=400)report.httpErrors++;});
  report.stage='load-production';await page.goto(origin,{waitUntil:'load'});
  await page.locator('#authored-timing-table').waitFor({state:'visible'});
  await page.waitForFunction(()=>document.querySelector('#audio-player')?.readyState>=2);
  report.stage='inspect';
  const observed=await page.evaluate(()=>{
   const text=id=>document.getElementById(id)?.textContent||'';
   const panel=document.getElementById('authored-timing-table'),audio=document.getElementById('audio-player');
   return {table:panel.textContent,diff:JSON.parse(panel.querySelector('[aria-label="Complete explicit timing diff"]').textContent),native:JSON.parse(panel.querySelector('[aria-label="Current native source mapping, not pending-table prediction"]').textContent),composition:text('graph-structure'),audioTitle:text('audio-title'),audioDetail:text('audio-detail'),audio:{paused:audio.paused,readyState:audio.readyState,error:audio.error?.code??null,blobSource:audio.currentSrc.startsWith('blob:')},draftAuditionHidden:document.getElementById('draft-audition-panel').hidden,stingerEditControls:panel.ownerDocument.querySelectorAll('[data-overlay-edit="true"]').length,triggerControls:panel.ownerDocument.querySelectorAll('[data-overlay-trigger="true"]').length};
  });
  const d=session.draft.authored_timing,expected={tempo_id:d.tempo_id,loop_end_tick:d.loop_end_tick,regions:d.regions.map(({id,start_tick,end_tick,milli_bpm})=>({id,start_tick,end_tick,milli_bpm})),exit_cues:d.exit_cues.map(({id,tick})=>({id,tick})),transitions:d.transitions.map(({id,fade_ticks})=>({id,fade_ticks}))};
  assert.deepEqual(observed.diff,{before:expected,after:expected});assert.equal(observed.native.nativeLoopFrames,d.loop_frames);assert.deepEqual(observed.native.exits,d.exit_cues);assert.deepEqual(observed.native.transitions,d.transitions);
  assert.equal(observed.draftAuditionHidden,true);assert.equal(observed.stingerEditControls,0);assert.equal(observed.triggerControls,0);assert(observed.composition.includes('只读'));assert(observed.audioTitle.includes('此构建输出'));assert(observed.audioDetail.includes(artifact.sha256.slice(0,12)));assert.equal(observed.audio.paused,true);assert.equal(observed.audio.error,null);assert.equal(observed.audio.blobSource,true);
  // Media element controls only. No open, apply, SaveAs, Build or source audition.
  await page.locator('#audio-player').click();
  await page.locator('#audio-player').evaluate(async audio=>{await audio.play();audio.pause();audio.currentTime=0;});
  report.audioControls=await page.locator('#audio-player').evaluate(a=>({paused:a.paused,error:a.error?.code??null,readyState:a.readyState}));assert.equal(report.audioControls.paused,true);assert.equal(report.audioControls.error,null);
  report.nativeLoopFrames=d.loop_frames;report.regionCount=d.regions.length;report.tableMatchesSavedSource=true;report.actualBuildWavLoaded=true;report.compositionReadOnly=true;report.draftAuditionHidden=true;
  assert.equal(report.nonGetBlocked,0);assert.equal(report.foreignRequestsBlocked,0);assert.equal(report.pageErrors,0);assert.equal(report.httpErrors,0);report.result='passed';report.stage='complete';
 }catch{failure=new Error(`Read-only browser qualification failed at ${report.stage}; inspect sanitized report.`);}
 finally{
  try{if(context){await context.clearCookies();await context.close();}}catch{report.result='failed';report.contextCleanupFailed=true;failure??=new Error('Read-only browser context cleanup failed.');}
  try{if(browser){await browser.close();assert.equal(browser.isConnected(),false);}report.browserClosed=true;}catch{report.result='failed';report.cleanupFailed=true;failure??=new Error('Read-only browser cleanup failed.');}
  if(failure)report.result='failed';
  try{await writeFile(path.join(outputDir,'browser-report.json'),JSON.stringify(report,null,2)+'\n',{flag:'wx',mode:0o600});}catch{report.result='failed';report.reportPersistenceFailed=true;const persistence=new Error('Sanitized browser report persistence failed.');failure=failure?new AggregateError([failure,persistence],'Browser qualification and report persistence failed.'):persistence;}
  if(failure)failure.sanitizedReport=report;
 }
 if(failure)throw failure;return report;
}
