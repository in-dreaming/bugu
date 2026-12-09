import test from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { externalWorkspace, initKitWorkspace } from '../offline_authoring_kit_core.mjs';
import { main } from '../offline_authoring_kit.mjs';

test('kit workspace paths must be canonical and disjoint in both directions', () => {
  externalWorkspace('/tmp/kit', '/tmp/workspace');
  for (const workspace of ['/tmp/kit', '/tmp/kit/workspace', '/tmp', 'relative', '/tmp/a/../w', '/tmp/w/']) {
    assert.throws(() => externalWorkspace('/tmp/kit', workspace));
  }
});
test('malformed or absent kit manifest cannot initialize or publish an owner', async t => {
  const base = await fs.mkdtemp(path.join(os.tmpdir(), 'kit-launch-unit-'));
  t.after(() => fs.rm(base, { recursive: true, force: true }));
  const kit = path.join(base, 'kit'), workspace = path.join(base, 'workspace');
  await fs.mkdir(kit);
  await assert.rejects(initKitWorkspace(kit, workspace));
  await fs.writeFile(path.join(kit, 'manifest.json'), '{');
  await assert.rejects(initKitWorkspace(kit, workspace));
  await assert.rejects(main(kit, ['start', workspace]));
  await assert.rejects(fs.stat(workspace), { code: 'ENOENT' });
});
test('CLI rejects ambiguous actions before reading kit or changing workspace', async () => {
  for (const args of [[], ['init'], ['verify', '/tmp/workspace'], ['start','/tmp/workspace','--force'], ['start','/tmp/workspace','--recover'], ['retire','/tmp/workspace'], ['check','/tmp/workspace','extra']]) {
    await assert.rejects(main('/nonexistent-kit', args), /usage/);
  }
});
