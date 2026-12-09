// Explicit V2 integration: one requested fixture save-as, preview-only recovery, no runtime.
import assert from 'node:assert/strict';
import {fork} from 'node:child_process';
import {once} from 'node:events';
import {readFile,writeFile,mkdir,cp,readdir} from 'node:fs/promises';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';
const here=path.dirname(fileURLToPath(import.meta.url));
assert.equal(process.argv.length,5,'Usage: node restart-v2.integration.mjs FRESH_EVIDENCE_ROOT TOOL_PINS_JSON SOURCE_PROJECT');
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
const hash=bytes=>createHash('sha256').update(bytes).digest('hex');
const pins=JSON.parse(await readFile(path.resolve(process.argv[3]),'utf8')).executables;
const label='actual';const runs=path.join(root,label);await mkdir(runs);
const original=path.join(runs,'original');await cp(path.resolve(process.argv[4]),original,{recursive:true,errorOnExist:true});
const projectBefore=await readFile(path.join(original,'project.toml'));
const events=[];const children=[];
async function launch(name,recoverFrom){
 const config={workRoot:path.join(runs,name),executables:{author:pins.author,preview:pins.preview,runtime:pins.runtime},projects:[{id:'original',name:'Restart Test',path:original}],...(recoverFrom?{recoverFrom}:{} )};
 const filename=path.join(runs,`${name}-config.json`);await writeFile(filename,JSON.stringify(config));
 const child=fork(path.join(here,'restart-child.mjs'),[filename],{stdio:['ignore','ignore','pipe','ipc']});children.push(child);let stderr='';child.stderr.on('data',c=>stderr+=c);
 const msg=await Promise.race([once(child,'message').then(([m])=>m),once(child,'exit').then(([code])=>{throw Error(`server exit ${code}: ${stderr}`);})]);
 const ctx={...msg,child,config,async stop(){child.send('stop');await once(child,'exit');await writeFile(path.join(runs,`${name}-stderr.log`),stderr);}};
 events.push({event:'launch',name,pid:msg.pid});return ctx;
}
async function api(ctx,url,body){const response=await fetch(ctx.origin+url,{method:body?'POST':'GET',headers:{'X-Bugu-Token':ctx.token,...(body?{Origin:ctx.origin,'Content-Type':'application/json'}:{})},...(body?{body:JSON.stringify(body)}:{})});const value=await response.json();assert.equal(response.status,body?202:200,JSON.stringify(value));return value;}
async function operation(ctx,url,body){const {operationId}=await api(ctx,url,body);for(let i=0;i<150;i++){const op=await api(ctx,`/api/operations/${operationId}`);if(op.status!=='running'){events.push({event:'operation',id:operationId,kind:op.kind,status:op.status,diagnostics:op.diagnostics});return op;}await new Promise(r=>setTimeout(r,200));}throw Error('operation deadline');}
try{
 const first=await launch('first');let op=await operation(first,'/api/sessions',{projectId:'original',requestId:'open-original'});assert.equal(op.status,'succeeded');let session=op.session;
 assert.equal(session.draft.schema,'bugu.sme.web-draft/v2');
 const sourceScene=session.draft.scenes.find(s=>s.layers.length>1);const destinationScene=session.draft.scenes.find(s=>s.id!==sourceScene.id&&s.layers.length<4);assert.ok(destinationScene);
 const removed=sourceScene.layers[0];
 for(const [requestId,action] of [
  ['remove-track',{type:'remove-track',layerId:removed.id,expectedSegmentId:sourceScene.id,expectedSoundId:removed.sound_id}],
  ['add-track',{type:'add-track',layerId:'restart-v2-restored-track',segmentId:destinationScene.id,soundId:removed.sound_id,expectedLayerCount:destinationScene.layers.length}],
  ['undo-add',{type:'undo'}],['redo-add',{type:'redo'}],
  ['gain-new',{type:'gain',layerId:'restart-v2-restored-track',expectedGainDb:0,gainDb:-12}],
 ]){
  op=await operation(first,`/api/sessions/${session.id}/commands`,{requestId,expectedRevision:session.revision,action});assert.equal(op.status,'succeeded');session=op.session;
 }
 assert.equal(session.draft.dirty,true);const wanted=session.draft.draft_sha256;
 const expectedScenes=session.draft.scenes;const expectedAvailable=session.draft.available_sounds;
 await first.stop();events.push({event:'first_stopped',pid:first.pid});
 const second=await launch('second',first.config.workRoot);assert.notEqual(first.pid,second.pid);assert.notEqual(first.token,second.token);
 const discovered=await api(second,'/api/recovery');assert.equal(discovered.diskRecovery.status,'available');assert.equal(discovered.diskRecovery.candidates.length,1);assert.equal((await readdir(path.join(second.config.workRoot,'operations'))).length,0);
 const id=discovered.diskRecovery.candidates[0].id;
 op=await operation(second,'/api/recovery/restore',{candidateId:id,requestId:'explicit-restore'});assert.equal(op.status,'succeeded');assert.equal(op.session.draft.draft_sha256,wanted);assert.equal(op.session.draft.scenes.flatMap(s=>s.layers).find(l=>l.id==='restart-v2-restored-track').gain_db,-12);assert.deepEqual(op.session.draft.scenes,expectedScenes);assert.deepEqual(op.session.draft.available_sounds,expectedAvailable);assert.equal(op.session.draft.schema,'bugu.sme.web-draft/v2');assert.equal(op.session.validation.status,'not_run');assert.equal(op.session.artifact,null);assert.equal(op.publication,undefined);
 const same=await api(second,'/api/recovery/restore',{candidateId:id,requestId:'explicit-restore'});assert.equal(same.operationId,op.id);assert.equal((await readdir(path.join(second.config.workRoot,'operations'))).length,1);
 await second.stop();
 // Same dirty draft survives a second process transition without published outputs.
 const third=await launch('third',second.config.workRoot);const again=await api(third,'/api/recovery');assert.equal(again.diskRecovery.candidates.length,1);
 op=await operation(third,'/api/recovery/restore',{candidateId:again.diskRecovery.candidates[0].id,requestId:'restore-third'});assert.equal(op.status,'succeeded');assert.equal(op.session.draft.draft_sha256,wanted);await third.stop();
 // Establish a real saved derived branch, then recover its dirty successor twice.
 const derived=await launch('derived-first');let branch=await operation(derived,'/api/sessions',{projectId:'original',requestId:'open-derived-base'});let ds=branch.session;const dl=ds.draft.scenes.flatMap(s=>s.layers)[0];
 branch=await operation(derived,`/api/sessions/${ds.id}/commands`,{requestId:'edit-derived-base',expectedRevision:ds.revision,action:{type:'gain',layerId:dl.id,expectedGainDb:dl.gain_db,gainDb:dl.gain_db===-13?-14:-13}});ds=branch.session;
 branch=await operation(derived,`/api/sessions/${ds.id}/save-as`,{requestId:'explicit-fixture-save',expectedRevision:ds.revision,name:'V2 recovery fixture'});assert.equal(branch.status,'succeeded');assert.equal(branch.publication.status,'observed');ds=branch.session;
 const current=ds.draft.scenes.flatMap(s=>s.layers).find(l=>l.id===dl.id);
 branch=await operation(derived,`/api/sessions/${ds.id}/commands`,{requestId:'edit-saved-branch',expectedRevision:ds.revision,action:{type:'gain',layerId:dl.id,expectedGainDb:current.gain_db,gainDb:-17}});ds=branch.session;const derivedHash=ds.draft.draft_sha256;await derived.stop();
 let prior=derived;
 for(const name of ['derived-second','derived-third']){const next=await launch(name,prior.config.workRoot);const view=await api(next,'/api/recovery');assert.equal(view.diskRecovery.candidates.length,1);assert.equal((await readdir(path.join(next.config.workRoot,'operations'))).length,0);branch=await operation(next,'/api/recovery/restore',{requestId:`restore-${name}`,candidateId:view.diskRecovery.candidates[0].id});assert.equal(branch.status,'succeeded');assert.equal(branch.session.draft.draft_sha256,derivedHash);assert.equal(branch.session.draft.schema,'bugu.sme.web-draft/v2');assert.equal(branch.publication,undefined);assert.ok(branch.session.projectLocation.endsWith('/recovered-project'));await next.stop();prior=next;}
 // Mutate only this isolated fixture. Old source hash must prevent restoration.
 await writeFile(path.join(original,'project.toml'),Buffer.concat([projectBefore,Buffer.from('\n# external writer change\n')]));
 const conflict=await launch('conflict',first.config.workRoot);const beforeConflict=await api(conflict,'/api/recovery');op=await operation(conflict,'/api/recovery/restore',{candidateId:beforeConflict.diskRecovery.candidates[0].id,requestId:'restore-conflict'});assert.equal(op.status,'failed');assert.equal(op.diagnostics[0].code,'recovery_source_conflict');assert.equal(op.publication,undefined);await conflict.stop();
 // Genuine idle-process crash after a fully persisted preview session.
 await writeFile(path.join(original,'project.toml'),projectBefore);
 const crashed=await launch('crashed');op=await operation(crashed,'/api/sessions',{projectId:'original',requestId:'open-before-crash'});assert.equal(op.status,'succeeded');
 crashed.child.kill('SIGKILL');await once(crashed.child,'exit');
 const afterCrash=await launch('after-crash',crashed.config.workRoot);const crashView=await api(afterCrash,'/api/recovery');assert.equal(crashView.diskRecovery.status,'available');
 op=await operation(afterCrash,'/api/recovery/restore',{candidateId:crashView.diskRecovery.candidates[0].id,requestId:'restore-after-crash'});assert.equal(op.status,'succeeded');await afterCrash.stop();
 // Synthetic uncertainty is isolated from every genuine operation receipt.
 const synthetic=path.join(runs,'synthetic-unknown');await cp(first.config.workRoot,synthetic,{recursive:true,errorOnExist:true});
 const operationNames=await readdir(path.join(synthetic,'operations'));const receiptPath=path.join(synthetic,'operations',operationNames[0],'operation.json');const receipt=JSON.parse(await readFile(receiptPath,'utf8'));
 receipt.status='failed';receipt.phase='custody-unknown';receipt.publication={status:'unknown'};await writeFile(receiptPath,JSON.stringify(receipt));
 const syntheticBefore=hash(await readFile(receiptPath));const blocked=await launch('blocked',synthetic);const blockedView=await api(blocked,'/api/recovery');assert.equal(blockedView.diskRecovery.status,'blocked');assert.ok(blockedView.diskRecovery.issues.some(i=>i.code==='prior_publication_unknown'));
 const denied=await fetch(blocked.origin+'/api/recovery/restore',{method:'POST',headers:{'X-Bugu-Token':blocked.token,Origin:blocked.origin,'Content-Type':'application/json'},body:JSON.stringify({candidateId:blockedView.diskRecovery.candidates[0].id,requestId:'must-not-replay'})});assert.equal(denied.status,409);assert.equal((await denied.json()).error.code,'recovery_unresolved');assert.equal((await readdir(path.join(blocked.config.workRoot,'operations'))).length,0);await blocked.stop();assert.equal(hash(await readFile(receiptPath)),syntheticBefore);
 await writeFile(path.join(root,`${label}-report.json`),JSON.stringify({status:'passed',different_processes:true,v2_remove_add_undo_redo_gain_preserved:true,new_tokens:true,automatic_jobs:0,music_workers:0,explicit_fixture_publications:1,recovery_publication_attempts:0,derived_twice_restored:true,dirty_draft_sha256:wanted,external_source_conflict_rejected:true,idle_process_crash_recovery:true,synthetic_unknown_custody_blocks_without_jobs:true,events},null,2)+'\n');
 console.log('actual process restart / explicit preview restore / exact retry / second restart / source conflict: PASS');
}catch(error){await writeFile(path.join(root,`${label}-failure.json`),JSON.stringify({error:String(error),events},null,2));throw error;}finally{for(const child of children)if(child.exitCode===null)child.kill('SIGTERM');}
