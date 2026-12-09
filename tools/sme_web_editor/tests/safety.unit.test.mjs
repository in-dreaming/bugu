import assert from 'node:assert/strict';
import test from 'node:test';
import { chmod, mkdir, readFile, stat, symlink, writeFile } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import {
  absolute, captureTree, displayName, fields, hashString, identity, positive, readBounded,
  record, safeExisting, scanTree, sha256, within, writeFresh, writeReceipt,
} from '../safety.ts';
import { verifyExecutable } from '../runner.ts';
import { apiError, fileIdentity, fixtureDirectory } from './test-helpers.mjs';

test('request objects reject arrays, null and primitive coercions', () => {
  for (const value of [null, [], 'object', 1, true, undefined]) {
    assert.throws(() => record(value), apiError('invalid_request', 400));
  }
  const object = { requestId: 'request-1' };
  assert.equal(record(object), object);
});

test('exact fields reject omitted, inherited and unsupported keys', () => {
  assert.deepEqual(fields({ requestId: 'a', optional: 1 }, ['requestId'], ['optional']), { requestId: 'a', optional: 1 });
  for (const value of [{}, { requestId: 'a', path: '/tmp/arbitrary' }, Object.create({ requestId: 'a' }), JSON.parse('{"requestId":"a","__proto__":{}}')]) {
    assert.throws(() => fields(value, ['requestId']), apiError('invalid_fields'));
  }
});

test('public identifiers have a narrow non-path alphabet and bounded length', () => {
  for (const value of ['A', 'a-b_9', 'x'.repeat(64)]) assert.equal(identity(value), value);
  for (const value of ['', '_x', '-x', '../x', 'x/y', 'x\\y', 'x y', 'x%2fy', 'x\0y', '名', 'x'.repeat(65), 1, null]) {
    assert.throws(() => identity(value), apiError('invalid_id'));
  }
});

test('branch display names reject paths, control characters and padding', () => {
  for (const value of ['Branch 1', 'a_b-c', 'a'.repeat(48)]) assert.equal(displayName(value), value);
  for (const value of ['', ' branch', 'branch ', '../branch', 'branch/name', 'branch\\name', 'branch\n', 'a'.repeat(49), '分支', 4]) {
    assert.throws(() => displayName(value), apiError('invalid_name'));
  }
});

test('revisions must be positive safe integers without coercion', () => {
  for (const value of [1, Number.MAX_SAFE_INTEGER]) assert.equal(positive(value), value);
  for (const value of [0, -1, 1.5, '1', true, null, NaN, Infinity, Number.MAX_SAFE_INTEGER + 1]) {
    assert.throws(() => positive(value), apiError('invalid_revision'));
  }
});

test('hash pins require exactly 64 lowercase hexadecimal characters', () => {
  const hash = sha256('known input');
  assert.equal(hashString(hash), hash);
  for (const value of [hash.toUpperCase(), hash.slice(1), `${hash}0`, 'z'.repeat(64), [], null]) {
    assert.throws(() => hashString(value), apiError('invalid_hash'));
  }
});

test('launch paths reject root, relative, dot, duplicate separator and encoded separator tricks', () => {
  assert.equal(absolute('/tmp/project/input'), '/tmp/project/input');
  for (const value of ['/', '', 'tmp/input', '/tmp/../input', '/tmp/./input', '/tmp//input', '/tmp/input/', '/tmp\\input', '/tmp/in\0put', 1, null]) {
    assert.throws(() => absolute(value), apiError('unsafe_path'));
  }
  // Percent signs are literal filesystem names here, never URL-decoded paths.
  assert.equal(absolute('/tmp/%2e%2e/input'), '/tmp/%2e%2e/input');
});

test('containment is component-based, not a string prefix', () => {
  assert.equal(within('/tmp/project', '/tmp/project'), true);
  assert.equal(within('/tmp/project', '/tmp/project/sub/file'), true);
  assert.equal(within('/tmp/project', '/tmp/project-other/file'), false);
  assert.equal(within('/tmp/project', '/tmp/project/../escape'), false);
  assert.equal(within('/tmp/project', '/tmp'), false);
});

test('safeExisting accepts only the declared ordinary file kind', async () => {
  const dir = await fixtureDirectory('file-kind');
  const file = path.join(dir, 'project.toml');
  await writeFile(file, 'project fixture\n');
  assert.equal(await safeExisting(dir, 'directory'), dir);
  assert.equal(await safeExisting(file, 'file'), file);
  await assert.rejects(safeExisting(file, 'directory'), apiError('unsafe_path'));
  await assert.rejects(safeExisting(dir, 'file'), apiError('unsafe_path'));
});

test('symlink leaves and intermediate directories are rejected before reading', async () => {
  const dir = await fixtureDirectory('symlinks');
  const original = path.join(dir, 'original');
  await mkdir(original);
  const file = path.join(original, 'project.toml');
  await writeFile(file, 'untouched original\n');
  const before = await fileIdentity(file);
  await symlink(file, path.join(dir, 'project-link'));
  await symlink(original, path.join(dir, 'directory-link'));
  await assert.rejects(safeExisting(path.join(dir, 'project-link'), 'file'), apiError('unsafe_path'));
  await assert.rejects(readBounded(path.join(dir, 'directory-link', 'project.toml'), 128), apiError('unsafe_path'));
  await assert.rejects(scanTree(dir, 1024), apiError('unsafe_path'));
  assert.deepEqual(await fileIdentity(file), before);
});

test('FIFO fixtures are rejected by lstat before an open can block', { timeout: 5_000 }, async () => {
  const dir = await fixtureDirectory('fifo');
  const fifo = path.join(dir, 'not-a-file');
  // Fixture creation only: no shell, Bugu executable, sound, socket or device.
  // Missing mkfifo is a setup failure, never an implicit passing skip.
  execFileSync('/usr/bin/mkfifo', ['--', fifo], { timeout: 2_000, stdio: 'pipe' });
  await assert.rejects(safeExisting(fifo, 'file'), apiError('unsafe_path'));
  await assert.rejects(readBounded(fifo, 128), apiError('unsafe_path'));
  await assert.rejects(scanTree(dir, 128), apiError('unsafe_path'));
});

test('bounded reads accept exact limits and empty files but reject oversize input', async () => {
  const dir = await fixtureDirectory('bounded-read');
  const file = path.join(dir, 'bytes');
  await writeFile(file, Buffer.from([0, 1, 255, 2]));
  assert.deepEqual(await readBounded(file, 4), Buffer.from([0, 1, 255, 2]));
  await assert.rejects(readBounded(file, 3), apiError('file_limit'));
  const empty = path.join(dir, 'empty');
  await writeFile(empty, '');
  assert.equal((await readBounded(empty, 0)).length, 0);
});

test('tree seals are independent of file creation order', async () => {
  const a = await fixtureDirectory('seal-order-a');
  const b = await fixtureDirectory('seal-order-b');
  await writeFile(path.join(a, 'b'), 'two');
  await writeFile(path.join(a, 'a'), 'one');
  await writeFile(path.join(b, 'a'), 'one');
  await writeFile(path.join(b, 'b'), 'two');
  assert.deepEqual(await scanTree(a, 6), await scanTree(b, 6));
  await assert.rejects(scanTree(a, 5), apiError('work_limit', 409));
});

test('content seals detect same-size edits, added files and empty directories', async () => {
  const dir = await fixtureDirectory('seal-change');
  const file = path.join(dir, 'project.toml');
  await writeFile(file, 'before');
  const first = await scanTree(dir, 1024);
  await writeFile(file, 'after!');
  const second = await scanTree(dir, 1024);
  assert.notEqual(second.hash, first.hash);
  assert.equal(second.bytes, first.bytes);
  await mkdir(path.join(dir, 'empty'));
  const third = await scanTree(dir, 1024);
  assert.notEqual(third.hash, second.hash);
  assert.equal(third.files, 1);
  await writeFile(path.join(dir, 'new'), 'x');
  const fourth = await scanTree(dir, 1024);
  assert.notEqual(fourth.hash, third.hash);
  assert.equal(fourth.files, 2);
});

test('reads and source sealing preserve original bytes and write metadata', async () => {
  const dir = await fixtureDirectory('readonly-source');
  const file = path.join(dir, 'project.toml');
  await writeFile(file, 'source must remain byte-identical\n', { mode: 0o400 });
  const before = await fileIdentity(file);
  await readBounded(file, 1024);
  await scanTree(dir, 1024);
  await scanTree(dir, 1024, false);
  assert.deepEqual(await fileIdentity(file), before);
});

test('tree scanning rejects excessive nesting within a small fixture', async () => {
  const dir = await fixtureDirectory('depth');
  let nested = dir;
  for (let depth = 0; depth < 25; depth++) {
    nested = path.join(nested, 'd');
    await mkdir(nested);
  }
  await assert.rejects(scanTree(dir, 1024), apiError('tree_depth'));
});

test('input capture creates separate byte-identical files without changing the source', async () => {
  const dir = await fixtureDirectory('capture');
  const source = path.join(dir, 'source');
  const output = path.join(dir, 'capture');
  await mkdir(source);
  await mkdir(path.join(source, 'media'));
  const project = path.join(source, 'project.toml');
  const media = path.join(source, 'media', 'original.bin');
  await writeFile(project, 'project fixture\n', { mode: 0o400 });
  await writeFile(media, Buffer.from([0, 0xff, 1, 0x7f]), { mode: 0o400 });
  const beforeProject = await fileIdentity(project);
  const beforeMedia = await fileIdentity(media);
  const beforeSeal = await scanTree(source, 1024);
  await captureTree(source, output, 1024);
  assert.deepEqual(await scanTree(output, 1024), beforeSeal);
  assert.deepEqual(await fileIdentity(project), beforeProject);
  assert.deepEqual(await fileIdentity(media), beforeMedia);
  assert.notEqual((await stat(path.join(output, 'project.toml'))).ino, beforeProject.ino);
  assert.notEqual((await stat(path.join(output, 'media', 'original.bin'))).ino, beforeMedia.ino);
  await writeFile(path.join(output, 'project.toml'), 'edited capture\n');
  assert.deepEqual(await fileIdentity(project), beforeProject);
  await assert.rejects(captureTree(source, output, 1024), { code: 'EEXIST' });
});

test('input capture refuses linked source content without publishing a destination', async () => {
  const dir = await fixtureDirectory('capture-link');
  const source = path.join(dir, 'source');
  const output = path.join(dir, 'capture');
  await mkdir(source);
  const external = path.join(dir, 'outside');
  await writeFile(external, 'not registered media');
  const before = await fileIdentity(external);
  await symlink(external, path.join(source, 'linked'));
  await assert.rejects(captureTree(source, output, 1024), apiError('unsafe_path'));
  await assert.rejects(stat(output), { code: 'ENOENT' });
  assert.deepEqual(await fileIdentity(external), before);
});

test('fresh writes never overwrite an existing output or traverse symlink parents', async () => {
  const dir = await fixtureDirectory('exclusive-write');
  const file = path.join(dir, 'receipt.json');
  await writeFresh(file, 'original');
  const before = await fileIdentity(file);
  await assert.rejects(writeFresh(file, 'replacement'), { code: 'EEXIST' });
  assert.deepEqual(await fileIdentity(file), before);
  assert.equal((await stat(file)).mode & 0o777, 0o600);
  await symlink(dir, path.join(dir, 'alias'));
  await assert.rejects(writeFresh(path.join(dir, 'alias', 'escape'), 'x'), apiError('unsafe_path'));
});

test('receipt replacement is parseable and leaves neighbouring inputs unchanged', async () => {
  const dir = await fixtureDirectory('receipt');
  const original = path.join(dir, 'project.toml');
  const receipt = path.join(dir, 'operation.json');
  await writeFile(original, 'untouched\n');
  const before = await fileIdentity(original);
  await writeReceipt(receipt, { status: 'running', revision: 1 });
  await writeReceipt(receipt, { status: 'succeeded', revision: 2 });
  assert.deepEqual(JSON.parse(await readFile(receipt, 'utf8')), { status: 'succeeded', revision: 2 });
  assert.deepEqual(await fileIdentity(original), before);
});

test('executable pin verification rejects changed bytes and non-ELF scripts without executing', async () => {
  const dir = await fixtureDirectory('pins');
  const file = path.join(dir, 'never-executed');
  const script = '#!/bin/sh\nexit 0\n';
  await writeFile(file, script, { mode: 0o700 });
  await assert.rejects(verifyExecutable({ path: file, sha256: '0'.repeat(64) }), apiError('executable_changed', 409));
  await assert.rejects(verifyExecutable({ path: file, sha256: sha256(script) }), apiError('invalid_executable'));
  // A header-shaped byte fixture tests only metadata checks, not ELF execution.
  const elfHeader = Buffer.from([0x7f, 0x45, 0x4c, 0x46, 0, 0, 0, 0]);
  await writeFile(file, elfHeader);
  await chmod(file, 0o600);
  await assert.rejects(verifyExecutable({ path: file, sha256: sha256(elfHeader) }), { code: 'EACCES' });
});
