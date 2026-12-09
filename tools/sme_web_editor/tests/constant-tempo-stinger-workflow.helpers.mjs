/** Test-only immutable fixture/evidence helpers. No native calls or production validators. */
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile,readdir,mkdir,cp,writeFile} from 'node:fs/promises';
import path from 'node:path';
export const hash=b=>createHash('sha256').update(b).digest('hex');
export const json=async p=>JSON.parse(await readFile(p,'utf8'));
export const persist=(p,v)=>writeFile(p,JSON.stringify(v,null,2)+'\n',{flag:'wx',mode:0o600});
// Keep qualification batches explicit and finite, with no synthetic fixture fallback.
export function workflowPlan(projects){
 const bpms=projects.map(p=>p.bpm);
 assert.ok([[128,150],[120,125,144]].some(batch=>JSON.stringify(batch)===JSON.stringify(bpms)),
  'Require ordered BPM batch [128,150] or [120,125,144]');
 // Each missing publisher/runtime case opens (read + preview) and edits (preview).
 // Each complete BPM workflow uses 22 editor native calls, 3 PCM oracles, and 1 relocated runtime.
 return {bpms,missingPinFixtureId:'fixture-'+bpms[0],expectedNativeInvocations:6+26*bpms.length};
}
export async function tree(root){const files=[];async function walk(d){for(const e of await readdir(d,{withFileTypes:true})){const p=path.join(d,e.name);assert.ok(e.isDirectory()||e.isFile(),'No symlinks/special files');if(e.isDirectory())await walk(p);else{const b=await readFile(p);files.push({path:path.relative(root,p),bytes:b.length,sha256:hash(b)});}}}await walk(root);files.sort((a,b)=>a.path.localeCompare(b.path));return {sha256:hash(JSON.stringify(files)),files};}
export async function copyFixture(source,target){const before=await tree(source);await cp(source,target,{recursive:true,errorOnExist:true,force:false});assert.deepEqual(await tree(target),before);assert.deepEqual(await tree(source),before);return {source,target,before};}
export async function pin(p){const b=await readFile(p.path);assert.equal(hash(b),p.sha256);assert.equal(b.subarray(0,4).toString('hex'),'7f454c46');return p;}
// Independent bounded stored-ZIP reader: production archives intentionally use STORE.
export async function extractStoredZip(bytes,target){await mkdir(target,{mode:0o700});const end=bytes.length-22;assert.equal(bytes.readUInt32LE(end),0x06054b50);assert.equal(bytes.readUInt16LE(end+20),0);const count=bytes.readUInt16LE(end+10),central=bytes.readUInt32LE(end+16);let pos=0;const names=new Set();for(let i=0;i<count;i++){assert.equal(bytes.readUInt32LE(pos),0x04034b50);assert.equal(bytes.readUInt16LE(pos+6),0x800);assert.equal(bytes.readUInt16LE(pos+8),0);const size=bytes.readUInt32LE(pos+18),len=bytes.readUInt16LE(pos+26),extra=bytes.readUInt16LE(pos+28);assert.equal(size,bytes.readUInt32LE(pos+22));const name=bytes.subarray(pos+30,pos+30+len).toString('utf8');assert.ok(/^[A-Za-z0-9_.\/-]+$/.test(name)&&!name.startsWith('/')&&!name.split('/').includes('..')&&!names.has(name));names.add(name);const begin=pos+30+len+extra;assert.ok(begin+size<=central);if(name.endsWith('/')){assert.equal(size,0);await mkdir(path.join(target,name),{recursive:true,mode:0o700});}else{await mkdir(path.dirname(path.join(target,name)),{recursive:true,mode:0o700});await writeFile(path.join(target,name),bytes.subarray(begin,begin+size),{flag:'wx',mode:0o600});}pos=begin+size;}assert.equal(pos,central);return [...names];}
