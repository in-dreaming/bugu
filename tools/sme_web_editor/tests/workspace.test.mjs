import test from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { createHash, randomUUID } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { initWorkspace, checkWorkspace, listRuns, startWorkspace, retireWorkspace } from '../workspace_core.mjs';
const editor = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
async function fixture(t) {
  const base = await fs.mkdtemp(path.join(os.tmpdir(), 'workspace-unit-'));
  t.after(() => fs.rm(base, { recursive: true, force: true }));
  const executable = await fs.realpath('/usr/bin/true');
  const pin = { path: executable, sha256: createHash('sha256').update(await fs.readFile(executable)).digest('hex') };
  const project = path.join(base, 'project'); await fs.mkdir(project); await fs.writeFile(path.join(project, 'project.toml'), '# fixture only; never invoked\n');
  const seed = { executables: { author: pin, preview: pin, runtime: pin }, projects: [{ id: 'fixture', name: 'Fixture', path: project }] };
  const config = path.join(base, 'seed.json'); await fs.writeFile(config, JSON.stringify(seed), { mode: 0o600 });
  return { base, seed, config, root: path.join(base, 'workspace') };
}
async function setup(t) { const f = await fixture(t); await initWorkspace(f.root, f.config); return f; }

test('strict seed, permission and canonical path validation, no implicit workRoot', async t => {
  const f = await fixture(t);
  for (const extra of [{ workRoot: '/tmp/not-used' }, { recoverFrom: '/tmp/not-used' }, { unexpected: true }]) {
    await fs.writeFile(f.config, JSON.stringify({ ...f.seed, ...extra }));
    await assert.rejects(initWorkspace(f.root, f.config));
    await assert.rejects(fs.stat(f.root), { code: 'ENOENT' });
  }
  await fs.writeFile(f.config, JSON.stringify(f.seed));
  await fs.chmod(f.config, 0o644); await assert.rejects(initWorkspace(f.root, f.config));
  await fs.chmod(f.config, 0o600);
  await assert.rejects(initWorkspace(f.root + '/..', f.config));
  const link = path.join(f.base, 'link.json'); await fs.symlink(f.config, link);
  await assert.rejects(initWorkspace(f.root, link));
  await fs.writeFile(f.config, '{"executables":'); await assert.rejects(initWorkspace(f.root, f.config));
});

test('pins reject mismatched bytes, non ELF, non executable, symlink and input overlap', async t => {
  const f = await fixture(t);
  const fake = path.join(f.base, 'fake'); await fs.writeFile(fake, 'not ELF', { mode: 0o700 });
  for (const pin of [
    { ...f.seed.executables.author, sha256: '0'.repeat(64) },
    { path: fake, sha256: createHash('sha256').update('not ELF').digest('hex') },
  ]) { await fs.writeFile(f.config, JSON.stringify({ ...f.seed, executables: { ...f.seed.executables, author: pin } })); await assert.rejects(initWorkspace(f.root, f.config)); }
  await fs.copyFile(f.seed.executables.author.path, fake); await fs.chmod(fake, 0o600);
  await fs.writeFile(f.config, JSON.stringify({ ...f.seed, executables: { ...f.seed.executables, author: { path: fake, sha256: f.seed.executables.author.sha256 } } }));
  await assert.rejects(initWorkspace(f.root, f.config));
  await fs.writeFile(f.config, JSON.stringify(f.seed));
  await assert.rejects(initWorkspace(path.join(f.seed.projects[0].path, 'workspace'), f.config));
});

test('check is read-only; initialization exclusive; concurrent start has exactly one owner; clean restarts retain older runs', async t => {
  const f = await setup(t);
  const before = await fs.readdir(f.root); await checkWorkspace(f.root); assert.deepEqual(await fs.readdir(f.root), before);
  await assert.rejects(initWorkspace(f.root, f.config));
  const starts = await Promise.allSettled([startWorkspace(f.root), startWorkspace(f.root)]);
  assert.equal(starts.filter(r => r.status === 'fulfilled').length, 1);
  const first = starts.find(r => r.status === 'fulfilled').value;
  t.after(() => first.close().catch(() => {}));
  const access = JSON.parse(await fs.readFile(first.handoff)); assert.match(access.url, /#token=[0-9a-f]{64}$/);
  assert.equal((await fs.stat(first.handoff)).mode & 0o777, 0o600);
  await assert.rejects(retireWorkspace(f.root, first.runId)); // active or PID reuse always blocks
  const ownerPath = path.join(path.dirname(first.handoff), 'owner.json'); const owner = await fs.readFile(ownerPath);
  await first.close(); await first.close(); await assert.rejects(fs.stat(first.handoff), { code: 'ENOENT' });
  const second = await startWorkspace(f.root); await second.close();
  const third = await startWorkspace(f.root, first.runId);
  t.after(() => third.close().catch(() => {}));
  const record = JSON.parse(await fs.readFile(path.join(f.root, 'runs', third.runId, 'launch.json')));
  assert.equal(record.recoverFrom, first.runId);
  await third.close();
  assert.equal((await listRuns(f.root)).length, 3); assert.deepEqual(await fs.readFile(ownerPath), owner);
  await assert.rejects(startWorkspace(f.root, '../escape'));
  await assert.rejects(startWorkspace(f.root, randomUUID()));
});

test('failure after metadata publication preserves lease and evidence; only explicit dead owner retirement', async t => {
  const f = await setup(t);
  await assert.rejects(startWorkspace(f.root, undefined, { startServer: async () => { throw new Error('secret-token-must-not-escape'); } }));
  const leaseFile = path.join(f.root, 'active', 'lease.json'); const lease = JSON.parse(await fs.readFile(leaseFile));
  assert.equal((await listRuns(f.root))[0].runId, lease.runId);
  await assert.rejects(startWorkspace(f.root));
  await assert.rejects(retireWorkspace(f.root, randomUUID()));
  // Test-only dead PID fixture, never a process-killing action.
  lease.pid = 2147483647; await fs.writeFile(leaseFile, JSON.stringify(lease));
  await retireWorkspace(f.root, lease.runId);
  const next = await startWorkspace(f.root); await next.close();
  assert.equal((await listRuns(f.root)).length, 2);
  assert.ok((await fs.readdir(path.join(f.root, 'leases'))).some(n => n.startsWith(lease.runId)));
});

test('partial/unknown lease and interrupted maintenance block, preserving all files', async t => {
  const f = await setup(t);
  await fs.mkdir(path.join(f.root, 'active'), { mode: 0o700 });
  await assert.rejects(startWorkspace(f.root)); await assert.rejects(retireWorkspace(f.root, randomUUID()));
  assert.ok((await fs.stat(path.join(f.root, 'active'))).isDirectory());
});

test('failed private handoff closes server but retains lease for explicit inspection', async t => {
  const f = await setup(t); let closed = false;
  await assert.rejects(startWorkspace(f.root, undefined, { startServer: async () => ({ origin: 'http://127.0.0.1:1', token: 'a'.repeat(64), close: async () => { closed = true; } }), createLaunchAccess: async () => { throw new Error('private'); } }));
  assert.equal(closed, true); assert.ok(await fs.stat(path.join(f.root, 'active')));
});

test('CLI rejects secret-bearing malformed input without echoing it', async () => {
  const result = spawnSync(process.execPath, [path.join(editor, 'workspace.mjs'), 'start', 'SECRET_SENTINEL'], { encoding: 'utf8' });
  assert.equal(result.status, 1); assert.equal((result.stdout + result.stderr).includes('SECRET_SENTINEL'), false);
});

test('copied source check rejects missing and stale generated frontend, with no writes', async t => {
  const f = await fixture(t), copy = path.join(f.base, 'editor-copy');
  await fs.cp(editor, copy, { recursive: true, filter: p => !p.includes(`${path.sep}tests`) });
  const cli = path.join(copy, 'workspace.mjs');
  let result = spawnSync(process.execPath, [cli, 'init', f.root, '--config', f.config], { encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  const workspaceBefore = await fs.readFile(path.join(f.root, 'workspace.json'));
  const check = () => spawnSync(process.execPath, [cli, 'check', f.root], { encoding: 'utf8' });
  // Both timeline modules participate in source/build byte custody. The shared
  // contract lives outside web/, while app and the renderer need its JS remap.
  for (const name of ['app', 'runtime_timeline', 'runtime_timeline_contract', 'exit_cue_music_grid']) {
    const generated = path.join(copy, 'web', `${name}.js`);
    const source = path.join(copy, ...(name === 'runtime_timeline_contract' ? [] : ['web']), `${name}.ts`);
    const original = await fs.readFile(generated), sourceBefore = await fs.readFile(source);
    await fs.writeFile(generated, '// stale');
    result = check(); assert.equal(result.status, 1); assert.match(result.stderr, /Frontend assets are stale\./);
    assert.equal(await fs.readFile(generated, 'utf8'), '// stale');
    await fs.unlink(generated);
    result = check(); assert.equal(result.status, 1); assert.match(result.stderr, /Frontend assets are missing or unreadable\./);
    await assert.rejects(fs.stat(generated), { code: 'ENOENT' });
    await fs.writeFile(generated, original);
    await fs.writeFile(source, Buffer.concat([sourceBefore, Buffer.from('\n// changed source fixture\n')]));
    result = check(); assert.equal(result.status, 1); assert.match(result.stderr, /Frontend assets are stale\./);
    assert.deepEqual(await fs.readFile(generated), original);
    await fs.writeFile(source, sourceBefore);
  }
  const stylesheet = path.join(copy, 'web', 'runtime_timeline.css'), css = await fs.readFile(stylesheet);
  await fs.unlink(stylesheet);
  result = check(); assert.equal(result.status, 1); assert.match(result.stderr, /Frontend assets are missing or unreadable\./);
  await assert.rejects(fs.stat(stylesheet), { code: 'ENOENT' });
  await fs.symlink(path.join(copy, 'web', 'style.css'), stylesheet);
  result = check(); assert.equal(result.status, 1); assert.match(result.stderr, /Frontend assets are missing or unreadable\./);
  assert.equal((await fs.lstat(stylesheet)).isSymbolicLink(), true);
  await fs.unlink(stylesheet); await fs.writeFile(stylesheet, css);
  result = check(); assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(await fs.readFile(path.join(f.root, 'workspace.json')), workspaceBefore);
  assert.deepEqual(await fs.readdir(path.join(f.root, 'runs')), []);
});

test('foreign namespace, EPERM and uncertain process identity fail closed; clean foreign run can recover', async t => {
  const f = await setup(t);
  const first = await startWorkspace(f.root); await first.close();
  const launchFile = path.join(f.root, 'runs', first.runId, 'launch.json');
  const launch = JSON.parse(await fs.readFile(launchFile)); launch.bootId = randomUUID();
  await fs.writeFile(launchFile, JSON.stringify(launch));
  const next = await startWorkspace(f.root, first.runId); await next.close();
  const closedFile = path.join(f.root, 'runs', first.runId, 'closed.json');
  await fs.writeFile(closedFile, JSON.stringify({ schema: 'wrong', runId: first.runId }));
  await assert.rejects(listRuns(f.root));
  await fs.writeFile(closedFile, JSON.stringify({ schema: 'bugu.sme.local-workspace/v1', runId: first.runId }));
  await assert.rejects(startWorkspace(f.root, undefined, { startServer: async () => { throw new Error('fixture'); } }));
  const file = path.join(f.root, 'active', 'lease.json'), lease = JSON.parse(await fs.readFile(file));
  const originalBoot = lease.bootId; lease.bootId = randomUUID(); lease.pid = 2147483647; await fs.writeFile(file, JSON.stringify(lease));
  await assert.rejects(retireWorkspace(f.root, lease.runId), { code: 'workspace_owner_scope' });
  lease.bootId = originalBoot; await fs.writeFile(file, JSON.stringify(lease));
  const kill = process.kill;
  try { process.kill = () => { const e = new Error('fixture EPERM'); e.code = 'EPERM'; throw e; }; await assert.rejects(retireWorkspace(f.root, lease.runId), { code: 'EPERM' }); }
  finally { process.kill = kill; }
  assert.ok(await fs.stat(file));
});

test('run admission rechecks retained limit under lease and archives empty admission evidence', async t => {
  const f = await setup(t);
  const scope = { pidNamespace: await fs.readlink('/proc/self/ns/pid'), bootId: (await fs.readFile('/proc/sys/kernel/random/boot_id', 'utf8')).trim() };
  for (let i = 0; i < 4095; i++) {
    const id = randomUUID(), dir = path.join(f.root, 'runs', id); await fs.mkdir(dir, { mode: 0o700 });
    await fs.writeFile(path.join(dir, 'launch.json'), JSON.stringify({ schema: 'bugu.sme.local-workspace/v1', runId: id, recoverFrom: null, ...scope }), { mode: 0o600 });
  }
  assert.equal((await listRuns(f.root)).length, 4095);
  // Deterministically simulate a previous owner completing its last run after
  // this contender's preflight count but before its exclusive admission check.
  let added;
  await assert.rejects(startWorkspace(f.root, undefined, { afterLeaseAcquired: async () => {
    added = randomUUID(); const dir = path.join(f.root, 'runs', added);
    await fs.mkdir(dir, { mode: 0o700 });
    await fs.writeFile(path.join(dir, 'launch.json'), JSON.stringify({ schema: 'bugu.sme.local-workspace/v1', runId: added, recoverFrom: null, ...scope }), { mode: 0o600 });
  } }), { code: 'workspace_run_limit' });
  assert.equal((await listRuns(f.root)).length, 4096);
  assert.ok(await fs.stat(path.join(f.root, 'runs', added, 'launch.json')));
  const archives = await fs.readdir(path.join(f.root, 'leases'));
  assert.equal(archives.length, 1);
  const archivedLease = JSON.parse(await fs.readFile(path.join(f.root, 'leases', archives[0], 'lease.json')));
  assert.ok(archivedLease.runId);
  await assert.rejects(fs.stat(path.join(f.root, 'runs', archivedLease.runId)), { code: 'ENOENT' });
  await assert.rejects(fs.stat(path.join(f.root, 'active')), { code: 'ENOENT' });
  await assert.rejects(startWorkspace(f.root), { code: 'workspace_run_limit' });
  await assert.rejects(fs.stat(path.join(f.root, 'active')), { code: 'ENOENT' });
});

test('in-memory kit initialization preserves exclusive publication and validates binding', async t => {
  const { initWorkspaceFromSeed, readWorkspaceKitBinding } = await import('../workspace_core.mjs');
  const f = await fixture(t);
  const binding = { root: path.join(f.base, 'kit'), manifestSha256: 'a'.repeat(64) };
  await assert.rejects(initWorkspaceFromSeed(f.root, f.seed, { ...binding, unexpected: true }));
  await assert.rejects(fs.stat(f.root), { code: 'ENOENT' });
  await initWorkspaceFromSeed(f.root, f.seed, binding);
  assert.deepEqual(await readWorkspaceKitBinding(f.root), binding);
  for (const dir of [f.root, path.join(f.root, 'runs'), path.join(f.root, 'leases')]) assert.equal((await fs.stat(dir)).mode & 0o777, 0o700);
  assert.equal((await fs.stat(path.join(f.root, 'workspace.json'))).mode & 0o777, 0o600);
  const before = await fs.readFile(path.join(f.root, 'workspace.json'));
  await assert.rejects(initWorkspaceFromSeed(f.root, f.seed, binding), { code: 'EEXIST' });
  assert.deepEqual(await fs.readFile(path.join(f.root, 'workspace.json')), before);
});
