/** Real admission budget path; sparse occupancy, no replacement native invocation. */
import assert from 'node:assert/strict';
import {readFile,writeFile,mkdir,open,readdir,stat} from 'node:fs/promises';
import path from 'node:path';
import {startServer} from '../server.ts';
import {sha256} from '../safety.ts';
const [root,pins,project,input]=process.argv.slice(2);assert.ok(root&&pins&&project&&input);await mkdir(root,{mode:0o700});const executables=JSON.parse(await readFile(pins,'utf8')).executables,workRoot=path.join(root,'work');const server=await startServer({workRoot,executables,projects:[{id:'original',name:'Original',path:project}]});
async function api(url,body){const response=await fetch(server.origin+url,{method:body?'POST':'GET',headers:{'X-Bugu-Token':server.token,...(body?{Origin:server.origin,'Content-Type':'application/json'}:{})},...(body?{body:JSON.stringify(body)}:{})});assert.equal(response.status,body?202:200);return response.json();}
async function poll(id){for(let i=0;i<6200;i++){const op=await api('/api/operations/'+id);if(op.status!=='running')return op;await new Promise(r=>setTimeout(r,50));}throw Error('Deadline');}
try{
 const initial=await poll((await api('/api/sessions',{requestId:'open',projectId:'original'})).operationId);assert.equal(initial.status,'succeeded');const s=initial.session,instanceId=(await api('/api/recovery')).instanceId;
 const filler=path.join(workRoot,'test-budget-occupancy.sparse'),handle=await open(filler,'wx');try{await handle.truncate(177*1024*1024);await handle.sync();}finally{await handle.close();}
 const wav=await readFile(input),m={schema:'bugu.sme.media-update-upload/v1',requestId:'budget-rejection',name:'Must not be published',expectedRevision:s.revision,expectedDraftSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,acknowledged:true,soundId:s.draft.states[0].layers[0].sound_id,filename:'replacement.wav',bytes:wav.length,sha256:sha256(wav),license:'User declaration'};
 const json=Buffer.from(JSON.stringify(m)),head=Buffer.alloc(12);head.write('BUGUMED1');head.writeUInt32LE(json.length,8);const body=Buffer.concat([head,json,wav]);
 const response=await fetch(server.origin+`/api/sessions/${s.id}/update-media`,{method:'POST',headers:{Origin:server.origin,'Content-Type':'application/octet-stream','X-Bugu-Token':server.token,'X-Bugu-Request-Id':m.requestId,'X-Bugu-Import-Name':encodeURIComponent(m.name),'X-Bugu-Instance-Id':instanceId,'X-Bugu-Archive-Bytes':String(body.length),'X-Bugu-Archive-Sha256':sha256(body),'X-Bugu-Media-Manifest':encodeURIComponent(JSON.stringify(m))},body});assert.equal(response.status,202);const op=await poll((await response.json()).operationId);
 assert.equal(op.status,'failed');assert.equal(op.diagnostics[0].code,'work_limit');assert.equal(op.publication,undefined);assert.equal(op.session.projectId,s.projectId);assert.equal(op.session.revision,s.revision);const files=(await readdir(path.join(workRoot,'operations',op.id))).sort();assert.deepEqual(files,['operation.json','quarantine.json']);const st=await stat(filler);
 await writeFile(path.join(root,'report.json'),JSON.stringify({status:'passed',mediaToolSha256:executables.mediaUpdateV3.sha256,operationId:op.id,reservationBytes:80*1024*1024,ownerBytes:256*1024*1024,occupiedLogicalBytes:st.size,occupiedPhysicalBlocks:st.blocks,files,nativeMediaInvoked:false},null,2)+'\n');
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),stack:error.stack},null,2));throw error;}finally{await server.close();}
