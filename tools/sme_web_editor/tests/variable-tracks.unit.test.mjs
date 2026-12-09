import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import { writeFile, symlink } from 'node:fs/promises';
import { parseCommand, commandToPlanAction, validateDraft, projectPlanSchema, initialPlan, planFor } from '../server.ts';
import { fixtureDirectory } from './test-helpers.mjs';

const add = { type:'add-track', segmentId:'场景', layerId:'新音轨', soundId:'sound-15', expectedLayerCount:2 };
const remove = { type:'remove-track', layerId:'音轨', expectedSegmentId:'场景', expectedSoundId:'声音' };
function fixture(count = 3) {
  const raw={schema:'bugu.sme.web-draft/v2',base_project_sha256:'a'.repeat(64),draft_sha256:'b'.repeat(64),plan_sha256:'c'.repeat(64),document_revision:1,dirty:false,can_undo:false,can_redo:false,published:false,validation_status:'not_run',generation:0,scenes:[],available_sounds:[]};
  for(let scene=0;scene<4;scene++){
    const layers=[];
    for(let i=0;i<4;i++){const n=scene*4+i;const sound={id:`sound-${n}`,name:`Sound ${n}`,path:`media/${n}.wav`};if(i<count)layers.push({id:`layer-${n}`,name:`Layer ${n}`,sound_id:sound.id,sound_name:sound.name,path:sound.path,gain_db:0});else raw.available_sounds.push(sound);}
    raw.scenes.push({id:`scene-${scene}`,name:`Scene ${scene}`,layers});
  }
  const plan=initialPlan({baseHash:raw.base_project_sha256,planSchema:'bugu.sme.scene-edit/v2'});
  return {raw,plan};
}
const check=f=>validateDraft(f.raw,f.plan,f.raw.plan_sha256);
test('add and remove serialize only exact native preconditions',()=>{
  assert.deepEqual(commandToPlanAction(parseCommand(add),4),{operation:'add_track',document_id:1,expected_revision:4,swap:null,add_track:{segment:'场景',layer:'新音轨',sound:'sound-15',expected_layer_count:2}});
  assert.deepEqual(commandToPlanAction(parseCommand(remove),5),{operation:'remove_track',document_id:1,expected_revision:5,swap:null,remove_track:{layer:'音轨',expected_segment:'场景',expected_sound:'声音'}});
  for(const command of [add,remove]){
    for(const key of Object.keys(command)){const missing={...command};delete missing[key];assert.throws(()=>parseCommand(missing));}
    assert.throws(()=>parseCommand({...command,path:'media/x.wav'}));
    for(const key of Object.keys(command).filter(key=>key.endsWith('Id')))for(const bad of ['',null,17,'a\0b','é'.repeat(128)])assert.throws(()=>parseCommand({...command,[key]:bad}));
  }
  for(const bad of [0,4,5,-1,1.5,'2',null,true,NaN,Infinity])assert.throws(()=>parseCommand({...add,expectedLayerCount:bad}));
});
test('V2 preview accepts all bounded track counts with exactly sixteen retained sources',()=>{
  for(const count of [1,2,3,4]){const f=fixture(count);assert.equal(check(f),f.raw);assert.equal(f.raw.available_sounds.length,16-count*4);}
});
test('V1 cannot opt into V2 shape and V2 cannot return V1 authority',()=>{
  let f=fixture();f.plan.schema='bugu.sme.scene-edit/v1';assert.throws(()=>check(f));
  f=fixture(4);f.raw.schema='bugu.sme.web-draft/v1';assert.throws(()=>check(f));
  f=fixture(3);f.plan.schema='bugu.sme.scene-edit/v1';f.raw.schema='bugu.sme.web-draft/v1';delete f.raw.available_sounds;assert.throws(()=>check(f));
  f=fixture(4);f.plan.schema='bugu.sme.scene-edit/v1';f.raw.schema='bugu.sme.web-draft/v1';delete f.raw.available_sounds;assert.equal(check(f),f.raw);
});
test('V2 preview rejects empty/oversized scenes and missing, duplicate or unsafe sources',()=>{
  const changes=[f=>f.raw.scenes.pop(),f=>f.raw.scenes[0].layers=[],f=>f.raw.scenes[0].layers.push(...f.raw.scenes[1].layers),f=>delete f.raw.available_sounds,f=>f.raw.available_sounds.pop(),f=>f.raw.available_sounds.push({id:'extra',name:'extra',path:'media/extra.wav'}),f=>f.raw.available_sounds[0].id=f.raw.scenes[0].layers[0].sound_id,f=>f.raw.available_sounds[0].id=f.raw.available_sounds[1].id,f=>f.raw.available_sounds[0].extra=true,f=>delete f.raw.available_sounds[0].name];
  for(const change of changes){const f=fixture();change(f);assert.throws(()=>check(f));}
  for(const bad of ['/tmp/x','../x','media//x','media\\x','media/x\n']){const f=fixture();f.raw.available_sounds[0].path=bad;assert.throws(()=>check(f));}
});
test('only explicit metadata V2 selects V2, without reading music source',async()=>{
  const root=await fixtureDirectory('metadata-schema');const file=path.join(root,'scene-author-v1.json');
  assert.equal(await projectPlanSchema(root),'bugu.sme.scene-edit/v1');
  for(const schema of ['bugu.sme.scene-author/v1','bugu.sme.scene-author/v3',undefined]){await writeFile(file,JSON.stringify({schema}));assert.equal(await projectPlanSchema(root),'bugu.sme.scene-edit/v1');}
  await writeFile(file,JSON.stringify({schema:'bugu.sme.scene-author/v2'}));assert.equal(await projectPlanSchema(root),'bugu.sme.scene-edit/v2');
  await writeFile(file,'{broken');await assert.rejects(projectPlanSchema(root));
  const linkRoot=await fixtureDirectory('metadata-symlink');await symlink(file,path.join(linkRoot,'scene-author-v1.json'));await assert.rejects(projectPlanSchema(linkRoot));
});
test('initial and replay plans preserve metadata capability and action history after roundtrip',()=>{
  for(const schema of ['bugu.sme.scene-edit/v1','bugu.sme.scene-edit/v2']){
    const project={baseHash:'a'.repeat(64),planSchema:schema};assert.equal(initialPlan(project).schema,schema);
    const actions=schema.endsWith('/v2')?[commandToPlanAction(parseCommand(remove),1),commandToPlanAction(parseCommand(add),2)]:[];
    const session=JSON.parse(JSON.stringify({project,actions,draft:{document_revision:actions.length+1}}));
    const plan=planFor(session);assert.equal(plan.schema,schema);assert.deepEqual(plan.actions.slice(0,-1),actions);assert.equal(plan.actions.at(-1).expected_revision,actions.length+1);
  }
});
