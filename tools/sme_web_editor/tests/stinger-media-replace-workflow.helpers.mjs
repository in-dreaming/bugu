/** Qualification-only independent assertions. No production validators or native calls. */
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import path from 'node:path';
import {hash} from './constant-tempo-stinger-workflow.helpers.mjs';
export function canonicalReplacement(bytes) {
 assert.ok(Buffer.isBuffer(bytes));assert.ok(bytes.length>=46&&bytes.length<=96044);
 assert.equal(bytes.toString('ascii',0,4),'RIFF');assert.equal(bytes.readUInt32LE(4),bytes.length-8);
 assert.equal(bytes.toString('ascii',8,16),'WAVEfmt ');assert.equal(bytes.readUInt32LE(16),16);
 assert.equal(bytes.readUInt16LE(20),1);assert.equal(bytes.readUInt16LE(22),1);assert.equal(bytes.readUInt32LE(24),48000);
 assert.equal(bytes.readUInt32LE(28),96000);assert.equal(bytes.readUInt16LE(32),2);assert.equal(bytes.readUInt16LE(34),16);
 assert.equal(bytes.toString('ascii',36,40),'data');assert.equal(bytes.readUInt32LE(40),bytes.length-44);assert.equal((bytes.length-44)%2,0);
 return {frames:(bytes.length-44)/2,inputBytes:bytes.length,inputSha256:hash(bytes)};
}
export function assertFreshReplacement(before,after,bytes) {
 const media=canonicalReplacement(bytes),old=JSON.parse(before.stinger_overlay.definition),next=JSON.parse(after.stinger_overlay.definition);
 assert.notEqual(media.inputSha256,old.audio_sha256);assert.equal(next.audio_sha256,media.inputSha256);assert.equal(next.frames,media.frames);
 const omitMedia=x=>Object.fromEntries(Object.entries(x).filter(([k])=>!['audio_sha256','frames'].includes(k)));
 assert.deepEqual(omitMedia(next),omitMedia(old),'Only resident media hash and frame count may change in overlay');
 for(const field of ['states','edges','initial_state','author_layout','constant_tempo','policy_sha256'])assert.deepEqual(after[field],before[field],field);
 assert.equal(after.states.reduce((n,s)=>n+s.layers.length,0),16);
 assert.equal(after.generation,0);assert.equal(after.saved_revision,1);assert.equal(after.document_revision,1);
 for(const field of ['dirty','source_dirty','history_dirty','can_undo','can_redo'])assert.equal(after[field],false,field);
 assert.equal(after.base_project_sha256,after.draft_sha256);
 return {oldOverlay:old,newOverlay:next,...media};
}
export async function assertSceneMediaPreserved(beforeRoot,afterRoot,relativePaths) {
 assert.equal(relativePaths.length,16);assert.equal(new Set(relativePaths).size,16);const out=[];
 for(const rel of relativePaths){assert.ok(!path.isAbsolute(rel)&&!rel.split(/[\\/]/).includes('..'));const a=await readFile(path.join(beforeRoot,rel)),b=await readFile(path.join(afterRoot,rel));assert.deepEqual(b,a,rel);out.push({path:rel,sha256:hash(a),bytes:a.length});}
 return out;
}
export function assertIndependentPcm(report,frames) {
 assert.equal(report.schema,'bugu.sme.scene-constant-tempo-stinger-oracle/v1');assert.equal(report.result,'passed');
 assert.equal(report.scene.metrics.mismatched_samples,0);assert.equal(report.overlay.compared_overlay_frames,frames);
 assert.equal(report.overlay.compared_overlay_samples,frames*2);assert.equal(report.overlay.onset_preceding_sample_compared,true);assert.equal(report.overlay.terminal_following_sample_compared,true);
}
