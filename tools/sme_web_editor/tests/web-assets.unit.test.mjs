import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { transformWebSource, WEB_MODULES, WEB_ASSETS, webSource } from '../web_assets.mjs';

test('constant tempo production imports resolve to the served JavaScript module', () => {
  for (const specifier of ['./constant_tempo.ts', '../constant_tempo.ts']) {
    const output = transformWebSource(`import { sameConstantTempo } from '${specifier}';\nexport const same = sameConstantTempo;`);
    assert.match(output, /from '\.\/constant_tempo\.js'/);
    assert.doesNotMatch(output, /from ['"][^'"]+\.ts['"]/);
  }
});

test('all production frontend static imports stay inside the served asset set', async () => {
  const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
  const assets = new Set(WEB_ASSETS.map(name => `/${name}`));
  const sources = Object.fromEntries(await Promise.all(WEB_MODULES.map(async name => [name, transformWebSource(await readFile(webSource(root, name), 'utf8'))])));
  // Parse real generated modules without evaluating browser application code.
  const parsed = spawnSync(process.execPath, ['--experimental-vm-modules', '--input-type=module', '-e',
    `import vm from 'node:vm';import fs from 'node:fs';const sources=JSON.parse(fs.readFileSync(0,'utf8'));process.stdout.write(JSON.stringify(Object.fromEntries(Object.entries(sources).map(([name,code])=>[name,new vm.SourceTextModule(code).dependencySpecifiers]))));`],
    { input: JSON.stringify(sources), encoding: 'utf8', timeout: 30000, maxBuffer: 2 * 1024 * 1024 });
  assert.equal(parsed.status, 0, parsed.stderr);
  const dependencies = JSON.parse(parsed.stdout);
  let imports = 0;
  for (const name of WEB_MODULES) {
    for (const specifier of dependencies[name]) {
      assert.ok(specifier.startsWith('./'), `${name}: nonlocal or parent import ${specifier}`);
      const target = new URL(specifier, `http://127.0.0.1/${name}.js`);
      assert.equal(target.search, '');
      assert.equal(target.hash, '');
      assert.ok(assets.has(target.pathname), `${name}: unserved import ${specifier}`);
      imports++;
    }
  }
  assert.ok(imports > 0, 'The actual production module graph must be checked.');
});

test('music grid production transform and offline manifest include source and generated module',async()=>{
 const {WEB_INPUTS}=await import('../kit_manifest.mjs');
 assert.ok(WEB_MODULES.includes('exit_cue_music_grid'));assert.ok(WEB_ASSETS.includes('exit_cue_music_grid.js'));assert.ok(WEB_INPUTS.includes('exit_cue_music_grid.ts'));
 for(const quote of ["'",'"']){const output=transformWebSource(`import { musicToExitCueTick } from ${quote}./exit_cue_music_grid.ts${quote}; export const tick=musicToExitCueTick;`);assert.match(output,/from '\.\/exit_cue_music_grid\.js'/);assert.doesNotMatch(output,/from ['"][^'"]+\.ts['"]/);}
});

test('production server serves the registered music grid JavaScript, not a TypeScript-only test seam',async()=>{
 const {startServer}=await import('../server.ts'),{sha256}=await import('../safety.ts'),{fixtureDirectory}=await import('./test-helpers.mjs'),{realpath}=await import('node:fs/promises');
 const exe=await realpath(process.execPath),pin={path:exe,sha256:sha256(await readFile(exe))},root=await fixtureDirectory('cue-grid-static'),server=await startServer({workRoot:path.join(root,'work'),projects:[],executables:{author:pin,preview:pin,runtime:pin}});
 try{const response=await fetch(server.origin+'/exit_cue_music_grid.js',{headers:{'X-Bugu-Token':server.token}});assert.equal(response.status,200);assert.match(response.headers.get('content-type'),/^text\/javascript/);const served=await response.text(),editor=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');assert.equal(served,transformWebSource(await readFile(webSource(editor,'exit_cue_music_grid'),'utf8')));assert.match(served,/export function proposeMusicGridExitCue/);}finally{await server.close();}
});
