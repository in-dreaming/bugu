/** Session-local launch handoff. Not an account credential or HTTP endpoint.
 * The trusted, cooperating-writer contract is the same as the editor's owned
 * work directory. Identity rechecks are not a hostile-writer filesystem CAS.
 */
import { constants } from 'node:fs';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import { randomUUID } from 'node:crypto';

const SCHEMA = 'bugu.sme.web-launch-access/v1';
const FILENAME = 'launch-access.json';
const MODE_MASK = 0o777n;

function failure(code) {
  const error = new Error('The private local launch handoff could not be prepared or released.');
  error.code = code;
  return error;
}
function ensure(value, code) { if (!value) throw failure(code); }
function sameIdentity(a, b) { return a.dev === b.dev && a.ino === b.ino; }
function canonicalDirectory(value) {
  ensure(typeof value === 'string' && path.isAbsolute(value) && value !== '/' &&
    !value.endsWith('/') && !value.includes('\\') && !value.includes('\0') &&
    !value.split('/').some(part => part === '.' || part === '..') &&
    path.normalize(value) === value, 'invalid_launch_directory');
  return value;
}
async function ownedDirectory(directory, expected) {
  let current = '/';
  for (const part of directory.slice(1).split('/')) {
    current = path.join(current, part);
    const info = await fs.lstat(current, { bigint: true });
    ensure(info.isDirectory() && !info.isSymbolicLink(), 'invalid_launch_directory');
  }
  const info = await fs.lstat(directory, { bigint: true });
  ensure(typeof process.getuid === 'function' && info.uid === BigInt(process.getuid()) &&
    (info.mode & MODE_MASK) === 0o700n && (!expected || sameIdentity(info, expected)), 'invalid_launch_directory');
  return info;
}
async function boundedHandleBytes(handle, maximum) {
  const before = await handle.stat({ bigint: true });
  ensure(before.isFile() && before.size <= BigInt(maximum), 'launch_identity_changed');
  const bytes = Buffer.alloc(Number(before.size));
  let offset = 0;
  while (offset < bytes.length) {
    const result = await handle.read(bytes, offset, bytes.length - offset, offset);
    ensure(result.bytesRead > 0, 'launch_identity_changed');
    offset += result.bytesRead;
  }
  const after = await handle.stat({ bigint: true });
  ensure(sameIdentity(before, after) && before.size === after.size && before.mtimeNs === after.mtimeNs && before.ctimeNs === after.ctimeNs, 'launch_identity_changed');
  return { info: after, bytes };
}
async function removeOwned(file, expectedIdentity, expectedBytes) {
  let handle;
  try {
    const leaf = await fs.lstat(file, { bigint: true });
    if (!leaf.isFile() || leaf.isSymbolicLink() || !sameIdentity(leaf, expectedIdentity)) return false;
    handle = await fs.open(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const actual = await boundedHandleBytes(handle, expectedBytes.length);
    if (!sameIdentity(actual.info, expectedIdentity) || !actual.bytes.equals(expectedBytes)) return false;
    const last = await fs.lstat(file, { bigint: true });
    if (!last.isFile() || !sameIdentity(last, expectedIdentity)) return false;
    // Cooperating writers must not swap this name between the recheck and unlink.
    await fs.unlink(file);
    return true;
  } catch (error) {
    if (error.code === 'ENOENT' || error.code === 'ELOOP' || error.code === 'launch_identity_changed') return false;
    throw failure('launch_cleanup_failed');
  } finally { if (handle) await handle.close().catch(() => {}); }
}

/** Write a complete 0600 file by no-replace hard-link publication.
 * Returns a one-shot release function: true only when this exact file was removed.
 * No URL, token, filesystem path, or raw operating-system error is put in errors.
 */
export async function createLaunchAccess(input) {
  ensure(input !== null && typeof input === 'object' && !Array.isArray(input), 'invalid_launch_request');
  const { workRoot, origin, token, pid = process.pid } = input;
  const directory = canonicalDirectory(workRoot);
  const match = typeof origin === 'string' && /^http:\/\/127\.0\.0\.1:([1-9][0-9]{0,4})$/.exec(origin);
  ensure(match && Number(match[1]) <= 65535, 'invalid_launch_origin');
  ensure(typeof token === 'string' && /^[0-9a-f]{64}$/.test(token), 'invalid_launch_token');
  ensure(Number.isSafeInteger(pid) && pid > 0, 'invalid_launch_pid');
  const bytes = Buffer.from(JSON.stringify({ schema: SCHEMA, origin, url: `${origin}/#token=${token}`, pid }) + '\n');
  const target = path.join(directory, FILENAME);
  const temporary = path.join(directory, `.launch-access-${randomUUID()}.tmp`);
  let directoryIdentity, temporaryIdentity, capturedBytes, handle, published = false;
  try {
    directoryIdentity = await ownedDirectory(directory);
    handle = await fs.open(temporary, constants.O_RDWR | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
    temporaryIdentity = await handle.stat({ bigint: true });
    await handle.writeFile(bytes);
    await handle.sync();
    const written = await boundedHandleBytes(handle, bytes.length);
    capturedBytes = written.bytes;
    ensure(sameIdentity(written.info, temporaryIdentity) && (written.info.mode & MODE_MASK) === 0o600n && capturedBytes.equals(bytes), 'launch_write_failed');
    await handle.close(); handle = undefined;
    await ownedDirectory(directory, directoryIdentity);
    // link fails if target exists, including a symlink. It never replaces it.
    await fs.link(temporary, target);
    published = true;
    ensure(await removeOwned(temporary, temporaryIdentity, bytes), 'launch_cleanup_failed');
  } catch (error) {
    if (handle) {
      // Capture even a short write through our held descriptor before cleanup.
      try { const partial = await boundedHandleBytes(handle, bytes.length); if (sameIdentity(partial.info, temporaryIdentity)) capturedBytes = partial.bytes; } catch {}
      await handle.close().catch(() => {}); handle = undefined;
    }
    if (temporaryIdentity && capturedBytes) {
      await removeOwned(temporary, temporaryIdentity, capturedBytes).catch(() => {});
      if (published) await removeOwned(target, temporaryIdentity, bytes).catch(() => {});
    }
    throw failure(error.code === 'EEXIST' ? 'launch_access_exists' :
      typeof error.code === 'string' && error.code.startsWith('invalid_launch_') ? error.code : 'launch_access_failed');
  }
  let released = false;
  return async function release() {
    if (released) return false;
    released = true;
    try {
      await ownedDirectory(directory, directoryIdentity);
      return await removeOwned(target, temporaryIdentity, bytes);
    } catch { throw failure('launch_cleanup_failed'); }
  };
}
