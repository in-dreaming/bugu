/** Offline kit admission only. No build, download, native job, browser opening,
 * lock stealing, cleanup, or implicit recovery authority. */
import path from 'node:path';
import { isDeepStrictEqual } from 'node:util';
import { readKit, resolveKitSeed } from './kit_manifest.mjs';
import { parseStartupConfig } from './config.ts';
import { absolute, assert, sha256, within } from './safety.ts';
import { initWorkspaceFromSeed, readWorkspace, readWorkspaceKitBinding } from './workspace_core.mjs';

export async function verifyKit(root) {
  absolute(root);
  const manifest = await readKit(root);
  return { manifest, seed: resolveKitSeed(root, manifest), binding: { root, manifestSha256: sha256(JSON.stringify(manifest)) } };
}
export function externalWorkspace(kitRoot, workspace) {
  absolute(kitRoot); absolute(workspace);
  assert(!within(kitRoot, workspace) && !within(workspace, kitRoot), 'kit_workspace_overlap', 'Use a fresh external workspace.');
}
export async function initKitWorkspace(kitRoot, workspace) {
  externalWorkspace(kitRoot, workspace);
  const { seed, binding } = await verifyKit(kitRoot);
  await initWorkspaceFromSeed(workspace, seed, binding);
}
export async function checkKitBinding(kitRoot, workspace) {
  externalWorkspace(kitRoot, workspace);
  const { seed, binding } = await verifyKit(kitRoot);
  assert(isDeepStrictEqual(await readWorkspaceKitBinding(workspace), binding), 'kit_binding_changed', 'This workspace is bound to another kit location or manifest.');
  const { workRoot, ...expected } = parseStartupConfig({ ...seed, workRoot: path.join(workspace, 'runs', 'preflight', 'work') });
  assert(isDeepStrictEqual(await readWorkspace(workspace), expected), 'kit_binding_changed', 'Workspace configuration differs from its kit.');
}
