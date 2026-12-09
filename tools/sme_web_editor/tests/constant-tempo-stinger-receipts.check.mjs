// Read-only qualification of existing native evidence. No subprocess or fixture generation.
// Usage: node constant-tempo-stinger-receipts.check.mjs DRAFT_JSON AUTHOR_RESULT_JSON BUNDLE_DIR RENDER_DIR
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import {SCENE_FILES,OUTER_FILES,RENDER_FILES,exactInventory,validateConstantTempoStingerBundle,validateConstantTempoStingerRuntime,validateConstantTempoStingerArtifacts} from '../constant_tempo_stinger_bundle.ts';
import {sha256,readBounded} from '../safety.ts';
const [draftPath,authorPath,bundleDir,renderDir,...extra]=process.argv.slice(2);
assert.ok(draftPath&&authorPath&&bundleDir&&renderDir&&!extra.length,'Four explicit native evidence inputs are required.');
const draftBytes=await readBounded(path.resolve(draftPath),256*1024),authorBytes=await readBounded(path.resolve(authorPath),64*1024);
const draft=JSON.parse(draftBytes),summary=JSON.parse(authorBytes);
exactInventory(fs.readdirSync(bundleDir),[...OUTER_FILES,'scene']);exactInventory(fs.readdirSync(path.join(bundleDir,'scene')),SCENE_FILES);exactInventory(fs.readdirSync(renderDir),RENDER_FILES);
const scene={},outer={},render={};
for(const name of SCENE_FILES)scene[name]=await readBounded(path.resolve(bundleDir,'scene',name),16*1024*1024);
for(const name of OUTER_FILES)outer[name]=await readBounded(path.resolve(bundleDir,name),128*1024);
for(const name of RENDER_FILES)render[name]=await readBounded(path.resolve(renderDir,name),8*1024*1024);
const trigger=JSON.parse(outer['envelope.json']).trigger_at_frame;
const facts=validateConstantTempoStingerBundle(summary,draft,outer,scene,trigger,outer['project.toml'],outer['overlay.wav']);
validateConstantTempoStingerArtifacts(render,outer,scene);
const report=JSON.parse(render['report.json']);const execution=validateConstantTempoStingerRuntime(report,draft,facts,render['output.wav']);
const rejected=[];
for(const [label,change] of [['onset',r=>r.overlay.effective_frame++],['phase',r=>r.overlay.phase_asset_generation='ffffffffffffffff'],['ack',r=>r.overlay.acknowledged=false],['terminal',r=>r.overlay.boundary_frame++]]){const r=structuredClone(report);change(r);assert.throws(()=>validateConstantTempoStingerRuntime(r,draft,facts,render['output.wav']),label);rejected.push(label);}
const audio=Buffer.from(outer['overlay.wav']);audio[44]^=1;assert.throws(()=>validateConstantTempoStingerBundle(summary,draft,{...outer,'overlay.wav':audio},scene,trigger,outer['project.toml'],audio));rejected.push('audio_hash');
assert.throws(()=>validateConstantTempoStingerArtifacts({...render,'report.json':Buffer.from('{}')},outer,scene));rejected.push('artifact_hash');
assert.throws(()=>validateConstantTempoStingerArtifacts({...render,'unexpected.json':Buffer.from('{}')},outer,scene));rejected.push('artifact_inventory');
console.log(JSON.stringify({schema:'bugu.sme.web-constant-tempo-stinger-receipt-check/v1',result:'passed',scope:'read_only_existing_native_receipts_not_new_execution_or_PCM_oracle',draft_sha256:sha256(draftBytes),author_result_sha256:sha256(authorBytes),envelope_sha256:facts.envelopeHash,report_sha256:sha256(render['report.json']),wav_sha256:sha256(render['output.wav']),execution,rejected},null,2));
