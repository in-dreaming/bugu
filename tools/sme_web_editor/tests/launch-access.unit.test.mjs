import assert from 'node:assert/strict';
import test from 'node:test';
import { chmod, lstat, mkdir, readFile, readdir, rename, symlink, unlink, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { createLaunchAccess } from '../launch_access.mjs';
import { fixtureDirectory, fileIdentity } from './test-helpers.mjs';

const TOKEN = 'ab'.repeat(32);
const ORIGIN = 'http://127.0.0.1:43123';
const filename = root => path.join(root, 'launch-access.json');
const request = root => ({ workRoot: root, origin: ORIGIN, token: TOKEN, pid: 1234 });
function code(expected) { return error => { assert.equal(error.code, expected); assert.ok(!error.message.includes(TOKEN)); assert.ok(!error.message.includes(ORIGIN)); return true; }; }
async function noTemporary(root) { assert.ok((await readdir(root)).every(name => !name.startsWith('.launch-access-'))); }

test('launch handoff publishes exact session-local URL and 0600 permissions', async () => {
  const root = await fixtureDirectory('launch-mode');
  const release = await createLaunchAccess(request(root));
  assert.deepEqual(JSON.parse(await readFile(filename(root), 'utf8')), { schema: 'bugu.sme.web-launch-access/v1', origin: ORIGIN, url: `${ORIGIN}/#token=${TOKEN}`, pid: 1234 });
  assert.equal((await lstat(filename(root))).mode & 0o777, 0o600);
  assert.equal((await lstat(root)).mode & 0o777, 0o700);
  await noTemporary(root); assert.equal(await release(), true);
});

test('release deletes only its file and is idempotent', async () => {
  const root = await fixtureDirectory('launch-release');
  await writeFile(path.join(root, 'receipt.json'), 'preserve');
  const release = await createLaunchAccess(request(root));
  assert.equal(await release(), true); assert.equal(await release(), false);
  assert.deepEqual(await readdir(root), ['receipt.json']);
  assert.equal(await readFile(path.join(root, 'receipt.json'), 'utf8'), 'preserve');
});

test('existing regular handoff is never overwritten and private temporary is removed', async () => {
  const root = await fixtureDirectory('launch-existing');
  await writeFile(filename(root), 'existing user file'); const before = await fileIdentity(filename(root));
  await assert.rejects(createLaunchAccess(request(root)), code('launch_access_exists'));
  assert.deepEqual(await fileIdentity(filename(root)), before); await noTemporary(root);
});

test('existing symlink handoff and its target remain unchanged', async () => {
  const root = await fixtureDirectory('launch-symlink'); const target = path.join(root, 'original');
  await writeFile(target, 'untouched'); await symlink(target, filename(root)); const before = await fileIdentity(target);
  await assert.rejects(createLaunchAccess(request(root)), code('launch_access_exists'));
  assert.equal((await lstat(filename(root))).isSymbolicLink(), true);
  assert.deepEqual(await fileIdentity(target), before); await noTemporary(root);
});

test('existing directory conflict is retained without a temporary leak', async () => {
  const root = await fixtureDirectory('launch-directory'); await mkdir(filename(root));
  await writeFile(path.join(filename(root), 'keep'), 'keep');
  await assert.rejects(createLaunchAccess(request(root)), code('launch_access_exists'));
  assert.equal(await readFile(path.join(filename(root), 'keep'), 'utf8'), 'keep'); await noTemporary(root);
});

test('release does not delete a replacement inode', async () => {
  const root = await fixtureDirectory('launch-replaced'); const release = await createLaunchAccess(request(root));
  await rename(filename(root), path.join(root, 'retained-original.json')); await writeFile(filename(root), 'replacement');
  const before = await fileIdentity(filename(root)); assert.equal(await release(), false);
  assert.deepEqual(await fileIdentity(filename(root)), before); await noTemporary(root);
});

test('release does not delete changed bytes on the same inode', async () => {
  const root = await fixtureDirectory('launch-edited'); const release = await createLaunchAccess(request(root));
  const inode = (await lstat(filename(root))).ino; await writeFile(filename(root), 'changed');
  assert.equal((await lstat(filename(root))).ino, inode); assert.equal(await release(), false);
  assert.equal(await readFile(filename(root), 'utf8'), 'changed');
});

test('same bytes on a different inode still do not grant cleanup authority', async () => {
  const root = await fixtureDirectory('launch-same-bytes'); const release = await createLaunchAccess(request(root));
  const bytes = await readFile(filename(root)); await rename(filename(root), path.join(root, 'retained-original.json'));
  await writeFile(filename(root), bytes); const before = await fileIdentity(filename(root));
  assert.equal(await release(), false); assert.deepEqual(await fileIdentity(filename(root)), before);
});

test('non-loopback, malformed and out-of-range origins are rejected before writing', async () => {
  const root = await fixtureDirectory('launch-origin');
  for (const origin of ['http://localhost:1234', 'http://0.0.0.0:1234', 'http://127.0.0.1.example:1234', 'https://127.0.0.1:1234', 'http://127.0.0.1', 'http://127.0.0.1:0', 'http://127.0.0.1:65536', 'http://127.0.0.1:0123', 'http://127.0.0.1:1234/', 'http://127.0.0.1:1234?token=x', null]) {
    await assert.rejects(createLaunchAccess({ ...request(root), origin }), code('invalid_launch_origin'));
  }
  assert.deepEqual(await readdir(root), []);
});

test('invalid tokens are rejected without being echoed or written', async () => {
  const root = await fixtureDirectory('launch-token');
  for (const token of ['', TOKEN.slice(1), `${TOKEN}0`, TOKEN.toUpperCase(), 'g'.repeat(64), null, 1234]) {
    await assert.rejects(createLaunchAccess({ ...request(root), token }), code('invalid_launch_token'));
  }
  assert.deepEqual(await readdir(root), []);
});

test('owned work directory must already have mode 0700', async () => {
  const root = await fixtureDirectory('launch-permissions'); await chmod(root, 0o755);
  try { await assert.rejects(createLaunchAccess(request(root)), code('invalid_launch_directory')); assert.deepEqual(await readdir(root), []); }
  finally { await chmod(root, 0o700); }
});

test('symlink work roots are rejected without touching their targets', async () => {
  const parent = await fixtureDirectory('launch-root-link'); const real = path.join(parent, 'real'); await mkdir(real, { mode: 0o700 });
  const alias = path.join(parent, 'alias'); await symlink(real, alias);
  await assert.rejects(createLaunchAccess(request(alias)), code('invalid_launch_directory'));
  assert.deepEqual(await readdir(real), []);
});

test('invalid process identities are rejected before creating a temporary', async () => {
  const root = await fixtureDirectory('launch-pid');
  for (const pid of [0, -1, 1.5, '1234', null, Infinity, Number.MAX_SAFE_INTEGER + 1]) await assert.rejects(createLaunchAccess({ ...request(root), pid }), code('invalid_launch_pid'));
  assert.deepEqual(await readdir(root), []);
});

test('concurrent publications yield one complete winner and no temporary leak', async () => {
  const root = await fixtureDirectory('launch-race'); const results = await Promise.allSettled([createLaunchAccess(request(root)), createLaunchAccess(request(root))]);
  const winners = results.filter(result => result.status === 'fulfilled'), losers = results.filter(result => result.status === 'rejected');
  assert.equal(winners.length, 1); assert.equal(losers.length, 1); assert.equal(losers[0].reason.code, 'launch_access_exists');
  assert.equal(JSON.parse(await readFile(filename(root), 'utf8')).url, `${ORIGIN}/#token=${TOKEN}`);
  await noTemporary(root); assert.equal(await winners[0].value(), true);
});

test('release of an already removed handoff is a no-op', async () => {
  const root = await fixtureDirectory('launch-removed'); const release = await createLaunchAccess(request(root)); await unlink(filename(root));
  assert.equal(await release(), false); assert.deepEqual(await readdir(root), []);
});

test('noncanonical work-root paths are rejected before filesystem changes', async () => {
  const root = await fixtureDirectory('launch-path');
  for (const workRoot of [`${root}/`, `${root}/../escape`, `${root}/./child`, 'relative', '/', null]) await assert.rejects(createLaunchAccess({ ...request(root), workRoot }), code('invalid_launch_directory'));
  assert.deepEqual(await readdir(root), []);
});
