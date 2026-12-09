/** Isolated UI fixture for manual/CUA interaction with the production canvas.
 * node build-web.mjs && node tests/graph-viewport.browser-fixture.mjs
 * This does not launch a bridge, native authoring tool, runtime, or audio.
 * Callback receipts are UI intent only, never successful project edits.
 */
import http from 'node:http';
import { readFile, mkdir, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const web = new URL('../web/', import.meta.url);
const html = `<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Bugu graph viewport · isolated UI qualification</title>
<link rel="stylesheet" href="/graph_canvas.css"><style>
*{box-sizing:border-box}body{margin:0;background:#0b1119;color:#e8edf4;font:14px system-ui,sans-serif;padding:20px}h1{font-size:20px;margin:0 0 8px}p{color:#9aabba;font-size:12px}button{font:inherit;cursor:pointer;border:1px solid #3c5062;background:#1c2b38;color:#dce8f3;border-radius:7px;padding:7px 12px}button:disabled{opacity:.45;cursor:default}.fixture-controls{display:flex;gap:8px;flex-wrap:wrap}#canvas{max-width:1080px}#receipts{white-space:pre-wrap;overflow-wrap:anywhere;font-size:12px}output{font-family:monospace}
</style><h1>Bugu 状态画布 · 视图导航</h1><p>独立组件验证：真实画布代码，测试图数据。回调只记录意图，不写项目、不运行音频。</p>
<div class="fixture-controls"><button id="reset">重置测试图</button><button id="extreme">边界位置图</button><button id="readonly">切换只读</button><button id="busy">切换忙碌</button><button id="revision">更新版本</button><button id="narrow">切换窄屏</button><button id="select-far">选择远端状态</button></div>
<div id="canvas"></div><output id="facts"></output><pre id="receipts">[]</pre>
<script type="module">
import {mountGraphCanvas} from '/graph_canvas.js';
const root=document.querySelector('#canvas'), receipts=document.querySelector('#receipts'), facts=document.querySelector('#facts');
let handle, model, intents=[], revision=1;
const draft={schema:'bugu.sme.web-draft/v3',draft_sha256:'a'.repeat(64),policy_sha256:'b'.repeat(64),document_revision:1,
 states:[['dawn','晨光'],['noon','正午'],['dusk','黄昏']].map(([id,name])=>({id,name,layers:[{id:id+'-track',name:'弦乐',sound_name:'Strings'}]})),
 edges:[{id:'to-noon',from:'dawn',to:'noon'},{id:'to-dusk',from:'noon',to:'dusk'},{id:'back',from:'noon',to:'dawn'}],initial_state:'dawn',route:{state_ids:['dawn','noon','dusk'],edge_ids:['to-noon','to-dusk']}};
function show(){receipts.textContent=JSON.stringify(intents,null,2);facts.textContent=JSON.stringify({revision,readonly:!model.layoutEditable,disabled:model.disabled,positions:model.positions});}
function refresh(){model.contextKey='fixture:'+revision;handle.update(model);show();}
function reset(extreme=false){handle?.destroy();intents=[];revision=1;model={draft:structuredClone(draft),disabled:false,layoutEditable:true,contextKey:'fixture:1',positions:extreme?{dawn:{x:0,y:0},noon:{x:2048,y:2048},dusk:{x:4096,y:4096}}:{dawn:{x:80,y:100},noon:{x:700,y:180},dusk:{x:1500,y:800}}};
handle=mountGraphCanvas(root,model,{selectState:id=>{model.selectedStateId=id;model.selectedEdgeId=null;refresh();},selectEdge:id=>{model.selectedEdgeId=id;model.selectedStateId=null;refresh();},...Object.fromEntries(['moveNode','connect','retarget'].map(name=>[name,(...args)=>{intents.push({name,args});show();}]))});show();}
document.querySelector('#reset').onclick=()=>reset();document.querySelector('#extreme').onclick=()=>reset(true);
document.querySelector('#readonly').onclick=()=>{model.layoutEditable=!model.layoutEditable;refresh();};document.querySelector('#busy').onclick=()=>{model.disabled=!model.disabled;refresh();};
document.querySelector('#revision').onclick=()=>{revision++;refresh();};document.querySelector('#narrow').onclick=()=>{root.style.width=root.style.width?'':'320px';};
document.querySelector('#select-far').onclick=()=>{model.selectedStateId='dusk';model.selectedEdgeId=null;refresh();};reset();
</script></html>`;
const allowed = new Map([['/graph_canvas.js', ['text/javascript', new URL('graph_canvas.js', web)]], ['/graph_canvas.css', ['text/css', new URL('graph_canvas.css', web)]]]);
// Read production assets first so a missing build fails before advertising a URL.
const assets = new Map(await Promise.all([...allowed].map(async ([route, [type, url]]) => [route, { type, data: await readFile(fileURLToPath(url)) }])));
if (process.argv[2] === '--export') {
  if (process.argv.length !== 4 || !path.isAbsolute(process.argv[3])) throw new Error('Pass a fresh absolute export directory');
  const root = process.argv[3]; await mkdir(root); await mkdir(path.join(root, 'dist')); await mkdir(path.join(root, '.openai'));
  await writeFile(path.join(root, '.openai/hosting.json'), JSON.stringify({ static: { directory: 'dist' } }) + '\n', { flag: 'wx' });
  await writeFile(path.join(root, 'dist/index.html'), html, { flag: 'wx' });
  for (const [route, asset] of assets) await writeFile(path.join(root, 'dist', route.slice(1)), asset.data, { flag: 'wx' });
  console.log(`Exported isolated graph fixture to ${root}`); process.exit(0);
}
if (process.argv.length !== 2) throw new Error('Usage: graph-viewport.browser-fixture.mjs [--export ABSOLUTE_NEW_DIRECTORY]');
const server = http.createServer((req, res) => {
  if (req.method !== 'GET') { res.writeHead(405).end(); return; }
  if (req.url === '/favicon.ico') { res.writeHead(204).end(); return; }
  const asset = req.url === '/' ? { type: 'text/html; charset=utf-8', data: Buffer.from(html) } : assets.get(req.url);
  if (!asset) { res.writeHead(404).end(); return; }
  res.writeHead(200, { 'Content-Type': asset.type, 'Content-Length': asset.data.length, 'Cache-Control': 'no-store' }); res.end(asset.data);
});
server.listen(0, '127.0.0.1', () => console.log(`Graph component fixture: http://127.0.0.1:${server.address().port}/`));
for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => server.close());
