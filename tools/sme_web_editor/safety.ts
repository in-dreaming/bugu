import { constants } from 'node:fs';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import { createHash, randomUUID } from 'node:crypto';

export class ApiError extends Error {
  status: number; code: string; details?: unknown;
  constructor(status: number, code: string, message: string, details?: unknown) { super(message); this.status = status; this.code = code; this.details = details; }
}
export function assert(ok: unknown, code: string, message: string, status = 400): asserts ok { if (!ok) throw new ApiError(status, code, message); }
export function record(value: unknown): Record<string, unknown> { assert(value !== null && typeof value === 'object' && !Array.isArray(value), 'invalid_request', 'An object is required.'); return value as Record<string, unknown>; }
export function fields(value: unknown, required: string[], optional: string[] = []): Record<string, unknown> {
  const r = record(value); assert(required.every(k => Object.hasOwn(r, k)) && Object.keys(r).every(k => required.includes(k) || optional.includes(k)), 'invalid_fields', 'Missing or unsupported fields.'); return r;
}
export function identity(value: unknown): string { assert(typeof value === 'string' && /^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/.test(value), 'invalid_id', 'Invalid identifier.'); return value; }
export function displayName(value: unknown): string { assert(typeof value === 'string' && /^[A-Za-z0-9][A-Za-z0-9 _-]{0,47}$/.test(value) && value === value.trim(), 'invalid_name', 'Use 1–48 ASCII letters, numbers, spaces, underscores or hyphens.'); return value; }
export function positive(value: unknown): number { assert(Number.isSafeInteger(value) && Number(value) > 0, 'invalid_revision', 'A positive integer revision is required.'); return Number(value); }
export function sha256(bytes: Uint8Array | string): string { return createHash('sha256').update(bytes).digest('hex'); }
export function hashString(value: unknown): string { assert(typeof value === 'string' && /^[0-9a-f]{64}$/.test(value), 'invalid_hash', 'A lowercase SHA-256 is required.'); return value; }
export function within(root: string, candidate: string): boolean { const rel = path.relative(root, candidate); return rel === '' || (!rel.startsWith(`..${path.sep}`) && rel !== '..' && !path.isAbsolute(rel)); }
export function absolute(value: unknown): string {
  assert(typeof value === 'string' && path.isAbsolute(value) && value !== '/' && !value.endsWith('/') && !value.includes('\0') && !value.includes('\\') && !value.split('/').some(x => x === '.' || x === '..'), 'unsafe_path', 'Launch paths must be absolute and cannot contain dot components.');
  assert(path.normalize(value) === value, 'unsafe_path', 'Launch paths must be canonical.'); return value;
}
/** Cooperative local filesystem contract: reject symlink components, never claim hostile-writer CAS. */
export async function safeExisting(value: string, kind: 'file' | 'directory'): Promise<string> {
  const target = absolute(value); let current = '/';
  for (const part of target.slice(1).split('/')) { current = path.join(current, part); const s = await fs.lstat(current); assert(!s.isSymbolicLink(), 'unsafe_path', 'Symlink path components are not allowed.'); }
  const s = await fs.lstat(target); assert(kind === 'file' ? s.isFile() : s.isDirectory(), 'unsafe_path', `Expected a regular ${kind}.`);
  assert(await fs.realpath(target) === target, 'unsafe_path', 'Path identity changed.'); return target;
}
export async function readBounded(file: string, max: number): Promise<Buffer> {
  await safeExisting(file, 'file'); const handle = await fs.open(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const before = await handle.stat(); assert(before.isFile() && before.size <= max, 'file_limit', 'File exceeds its byte limit.');
    const out = Buffer.alloc(before.size); let offset = 0;
    while (offset < out.length) { const {bytesRead} = await handle.read(out, offset, out.length-offset, offset); assert(bytesRead > 0, 'source_changed', 'File changed while reading.'); offset += bytesRead; }
    const extra = Buffer.alloc(1); assert((await handle.read(extra, 0, 1, offset)).bytesRead === 0, 'source_changed', 'File grew while reading.');
    const after = await handle.stat(); assert(before.dev === after.dev && before.ino === after.ino && before.size === after.size && before.mtimeMs === after.mtimeMs && before.ctimeMs === after.ctimeMs, 'source_changed', 'File changed while reading.');
    return out;
  } finally { await handle.close(); }
}
async function directoryNames(dir: string): Promise<string[]> {
  const names: string[] = []; const handle = await fs.opendir(dir);
  for await (const entry of handle) { assert(names.length < 8192, 'tree_limit', 'Directory entry limit reached.'); names.push(entry.name); }
  return names.sort();
}
export type TreeSeal = { hash: string; bytes: number; files: number };
export async function scanTree(root: string, maxBytes: number, content = true): Promise<TreeSeal> {
  for (let attempt = 0; ; attempt++) {
    try { return await scanTreeOnce(root, maxBytes, content); } catch (error) {
      // An owned CLI may atomically rename its private payload while the work
      // budget monitor walks it. Retry only vanished entries, never unsafe paths.
      if (content || attempt >= 2 || (error as NodeJS.ErrnoException).code !== 'ENOENT') throw error;
    }
  }
}
async function scanTreeOnce(root: string, maxBytes: number, content: boolean): Promise<TreeSeal> {
  await safeExisting(root, 'directory'); const digest = createHash('sha256'); let bytes=0; let files=0; let entries=0;
  async function walk(dir: string, depth = 0) {
    assert(depth <= 24, 'tree_depth', 'Directory depth limit reached.');
    for (const name of await directoryNames(dir)) {
      assert(++entries <= 8192, 'tree_limit', 'Directory entry limit reached.'); const full=path.join(dir,name); const st=await fs.lstat(full);
      assert(!st.isSymbolicLink(), 'unsafe_path', 'Symlinks are not allowed in registered inputs or outputs.');
      const rel=path.relative(root,full); digest.update(JSON.stringify([rel, st.isDirectory() ? 'directory' : 'file'])+'\n');
      if (st.isDirectory()) await walk(full, depth + 1);
      else { assert(st.isFile(), 'unsafe_path', 'Only regular files are allowed.'); bytes+=st.size; files++; assert(bytes<=maxBytes,'work_limit','The bounded file budget has been reached.',409); digest.update(content ? sha256(await readBounded(full,maxBytes)) : String(st.size)); }
    }
  }
  await walk(root); return { hash:digest.digest('hex'), bytes, files };
}
export async function writeFresh(file: string, bytes: string | Uint8Array): Promise<void> { await safeExisting(path.dirname(file), 'directory'); const handle=await fs.open(file,'wx',0o600); try { await handle.writeFile(bytes); await handle.sync(); } finally { await handle.close(); } }
export async function writeReceipt(file: string, value: unknown): Promise<void> {
  const tmp=`${file}.${randomUUID()}.tmp`; await writeFresh(tmp,JSON.stringify(value,null,2)+'\n'); await fs.rename(tmp,file);
}

/** Exact, fresh byte capture; no links, move, source writes, or inferred TOML model. */
export async function captureTree(source: string, destination: string, maxBytes: number): Promise<void> {
  const before = await scanTree(source, maxBytes); await fs.mkdir(destination, { mode: 0o700 }); let copiedBytes = 0; let copiedEntries = 0;
  async function copy(from: string, to: string, depth = 0) {
    assert(depth <= 24, 'tree_depth', 'Directory depth limit reached.');
    for (const name of await directoryNames(from)) {
      assert(++copiedEntries <= 8192, 'tree_limit', 'Directory entry limit reached.');
      const input = path.join(from, name), output = path.join(to, name); const st = await fs.lstat(input);
      assert(!st.isSymbolicLink(), 'unsafe_path', 'Symlinks are not allowed in captured inputs.');
      if (st.isDirectory()) { await fs.mkdir(output, {mode: 0o700}); await copy(input, output, depth + 1); }
      else { assert(st.isFile(), 'unsafe_path', 'Only regular input files are allowed.'); const bytes = await readBounded(input, maxBytes); copiedBytes += bytes.length; assert(copiedBytes <= maxBytes, 'work_limit', 'Input capture byte limit reached.', 409); await writeFresh(output, bytes); }
    }
  }
  await copy(source, destination);
  assert((await scanTree(source, maxBytes)).hash === before.hash && (await scanTree(destination, maxBytes)).hash === before.hash, 'source_changed', 'Input changed during capture.', 409);
}
