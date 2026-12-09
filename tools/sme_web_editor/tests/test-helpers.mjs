import assert from 'node:assert/strict';
import { mkdtemp, mkdir, readFile, stat } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { ApiError, sha256 } from '../safety.ts';

// Retain fixtures for the execution owner's evidence inventory. Never clean an
// arbitrary existing directory or alter registered real project/media inputs.
export async function fixtureDirectory(label) {
  const base = process.env.BUGU_EDITOR_TEST_ROOT || path.join(os.tmpdir(), 'bugu-web-editor-tests');
  await mkdir(base, { recursive: true, mode: 0o700 });
  return mkdtemp(path.join(base, `${label}-`));
}

export function apiError(code, status) {
  return error => {
    assert.ok(error instanceof ApiError, `Expected ApiError; received ${error}`);
    assert.equal(error.code, code);
    if (status !== undefined) assert.equal(error.status, status);
    return true;
  };
}

export async function fileIdentity(file) {
  const bytes = await readFile(file);
  const info = await stat(file);
  return {
    sha256: sha256(bytes), bytes: bytes.length, mode: info.mode,
    dev: info.dev, ino: info.ino, mtimeMs: info.mtimeMs, ctimeMs: info.ctimeMs,
  };
}
