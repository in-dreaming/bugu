/** Layered qualification: production route component in a synthetic DOM plus
 * genuine pinned HTTP/native audition. No browser, device or PCM-oracle claim.
 * node route-edit-audition.integration.mjs FRESH_ROOT PINS ORDINARY CUE TEMPO
 */
import assert from 'node:assert/strict';
import cp from 'node:child_process';
import {syncBuiltinESMExports} from 'node:module';
import {readFile,writeFile,mkdir,readdir} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import path from 'node:path';
import {RouteAudition} from '../web/route_audition.ts';
const [root,pinsPath,...projects]=process.argv.slice(2);assert.ok(root&&pinsPath&&projects.length===3);
await mkdir(root,{mode:0o700});
const hash=b=>createHash('sha256').update(b).digest('hex');
const persist=async(n,v)=>writeFile(path.join(root,n+'.json'),JSON.stringify(v,null,2)+'\n');
const pins=JSON.parse(await readFile(pinsPath,'utf8')).executables;
for(const [role,pin] of Object.entries(pins)){const bytes=await readFile(pin.path);assert.equal(hash(bytes),pin.sha256,role);assert.equal(bytes.subarray(0,4).toString('hex'),'7f454c46',role);}
async function tree(dir){const files=[];async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const p=path.join(d,e.name);if(e.isDirectory())await walk(p);else{assert.ok(e.isFile());files.push([path.relative(dir,p),hash(await readFile(p))]);}}}await walk(dir);return files.sort((a,b)=>a[0].localeCompare(b[0]));}
const before=await Promise.all(projects.map(tree));
// Freeze the workload before execution: per profile read+preview to open (2),
// gain+undo (2), three current-draft preview/build/runtime auditions (9) = 13.
// Rejected stale requests and exact duplicate retries must launch nothing.
const expectedCalls=39,native=[],httpEvents=[];let closed=0;const originalSpawn=cp.spawn;
cp.spawn=function(command,args,options){assert.ok(Object.values(pins).some(pin=>pin.path===command),'Unexpected executable');assert.ok(native.length<expectedCalls,'Frozen native invocation budget exceeded');const child=originalSpawn.call(this,command,args,options);const item={command,args,pid:child.pid,startedAt:new Date().toISOString()};native.push(item);child.once('close',(code,signal)=>{Object.assign(item,{code,signal,closedAt:new Date().toISOString()});closed++;});return child;};syncBuiltinESMExports();
const {startServer}=await import('../server.ts');
class Element{
 constructor(tag){this.tag=tag;this.children=[];this.dataset={};this.events=new Map();this.value='';this.disabled=false;this.textContent='';}
 append(...children){this.children.push(...children);}replaceChildren(...children){this.children=children;}setAttribute(){}focus(){}
 addEventListener(name,fn){const all=this.events.get(name)||[];all.push(fn);this.events.set(name,all);}emit(name){for(const fn of this.events.get(name)||[])fn({preventDefault(){}});}
}
let view;const find=id=>{const walk=e=>e.id===id?e:e.children.map(walk).find(Boolean);return walk(view);};
globalThis.document={createElement:tag=>new Element(tag),getElementById:find};
const owners=[],results=[];
async function api(c,url,body,status=body===undefined?200:202){
 const event={owner:c.name,url,method:body===undefined?'GET':'POST',startedAt:new Date().toISOString()};httpEvents.push(event);
 try{
  // Explicit non-reused test connections make failed targets unambiguous; no
  // retry, production timeout or service behavior is changed.
  const response=await fetch(c.origin+url,{method:event.method,headers:{'X-Bugu-Token':c.token,Connection:'close',...(body===undefined?{}:{Origin:c.origin,'Content-Type':'application/json'})},...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(15000)});
  event.status=response.status;const value=await response.json();assert.equal(response.status,status,JSON.stringify(value));return value;
 }catch(error){Object.assign(event,{error:String(error),cause:String(error.cause),causeCode:error.cause?.code});throw error;}
 finally{event.finishedAt=new Date().toISOString();}
}
async function terminal(c,id){for(let i=0;i<12000;i++){const r=await api(c,'/api/operations/'+id);if(r.status!=='running'&&r.receiptStatus!=='pending'){await persist(c.name+'-'+id,r);assert.equal(r.status,'succeeded',JSON.stringify(r));assert.equal(r.receiptStatus,'persisted');return r;}await new Promise(r=>setTimeout(r,50));}throw Error('Operation timed out');}
const op=async(c,u,b)=>terminal(c,(await api(c,u,b)).operationId);
const draftFacts=s=>({draft:s.draft,revision:s.revision,actionCount:s.actionCount,generation:s.generation,saved:s.saved,projectId:s.projectId});
function selectRoute(component,s){const mode=find('route-audition-mode');mode.value='custom';mode.emit('change');const edge=s.draft.edges.find(e=>e.from===s.draft.initial_state);assert.ok(edge);find('route-audition-next').value=edge.id;find('route-audition-form').emit('submit');assert.deepEqual(component.selection().stateIds,[s.draft.initial_state,edge.to]);}
async function audition(c,s,component,label){
 const before=draftFacts(s),route=component.request(),body={requestId:label,expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,route};
 assert.ok(route);const url=`/api/sessions/${s.id}/draft-audition`,accepted=await api(c,url,body);assert.equal((await api(c,url,body)).operationId,accepted.operationId);
 const result=await terminal(c,accepted.operationId);s=result.session;assert.deepEqual(draftFacts(s),before);assert.equal(component.update({session:s,enabled:true,disabled:false}),false,'artifact refresh must keep choice/fingerprint');
 const a=result.artifact;assert.deepEqual(a,s.artifact);assert.ok(component.matches(a));assert.equal(a.routeAudition.mode,'custom');assert.deepEqual(a.routeAudition.stateIds,route.stateIds);assert.equal(a.routeAudition.sourceSha256,s.draft.draft_sha256);assert.equal(a.draftAudition.draftPlanSha256,s.draft.plan_sha256);assert.equal(a.draftAudition.documentRevision,s.draft.document_revision);assert.equal(a.revision,s.revision);
 const response=await fetch(c.origin+a.url,{headers:{'X-Bugu-Token':c.token,Connection:'close'},signal:AbortSignal.timeout(15000)});assert.equal(response.status,200);const bytes=Buffer.from(await response.arrayBuffer());assert.equal(bytes.length,a.bytes);assert.equal(hash(bytes),a.sha256);assert.equal(bytes.subarray(0,4).toString(),'RIFF');assert.ok(bytes.length>44);await writeFile(path.join(root,c.name+'-'+label+'.wav'),bytes);
 const count=native.length;assert.equal((await api(c,url,body)).operationId,result.id);assert.equal(native.length,count);return {session:s,body,artifact:a};
}
async function rejectStale(c,s,body,label){const count=native.length,ops=await readdir(path.join(c.workRoot,'operations'));const result=await api(c,`/api/sessions/${s.id}/draft-audition`,{...body,requestId:label},409);assert.ok(result.error.code);assert.equal(native.length,count);assert.deepEqual(await readdir(path.join(c.workRoot,'operations')),ops);return result.error.code;}
try{
 await persist('plan',{expectedCalls,profiles:['ordinary','cue','tempo'],executables:pins,projects,originalTrees:before,limitations:['Synthetic DOM is not an actual browser','WAV hash/header check is not independent PCM or device qualification']});
 for(let i=0;i<projects.length;i++){
  const name=['ordinary','cue','tempo'][i],workRoot=path.join(root,name),c={...(await startServer({workRoot,executables:pins,projects:[{id:name,name,path:projects[i]}]})),name,workRoot};owners.push(c);
  let s=(await op(c,'/api/sessions',{requestId:'open',projectId:name})).session;assert.equal(s.draft.schema,'bugu.sme.web-draft/v3');if(i===1)assert.ok(s.draft.cue_timing);if(i===2)assert.ok(s.draft.constant_tempo);
  view=new Element('section');const component=new RouteAudition(view,()=>{});component.update({session:s,enabled:true,disabled:false});selectRoute(component,s);
  const first=await audition(c,s,component,'clean');s=first.session;const originalSource=s.draft.draft_sha256,firstFingerprint=component.fingerprint(),selection=component.selection();
  const state=s.draft.states.find(state=>state.id===s.draft.initial_state),layer=state.layers[0],gainDb=layer.gain_db===-12?-15:-12;
  s=(await op(c,`/api/sessions/${s.id}/commands`,{requestId:'gain',expectedRevision:s.revision,action:{type:'set-layer-gain',stateId:state.id,segmentId:state.segment_id,layerId:layer.id,expectedGainDb:layer.gain_db,gainDb,expectedSourceSha256:s.draft.draft_sha256,expectedPolicySha256:s.draft.policy_sha256}})).session;
  assert.equal(component.update({session:s,enabled:true,disabled:false}),true);assert.notEqual(component.fingerprint(),firstFingerprint);assert.deepEqual(component.selection().stateIds,selection.stateIds);assert.equal(component.selection().mode,'custom');assert.notEqual(component.request().expectedSourceSha256,originalSource);assert.equal(s.artifact,null);assert.equal(component.matches(first.artifact),false);
  const rejectAfterGain=await rejectStale(c,s,first.body,'stale-after-gain'),second=await audition(c,s,component,'gain-draft');s=second.session;const secondFingerprint=component.fingerprint();
  s=(await op(c,`/api/sessions/${s.id}/commands`,{requestId:'undo',expectedRevision:s.revision,action:{type:'undo'}})).session;
  assert.equal(s.draft.draft_sha256,originalSource);assert.notEqual(s.draft.plan_sha256,first.session.draft.plan_sha256);assert.equal(s.draft.history_dirty,true);assert.equal(component.update({session:s,enabled:true,disabled:false}),true);assert.notEqual(component.fingerprint(),secondFingerprint);assert.deepEqual(component.selection().stateIds,selection.stateIds);assert.equal(component.selection().mode,'custom');assert.equal(s.artifact,null);
  // A route-only match may legitimately return true for the original source.
  // Actual draft authority must still reject its old revision and plan.
  assert.notEqual(first.artifact.revision,s.revision);assert.notEqual(first.artifact.draftAudition.draftPlanSha256,s.draft.plan_sha256);
  const rejectAfterUndo=await rejectStale(c,s,first.body,'stale-same-source'),third=await audition(c,s,component,'undo-draft');s=third.session;
  assert.notEqual(third.artifact.id,first.artifact.id);assert.notEqual(third.artifact.draftAudition.draftPlanSha256,first.artifact.draftAudition.draftPlanSha256);
  component.reset();assert.equal(component.selection().mode,'default');component.destroy();await c.close();c.closed=true;
  assert.deepEqual(await tree(projects[i]),before[i]);results.push({name,route:selection.stateIds,artifacts:[first.artifact,second.artifact,third.artifact],rejectAfterGain,rejectAfterUndo,originalUnchanged:true,componentRetention:true});await persist('results',results);
 }
 assert.equal(native.length,expectedCalls);assert.equal(closed,expectedCalls);for(const item of native){assert.equal(item.code,0);assert.equal(item.signal,null);}
 for(const [role,pin] of Object.entries(pins))assert.equal(hash(await readFile(pin.path)),pin.sha256,role);
 await persist('report',{status:'passed',profiles:results.length,realAuditions:9,nativeCalls:native.length,nativeExitZero:closed,staleRequestsRejectedBeforeOperation:6,originalsAndPinsUnchanged:true,actualBrowser:false,independentPcmOracle:false});console.log('PASS: synthetic production component retains routes through genuine HTTP/native gain, undo and 9 auditions.');
}catch(error){await persist('failure',{error:String(error),stack:error.stack});throw error;}finally{for(const c of owners)if(!c.closed){await c.close();c.closed=true;}cp.spawn=originalSpawn;syncBuiltinESMExports();await persist('native-calls',native);await persist('http-events',httpEvents);await persist('cleanup',{ownersClosed:owners.every(c=>c.closed),nativeCalls:native.length,nativeClosed:closed});}
