/** Generated production JS component with real local JSON file round trips.
 * Synthetic DOM only: no browser download/file-picker, HTTP or native audio.
 * node route-notebook-generated.integration.mjs FRESH_EVIDENCE_ROOT
 */
import assert from 'node:assert/strict';
import {mkdir,writeFile,readFile} from 'node:fs/promises';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {RouteAudition} from '../web/route_audition.js';
import {constantTempoFacts} from '../constant_tempo.ts';
import {verifyWebAssets} from '../web_assets.mjs';
const root=path.resolve(process.argv[2]);await mkdir(root,{mode:0o700});
await verifyWebAssets(path.resolve(import.meta.dirname,'..'));
const hash=b=>createHash('sha256').update(b).digest('hex');
class Element{
 constructor(tag){this.tag=tag;this.children=[];this.dataset={};this.events=new Map();this.disabled=false;this.value='';this.files=[];}
 append(...children){this.children.push(...children);}replaceChildren(...children){this.children=children;}setAttribute(){}focus(){}
 addEventListener(type,fn){const list=this.events.get(type)||[];list.push(fn);this.events.set(type,list);}
 emit(type){for(const fn of this.events.get(type)||[])fn({preventDefault(){}});}
 click(){if(this.tag==='a')downloads.push({href:this.href,name:this.download});else this.emit('click');}
}
let host;const blobs=new Map(),downloads=[],revoked=[],reports=[];let counter=0;
const originalCreate=URL.createObjectURL,originalRevoke=URL.revokeObjectURL;
URL.createObjectURL=blob=>{const url='blob:notebook-'+counter++;blobs.set(url,blob);return url;};URL.revokeObjectURL=url=>revoked.push(url);
const find=id=>{const visit=e=>e.id===id?e:e.children.map(visit).find(Boolean);return visit(host);};
globalThis.document={createElement:tag=>new Element(tag),getElementById:find};
const settle=()=>new Promise(r=>setTimeout(r,5));
function snapshot(profile){
 const draft={schema:'bugu.sme.web-draft/v3',base_project_sha256:'1'.repeat(64),draft_sha256:'2'.repeat(64),policy_sha256:'3'.repeat(64),authority_sha256:'4'.repeat(64),saved_revision:1,document_revision:1,generation:0,initial_state:'start',states:['start','middle','end'].map(id=>({id,name:id,segment_id:'segment-'+id,layers:[]})),edges:[{id:'first',from:'start',to:'middle'},{id:'last',from:'middle',to:'end'},{id:'back',from:'middle',to:'start'},{id:'direct',from:'start',to:'end'}],route:{state_ids:['start','middle','end'],edge_ids:['first','last']}};
 if(profile==='cue')draft.cue_timing={schema:'bugu.sme.exit-cue-timing/v1',sample_rate:48000,ppq:960,bpm:120,frames_per_tick:25,min_tick:2880,max_tick:4608,states:draft.states.map(s=>({state:s.id,segment:s.segment_id,cue:'exit-'+s.id,tick:3840,frame:96000}))};
 if(typeof profile==='number')draft.constant_tempo=constantTempoFacts(profile);
 return {id:'original-'+profile,projectId:'source-'+profile,revision:1,generation:0,actionCount:0,saved:true,draft};
}
try{
 for(const profile of ['ordinary','cue',120,125,128,144,150]){
  const session=snapshot(profile),before=JSON.stringify(session);host=new Element('section');let selections=0;
  const component=new RouteAudition(host,()=>selections++);component.update({session,enabled:true,disabled:false});
  find('route-audition-mode').value='custom';find('route-audition-mode').emit('change');
  const save=name=>{find('route-bookmark-name').value=name;find('route-bookmark-form').emit('submit');};save('Zero');
  for(const id of ['first','back','first','last']){find('route-audition-next').value=id;find('route-audition-form').emit('submit');}save('Repeated branch');
  const selected=component.fingerprint(),changes=selections;find('route-notebook-export').emit('click');assert.equal(component.fingerprint(),selected);assert.equal(selections,changes);
  const download=downloads.at(-1),text=await blobs.get(download.href).text();await settle();assert.ok(revoked.includes(download.href));assert.equal(download.name,'bugu-route-notebook.json');
  const file=path.join(root,String(profile)+'-routes.json');await writeFile(file,text,{flag:'wx'});const bytes=await readFile(file);assert.equal(bytes.toString(),text);assert.equal(JSON.stringify(session),before);
  const copy=structuredClone(session);copy.id='reopened-'+profile;copy.projectId='copy-'+profile;copy.draft.base_project_sha256='5'.repeat(64);copy.draft.authority_sha256='6'.repeat(64);copy.draft.draft_sha256='7'.repeat(64);if(copy.draft.cue_timing){copy.draft.cue_timing.states[0].tick=2880;copy.draft.cue_timing.states[0].frame=72000;}
  component.update({session:copy,enabled:true,disabled:false});assert.equal(find('route-bookmark-list').children.length,0);const newFingerprint=component.fingerprint();
  find('route-notebook-file').files=[new File([bytes],path.basename(file),{type:'application/json'})];find('route-notebook-file').emit('change');await settle();assert.equal(find('route-notebook-preview').children.length,2);assert.equal(find('route-bookmark-list').children.length,0);
  const confirm=find('route-notebook-import');confirm.emit('click');confirm.emit('click');assert.equal(find('route-bookmark-list').children.length,2);assert.equal(component.fingerprint(),newFingerprint);assert.equal(selections,changes);
  find('route-bookmark-use-1').emit('click');const request=component.request();assert.deepEqual(request.stateIds,['start','middle','start','middle','end']);assert.equal(request.expectedSourceSha256,copy.draft.draft_sha256);assert.equal(request.expectedPolicySha256,copy.draft.policy_sha256);assert.equal(selections,changes+1);
  reports.push({profile,filename:path.basename(file),bytes:bytes.length,sha256:hash(bytes),request,originalUnchanged:true,duplicateConfirmNoOp:true,downloadRevoked:true});component.destroy();assert.equal(host.children.length,0);
 }
 await writeFile(path.join(root,'report.json'),JSON.stringify({status:'passed',profiles:reports,generatedWebAssetsVerified:true,genuineNativeCalls:0,syntheticDOM:true,actualBrowser:false,http:false,audioQualification:false},null,2)+'\n');
 console.log('PASS: seven generated-JS notebook file round trips; explicit preview/import/recall, exact current request hashes. Synthetic DOM only.');
}catch(error){await writeFile(path.join(root,'failure.json'),JSON.stringify({error:String(error),stack:error.stack,completedProfiles:reports},null,2)+'\n');throw error;}
finally{URL.createObjectURL=originalCreate;URL.revokeObjectURL=originalRevoke;delete globalThis.document;}
