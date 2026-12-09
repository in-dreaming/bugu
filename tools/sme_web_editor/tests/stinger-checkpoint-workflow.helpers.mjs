/** Test-only checkpoint assertions, no native or production validation calls. */
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import path from 'node:path';
import {hash} from './constant-tempo-stinger-workflow.helpers.mjs';
export function assertCheckpointBaseline(before,after){
 assert.equal(after.draft_sha256,before.draft_sha256);assert.equal(after.base_project_sha256,before.draft_sha256);
 for(const k of ['constant_tempo','states','edges','initial_state','author_layout','policy_sha256','stinger_overlay','route','script_sha256'])assert.deepEqual(after[k],before[k],k);
 assert.equal(after.generation,0);assert.equal(after.saved_revision,1);assert.equal(after.document_revision,1);
 for(const k of ['dirty','source_dirty','history_dirty','can_undo','can_redo'])assert.equal(after[k],false,k);
 assert.equal(after.states.reduce((n,s)=>n+s.layers.length,0),16);
}
export function assertCheckpointMatrix(s,bpm){
 if(bpm===128){assert.equal(s.draft.generation,8);assert.equal(s.actionCount,0);assert.equal(s.draft.dirty,false);}
 else {assert.equal(bpm,150);assert.equal(s.draft.generation,1);assert.equal(s.actionCount,5);assert.equal(s.draft.source_dirty,true);assert.equal(s.draft.history_dirty,true);assert.notEqual(s.draft.draft_sha256,s.draft.base_project_sha256);assert.equal(s.draft.can_redo,true);}
}
export async function assertAllWavs(beforeRoot,afterRoot,paths){assert.equal(paths.length,17);assert.equal(new Set(paths).size,17);const rows=[];for(const rel of paths){assert.ok(!path.isAbsolute(rel)&&!rel.split(/[\\/]/).includes('..'));const a=await readFile(path.join(beforeRoot,rel)),b=await readFile(path.join(afterRoot,rel));assert.deepEqual(a,b,rel);rows.push({path:rel,sha256:hash(a),bytes:a.length});}return rows;}
