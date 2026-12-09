/** Genuine local-app Chromium qualification. No mocks, interception, security relaxations or external navigation.
 * node portable-import-browser.mjs EVIDENCE_ROOT PINS_JSON ORDINARY_ZIP CUE_ZIP [PLAYWRIGHT_MODULE] [CHROMIUM_PATH]
 * Evidence root must be fresh. Inputs and native pins must come from the independent native integration run.
 */
import assert from 'node:assert/strict';
import {mkdir,readFile,writeFile} from 'node:fs/promises';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {startServer} from '../server.ts';
const [rootArg,pinsPath,ordinary,cue,modulePath='/opt/codex/cua_node/lib/node_modules/playwright/index.mjs',executablePath='/usr/bin/chromium']=process.argv.slice(2);
assert.ok(rootArg&&pinsPath&&ordinary&&cue,'Expected evidence root, pins, ordinary ZIP, Cue ZIP.');
const root=path.resolve(rootArg);await mkdir(root,{mode:0o700});
const report={scope:'Production local web app, actual ZIP files and pinned native engine. No mocks or intercepted requests.',status:'running',stage:'browser-launch',checks:[],console:[],pageErrors:[],requestFailures:[],httpErrors:[],requests:[],responses:[],screenshots:[],limitations:['No physical audio/device qualification.','Reload after an ambiguous admission is not injected in this non-intercepting harness; covered separately by production-app unit tests.']};
const persist=()=>writeFile(path.join(root,'report.json'),JSON.stringify(report,null,2)+'\n');
const sha=b=>createHash('sha256').update(b).digest('hex');
let browser,context,server,page;
try {
 const {chromium}=await import(modulePath);
 browser=await chromium.launch({executablePath,headless:true,chromiumSandbox:true,ignoreDefaultArgs:['--mute-audio']});
 report.browser={version:browser.version(),headless:true,chromiumSandbox:true,executablePath};
 report.stage='verify-inputs';
 const pins=JSON.parse(await readFile(pinsPath,'utf8')).executables;
 report.inputHashes={ordinary:sha(await readFile(ordinary)),cue:sha(await readFile(cue)),pins:sha(await readFile(pinsPath))};
 for(const pin of Object.values(pins))assert.equal(sha(await readFile(pin.path)),pin.sha256);
 report.stage='server-start';
 server=await startServer({workRoot:path.join(root,'server-work'),executables:pins,projects:[],recipes:[]});
 report.serverOrigin=server.origin;
 context=await browser.newContext({viewport:{width:1440,height:1080}});page=await context.newPage();page.setDefaultTimeout(30000);
 const relative=url=>{const u=new URL(url);return {origin:u.origin,path:u.pathname};};
 page.on('console',m=>report.console.push({type:m.type(),text:m.text()}));
 page.on('pageerror',e=>report.pageErrors.push(String(e)));
 page.on('requestfailed',r=>report.requestFailures.push({...relative(r.url()),method:r.method(),error:r.failure()?.errorText}));
 page.on('request',r=>report.requests.push({...relative(r.url()),method:r.method(),type:r.resourceType()}));
 page.on('response',r=>{const value={...relative(r.url()),status:r.status()};report.responses.push(value);if(r.status()>=400)report.httpErrors.push(value);});
 page.on('dialog',d=>{report.console.push({type:'browser-dialog',dialogType:d.type(),text:d.message()});void d.accept();});
 report.stage='initial-navigation';await page.goto(server.origin+'/#token='+encodeURIComponent(server.token));
 await page.waitForFunction(()=>document.querySelector('#connection-status').textContent==='本地服务已连接');
 const idle=()=>page.waitForFunction(()=>!sessionStorage.getItem('bugu.editor.pending')&&document.querySelector('#operation-panel').hidden,{},{timeout:960000});
 const snapshot=()=>page.evaluate(async()=>{
  const id=sessionStorage.getItem('bugu.editor.session');if(!id)return null;
  const response=await fetch('/api/sessions/'+encodeURIComponent(id),{headers:{'X-Bugu-Token':sessionStorage.getItem('bugu.editor.token')}});
  if(!response.ok)throw Error('Session read failed '+response.status);return response.json();
 });
 async function choose(file){const chooser=page.waitForEvent('filechooser');await page.locator('#import-file').click();await (await chooser).setFiles(path.resolve(file));}
 async function screenshot(name){await page.screenshot({path:path.join(root,name+'.png'),fullPage:true});report.screenshots.push(name+'.png');}
 async function importZip(file,name){
  const before=report.requests.filter(r=>r.method==='POST'&&r.path==='/api/projects/import').length;
  await choose(file);await page.locator('#import-name').fill(name);
  assert.equal(report.requests.filter(r=>r.method==='POST'&&r.path==='/api/projects/import').length,before);
  await page.locator('#import-project').click({clickCount:2});
  await page.waitForFunction(name=>document.querySelector('#sidebar-project-name').textContent===name,name,{timeout:960000});await idle();
  assert.equal(report.requests.filter(r=>r.method==='POST'&&r.path==='/api/projects/import').length,before+1,'Double click must admit exactly one upload.');
  const s=await snapshot();assert.equal(s.artifact,null);assert.equal(s.draft.dirty,false);assert.equal(s.saved,true);
  assert.equal(await page.locator('#audio-player').getAttribute('src'),null);
  const rendered=await page.locator('#graph-states').innerText();
  for(const state of s.draft.states){assert.ok(rendered.includes(state.name));for(const layer of state.layers)assert.ok(rendered.includes(layer.sound_name));}
  assert.equal(await page.locator('.graph-canvas-node').count(),s.draft.states.length);
  report.checks.push({name:'explicit-double-click-import',project:name,sessionId:s.id,artifact:null,states:s.draft.states.map(x=>({id:x.id,name:x.name,sounds:x.layers.map(l=>l.sound_name)})),authorLayout:s.draft.author_layout||null,cue:s.draft.cue_timing||null});
  await screenshot(name.toLowerCase().replaceAll(' ','-'));await persist();return s;
 }
 report.stage='ordinary-import';const ordinarySession=await importZip(ordinary,'Browser Ordinary');assert.ok(!ordinarySession.draft.cue_timing);
 report.stage='fresh-build';await page.locator('#build').click();await page.waitForFunction(()=>document.querySelector('#audio-player').getAttribute('src'),{},{timeout:960000});await idle();
 const built=await snapshot();assert.ok(built.artifact);assert.equal(built.artifact.revision,built.revision);
 report.checks.push({name:'fresh-build-after-import',artifactId:built.artifact.id,revision:built.revision});await persist();
 report.stage='dirty-confirmation';
 const gain=page.locator('form[data-command="set-layer-gain"]').first(),input=gain.locator('input');
 const old=Number(await input.inputValue());await input.fill(String(old===-10?-11:-10));await gain.locator('button[type="submit"]').click();
 await page.waitForFunction(()=>document.querySelector('#dirty-badge').textContent.includes('未另存'),{},{timeout:960000});await idle();
 const dirty=await snapshot();assert.equal(dirty.draft.dirty,true);
 const importsBefore=report.requests.filter(r=>r.method==='POST'&&r.path==='/api/projects/import').length;
 await choose(cue);await page.locator('#import-name').fill('Cancelled Import');await page.locator('#import-project').click();
 await page.locator('#confirm-dialog').waitFor({state:'visible'});await page.locator('#confirm-dialog button[value="cancel"]').click();
 assert.equal((await snapshot()).id,dirty.id);assert.equal(report.requests.filter(r=>r.method==='POST'&&r.path==='/api/projects/import').length,importsBefore);
 await page.locator('#close-project').click();await page.locator('#confirm-dialog').waitFor({state:'visible'});await page.locator('#confirm-dialog button[value="cancel"]').click();assert.equal((await snapshot()).id,dirty.id);
 await page.locator('#close-project').click();await page.locator('#confirm-proceed').click();await page.waitForFunction(()=>sessionStorage.getItem('bugu.editor.session')===null);
 report.checks.push({name:'dirty-import-cancel-and-close',cancelPreservedSession:dirty.id,explicitCloseCompleted:true});
 report.stage='cue-import';const cueSession=await importZip(cue,'Browser Cue');assert.ok(cueSession.draft.cue_timing);
 report.stage='clean-close';await page.locator('#close-project').click();await page.waitForFunction(()=>sessionStorage.getItem('bugu.editor.session')===null);
 await screenshot('closed');
 report.strictNetworkGatePassed=report.pageErrors.length===0&&report.requestFailures.length===0&&report.httpErrors.length===0&&report.console.every(x=>x.type!=='error');
 assert.equal(report.strictNetworkGatePassed,true,'Unfiltered console/page/network errors must be reviewed.');report.status='passed';
} catch(error){report.status=report.stage==='browser-launch'?'blocked':'failed';report.error=String(error.stack||error);process.exitCode=1;}
finally {
 if(context)await context.close();if(browser)await browser.close();
 if(server){await server.close();report.serverClosed=true;}else report.serverStarted=false;
 await persist();console.log(JSON.stringify({status:report.status,stage:report.stage,report:path.join(root,'report.json'),error:report.error}));
}
