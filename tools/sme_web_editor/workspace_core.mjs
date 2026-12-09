/** Linux, trusted cooperating writers only. No native commands, automatic recovery,
 * lock stealing, or deletion of retained evidence. Not hostile-writer CAS. */
import * as fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { randomUUID } from 'node:crypto';
import { verifyWebAssets } from './web_assets.mjs';
import { parseStartupConfig } from './config.ts';
import { absolute, fields, assert, safeExisting, readBounded, scanTree, writeFresh, within, sha256 } from './safety.ts';
import { verifyExecutable } from './runner.ts';
import { startServer, projectPlanSchema } from './server.ts';
import { createLaunchAccess } from './launch_access.mjs';

const SCHEMA = 'bugu.sme.local-workspace/v1';
const UUID = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
const WEB = path.join(path.dirname(fileURLToPath(import.meta.url)), 'web');
const fail = (ok, code) => assert(ok, code, 'Workspace operation blocked; preserve existing files.');
const runId = value => { fail(typeof value === 'string' && UUID.test(value), 'invalid_run_id'); return value; };
async function ownerScope() {
  return { pidNamespace: await fs.readlink('/proc/self/ns/pid'), bootId: (await fs.readFile('/proc/sys/kernel/random/boot_id', 'utf8')).trim() };
}
const json = async file => JSON.parse((await readBounded(file, 64 * 1024)).toString('utf8'));
async function privatePath(file, kind) {
  await safeExisting(file, kind);
  const s = await fs.stat(file);
  fail(s.uid === process.getuid() && (s.mode & 0o777) === (kind === 'directory' ? 0o700 : 0o600), 'workspace_permissions');
  return s;
}
function runtime() {
  const [major, minor] = process.versions.node.split('.').map(Number);
  fail(process.platform === 'linux' && (major > 24 || major === 24 && minor >= 3), 'unsupported_runtime');
}
function seedConfig(raw, root) {
  fields(raw, ['executables', 'projects'], ['recipes', 'port']);
  const parsed = parseStartupConfig({ ...raw, workRoot: path.join(root, 'runs', 'preflight', 'work') });
  const { workRoot, ...seed } = parsed;
  return seed;
}
export async function preflight(root, seed) {
  runtime(); absolute(root);
  const config = seedConfig(seed, root);
  const protectedPaths = [WEB];
  for (const pin of Object.values(config.executables)) {
    await verifyExecutable(pin);
    protectedPaths.push(pin.path);
  }
  for (const project of config.projects) {
    await scanTree(project.path, 20 * 1024 * 1024);
    await readBounded(path.join(project.path, 'project.toml'), 64 * 1024);
    const schema = await projectPlanSchema(project.path);
    if (schema === 'bugu.sme.scene-edit/v3') {
      fail(config.executables.projectV3, 'v3_tool_unavailable');
      await readBounded(path.join(project.path, 'author-spec.json'), 16 * 1024);
      await readBounded(path.join(project.path, 'source-provenance-v3.json'), 256 * 1024);
    }
    protectedPaths.push(project.path);
  }
  for (const recipe of config.recipes) {
    await readBounded(recipe.path, 64 * 1024);
    await scanTree(path.dirname(recipe.path), 20 * 1024 * 1024);
    protectedPaths.push(path.dirname(recipe.path));
  }
  await verifyWebAssets(path.dirname(WEB));
  for (const input of protectedPaths) fail(!within(root, input) && !within(input, root), 'workspace_input_conflict');
  return config;
}
export async function initWorkspace(root, configFile) {
  runtime(); absolute(root); absolute(configFile);
  await privatePath(configFile, 'file');
  return initWorkspaceFromSeed(root, await json(configFile));
}
/** In-memory initialization for a verified kit. Same exclusive publication and
 * private metadata contract as the existing file-based entry point. */
export async function initWorkspaceFromSeed(root, raw, kitBinding) {
  runtime(); absolute(root);
  if (kitBinding !== undefined) validateKitBinding(kitBinding);
  const seed = await preflight(root, raw);
  await safeExisting(path.dirname(root), 'directory');
  // Exclusive directory creation: an incomplete initialization is never overwritten.
  await fs.mkdir(root, { mode: 0o700 });
  await privatePath(root, 'directory');
  await fs.mkdir(path.join(root, 'runs'), { mode: 0o700 });
  await fs.mkdir(path.join(root, 'leases'), { mode: 0o700 });
  await writeFresh(path.join(root, 'workspace.json'), JSON.stringify({ schema: SCHEMA, seed, ...(kitBinding === undefined ? {} : { kitBinding }) }) + '\n');
}
function validateKitBinding(raw) {
  const row = fields(raw, ['root', 'manifestSha256']);
  absolute(row.root);
  fail(typeof row.manifestSha256 === 'string' && /^[0-9a-f]{64}$/.test(row.manifestSha256), 'workspace_kit_binding');
  return row;
}
async function readWorkspaceRecord(root) {
  runtime(); absolute(root);
  for (const dir of [root, path.join(root, 'runs'), path.join(root, 'leases')]) await privatePath(dir, 'directory');
  const file = path.join(root, 'workspace.json'); await privatePath(file, 'file');
  const data = fields(await json(file), ['schema', 'seed'], ['kitBinding']);
  fail(data.schema === SCHEMA, 'workspace_schema');
  if (data.kitBinding !== undefined) validateKitBinding(data.kitBinding);
  return { seed: seedConfig(data.seed, root), kitBinding: data.kitBinding };
}
export async function readWorkspace(root) { return (await readWorkspaceRecord(root)).seed; }
export async function readWorkspaceKitBinding(root) { return (await readWorkspaceRecord(root)).kitBinding; }
export async function checkWorkspace(root) { return preflight(root, await readWorkspace(root)); }
export async function listRuns(root) {
  await readWorkspace(root);
  const names = await fs.readdir(path.join(root, 'runs'));
  fail(names.length <= 4096, 'workspace_run_limit');
  const rows = [];
  for (const name of names.sort()) {
    runId(name); const dir = path.join(root, 'runs', name);
    await privatePath(dir, 'directory');
    await privatePath(path.join(dir, 'launch.json'), 'file');
    const record = fields(await json(path.join(dir, 'launch.json')), ['schema', 'runId', 'recoverFrom', 'pidNamespace', 'bootId']);
    fail(record.schema === SCHEMA && record.runId === name && (record.recoverFrom === null || UUID.test(record.recoverFrom)), 'workspace_run_metadata');
    let state = 'retained';
    try { await privatePath(path.join(dir, 'closed.json'), 'file'); const closed = fields(await json(path.join(dir, 'closed.json')), ['schema','runId']); fail(closed.schema === SCHEMA && closed.runId === name, 'workspace_run_metadata'); state = 'closed'; }
    catch (e) { if (e.code !== 'ENOENT') throw e; }
    rows.push({ runId: name, state, recoverFrom: record.recoverFrom });
  }
  return rows;
}
async function leaseRecord(root) {
  const dir = path.join(root, 'active'); await privatePath(dir, 'directory');
  const file = path.join(dir, 'lease.json'); await privatePath(file, 'file');
  const bytes = await readBounded(file, 4096);
  const row = fields(JSON.parse(bytes.toString('utf8')), ['schema','runId','pid','nonce','pidNamespace','bootId']);
  fail(row.schema === SCHEMA && UUID.test(row.runId) && UUID.test(row.nonce) && Number.isSafeInteger(row.pid) && row.pid > 0, 'workspace_lease_invalid');
  fail(/^pid:\[[0-9]+\]$/.test(row.pidNamespace) && UUID.test(row.bootId), 'workspace_lease_scope');
  return { row, bytes, identity: await fs.stat(dir) };
}
async function archiveLease(root, expected) {
  const actual = await leaseRecord(root);
  fail(actual.identity.dev === expected.identity.dev && actual.identity.ino === expected.identity.ino && actual.bytes.equals(expected.bytes), 'workspace_lease_changed');
  // Unique archive name is never reused. Only cooperating writers hold this lease.
  const archive = path.join(root, 'leases', `${actual.row.runId}-${actual.row.nonce}`);
  try { await fs.lstat(archive); fail(false, 'workspace_archive_exists'); } catch (e) { if (e.code !== 'ENOENT') throw e; }
  await fs.rename(path.join(root, 'active'), archive);
}
export async function retireWorkspace(root, selectedRun) {
  await readWorkspace(root); runId(selectedRun);
  // Serialize reclaimers so one cannot rename a later owner's lease. A crash
  // during maintenance is unknown and intentionally blocks automatic reuse.
  const maintenance = path.join(root, 'maintenance');
  await fs.mkdir(maintenance, { mode: 0o700 });
  try {
    const lease = await leaseRecord(root);
    fail(lease.row.runId === selectedRun, 'workspace_lease_mismatch');
    const scope = await ownerScope();
    fail(lease.row.pidNamespace === scope.pidNamespace && lease.row.bootId === scope.bootId, 'workspace_owner_scope');
    try { process.kill(lease.row.pid, 0); fail(false, 'workspace_owner_active'); }
    catch (e) { if (e.code !== 'ESRCH') throw e; }
    await archiveLease(root, lease);
  } finally {
    await fs.rename(maintenance, path.join(root, 'leases', `maintenance-${randomUUID()}`));
  }
}
async function cleanRun(root, id) {
  const dir = path.join(root, 'runs', id), work = path.join(dir, 'work');
  try { await privatePath(path.join(dir, 'closed.json'), 'file'); }
  catch (e) { if (e.code === 'ENOENT') return false; throw e; }
  const closed = fields(await json(path.join(dir, 'closed.json')), ['schema','runId']);
  fail(closed.schema === SCHEMA && closed.runId === id, 'workspace_run_metadata');
  await privatePath(path.join(work, 'shutdown.json'), 'file');
  await privatePath(path.join(work, 'owner.json'), 'file');
  const shutdown = fields(await json(path.join(work, 'shutdown.json')), ['schema','instanceId','clean']);
  const owner = await json(path.join(work, 'owner.json'));
  fail(shutdown.clean === true && shutdown.schema === 'bugu.sme.web-restart/v1' && shutdown.schema === owner.recoverySchema && UUID.test(owner.instanceId) && shutdown.instanceId === owner.instanceId, 'workspace_shutdown_unknown');
  return true;
}
export async function startWorkspace(root, selectedRun, dependencies = {}) {
  const seed = await checkWorkspace(root);
  const runs = await listRuns(root);
  fail(runs.length < 4096, 'workspace_run_limit');
  if (selectedRun !== undefined) {
    runId(selectedRun);
    fail(runs.some(r => r.runId === selectedRun), 'workspace_run_missing');
    const source = await json(path.join(root, 'runs', selectedRun, 'launch.json'));
    const scope = await ownerScope();
    fail(await cleanRun(root, selectedRun) || source.pidNamespace === scope.pidNamespace && source.bootId === scope.bootId, 'workspace_owner_scope');
    await privatePath(path.join(root, 'runs', selectedRun, 'work'), 'directory');
  }
  const id = randomUUID(), dir = path.join(root, 'runs', id), active = path.join(root, 'active');
  // mkdir is the single-writer admission point. Missing/partial metadata blocks.
  try { await fs.lstat(path.join(root, 'maintenance')); fail(false, 'workspace_maintenance'); } catch (e) { if (e.code !== 'ENOENT') throw e; }
  try { await fs.mkdir(active, { mode: 0o700 }); } catch (e) { if (e.code === 'EEXIST') fail(false, 'workspace_active_lease'); throw e; }
  await writeFresh(path.join(active, 'lease.json'), JSON.stringify({ schema: SCHEMA, runId: id, pid: process.pid, nonce: randomUUID(), ...await ownerScope() }) + '\n');
  const lease = await leaseRecord(root);
  // Test-only scheduling seam; the CLI never supplies dependencies. A delayed
  // contender may have observed the count before a prior owner completed.
  await dependencies.afterLeaseAcquired?.();
  if ((await listRuns(root)).length >= 4096) {
    // No server/run metadata has been published. Archive only this exact lease,
    // retaining evidence rather than stranding an otherwise empty ownership.
    await archiveLease(root, lease);
    fail(false, 'workspace_run_limit');
  }
  await fs.mkdir(dir, { mode: 0o700 });
  await writeFresh(path.join(dir, 'launch.json'), JSON.stringify({ schema: SCHEMA, runId: id, recoverFrom: selectedRun ?? null, ...await ownerScope() }) + '\n');
  const sourceHashes = {}, webHashes = {};
  const sourceRoot = path.dirname(WEB);
  for (const name of (await fs.readdir(sourceRoot)).sort()) if (/\.(ts|mjs)$/.test(name)) sourceHashes[name] = sha256(await readBounded(path.join(sourceRoot, name), 1024 * 1024));
  for (const name of (await fs.readdir(WEB)).sort()) if (/\.(ts|js|css|html)$/.test(name)) webHashes[name] = sha256(await readBounded(path.join(WEB, name), 1024 * 1024));
  await writeFresh(path.join(dir, 'configuration.json'), JSON.stringify({ schema: SCHEMA, runId: id, seed, sourceHashes, webHashes }) + '\n');
  const workRoot = path.join(dir, 'work');
  let running, release;
  try {
    running = await (dependencies.startServer ?? startServer)({ ...seed, workRoot, ...(selectedRun ? { recoverFrom: path.join(root, 'runs', selectedRun, 'work') } : {}) });
    release = await (dependencies.createLaunchAccess ?? createLaunchAccess)({ workRoot, origin: running.origin, token: running.token });
  } catch (error) {
    // Server may have published partial owner metadata; preserve every receipt and
    // lease. No claim that an exception proves absence of live resources.
    if (running) await running.close().catch(() => {});
    throw error;
  }
  let closePromise;
  return { runId: id, origin: running.origin, handoff: path.join(workRoot, 'launch-access.json'), close() {
    return closePromise ??= (async () => {
      await running.close();
      // A resolved close can still represent poisoned native process custody.
      await privatePath(path.join(workRoot, 'shutdown.json'), 'file');
      const shutdown = fields(await json(path.join(workRoot, 'shutdown.json')), ['schema','instanceId','clean']);
      const owner = await json(path.join(workRoot, 'owner.json'));
      fail(shutdown.clean === true && shutdown.schema === owner.recoverySchema && shutdown.instanceId === owner.instanceId, 'workspace_shutdown_unknown');
      fail(await release(), 'workspace_handoff_changed');
      await writeFresh(path.join(dir, 'closed.json'), JSON.stringify({ schema: SCHEMA, runId: id }) + '\n');
      await archiveLease(root, lease);
    })();
  } };
}
