/** One production transform, shared by assembly, build and workspace preflight. */
import { stripTypeScriptTypes } from 'node:module';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import { readBounded, assert } from './safety.ts';
export const WEB_MODULES = Object.freeze(['authored_timing','authored_timing_table','fixed_meter','constant_tempo','media_catalog','app','recovery','live','graph_edge_live','graph_canvas','exit_cue_music_grid','source_waveform','route_audition','wav_preparation','quality_contract','runtime_timeline','runtime_timeline_contract']);
export const WEB_ASSETS = Object.freeze(['index.html','style.css','source_waveform.css','graph_canvas.css','runtime_timeline.css', ...WEB_MODULES.map(n => `${n}.js`)]);
export const webSource = (root, name) => path.join(root, ...(['authored_timing','fixed_meter','constant_tempo','quality_contract','runtime_timeline_contract'].includes(name) ? [] : ['web']), `${name}.ts`);
export function transformWebSource(input) {
  return stripTypeScriptTypes(input, { mode: 'strip', sourceUrl: 'bugu-web-editor/app.ts' }).replace(/from (['"])\.{1,2}\/authored_timing\.ts\1/g, "from './authored_timing.js'").replace(/from (['"])\.{1,2}\/fixed_meter\.ts\1/g, "from './fixed_meter.js'").replace(/from (['"])\.\/exit_cue_music_grid\.ts\1/g, "from './exit_cue_music_grid.js'").replace(/from (['"])\.{1,2}\/constant_tempo\.ts\1/g, "from './constant_tempo.js'").replace("from '../quality_contract.ts'", "from './quality_contract.js'").replace("from '../runtime_timeline_contract.ts'", "from './runtime_timeline_contract.js'");
}
export async function verifyWebAssets(root) {
  for (const name of WEB_ASSETS) { try { await readBounded(path.join(root,'web',name),1024*1024); } catch { assert(false,'workspace_missing_build','Production frontend asset is missing or unsafe.'); } }
  for (const name of WEB_MODULES) {
    const expected = transformWebSource((await readBounded(webSource(root,name),1024*1024)).toString('utf8'));
    assert((await readBounded(path.join(root,'web',`${name}.js`),1024*1024)).equals(Buffer.from(expected)), 'workspace_stale_build', 'Frontend differs from the production transform.');
  }
}
export async function generateWebAssets(root) {
  for (const name of WEB_MODULES) {
    const result = transformWebSource((await readBounded(webSource(root,name),1024*1024)).toString('utf8'));
    const target = path.join(root,'web',`${name}.js`), temporary = `${target}.${process.pid}.tmp`;
    await fs.writeFile(temporary,result,{flag:'wx',mode:0o600}); await fs.rename(temporary,target);
  }
}
