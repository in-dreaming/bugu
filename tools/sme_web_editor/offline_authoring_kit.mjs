import { verifyKit, initKitWorkspace, checkKitBinding } from './offline_authoring_kit_core.mjs';
import { main as workspaceMain } from './workspace.mjs';
import { inspectRuntimeHandoff, reproduceRuntimeHandoff } from './runtime_handoff.ts';
import path from 'node:path';
import { absolute, hashString, readBounded, sha256, assert } from './safety.ts';
import { RUNTIME_EXPORT_LIMITS } from './runtime_export.ts';

const USAGE = 'Usage: node kit.mjs verify | init ABS_WORKSPACE | check ABS_WORKSPACE | start ABS_WORKSPACE [--recover RUN_ID] | list ABS_WORKSPACE | retire ABS_WORKSPACE RUN_ID | inspect-handoff ABS_ZIP EXPECTED_SHA256 | reproduce-handoff ABS_ZIP EXPECTED_SHA256 ABS_NEW_OUTPUT';
const MESSAGES = {
  invalid_runtime_handoff: 'Handoff validation failed. Use an intact supported runtime export and the expected SHA-256 obtained independently from its sender.',
  cancelled: 'Handoff reproduction was cancelled. Preserve its partial output and logs; no verified success is claimed.',
  custody_unknown: 'Native process cleanup is unconfirmed. Preserve output and do not start another reproduction until the process is confirmed stopped.',
  kit_runtime: 'Use Linux x86_64 and the exact Node version recorded in this kit manifest.',
  kit_glibc: 'This kit requires the supported Linux glibc host profile (glibc 2.36 or newer).',
  kit_integrity: 'A packaged file differs from the manifest. Obtain an intact trusted distribution.',
  kit_missing: 'A required packaged file is missing. Obtain an intact trusted distribution.',
  kit_extra: 'Unexpected files exist inside the kit. Keep workspaces and other outputs outside the immutable kit.',
  kit_link: 'Kit files and directories must not be symlinks.',
  kit_binding_changed: 'Workspace kit binding differs. Use its original kit at its original location; copying a kit does not migrate existing workspaces.',
  kit_workspace_overlap: 'The workspace and kit must be separate, non-overlapping directories.',
  workspace_active_lease: 'An owner lease exists. Stop its process normally. Use explicit retire only after confirmed process exit.',
  workspace_owner_active: 'Owner PID is still present. Active owners and reused PIDs cannot be retired.',
  workspace_owner_scope: 'Owner boot or PID namespace differs. Preserve evidence; retirement or recovery is blocked.',
  workspace_maintenance: 'Interrupted maintenance is unresolved. Preserve evidence and use a fresh workspace.',
  workspace_permissions: 'Workspace directories must be current-user-owned 0700 and metadata files 0600.',
  workspace_stale_build: 'Frontend bytes do not match this runtime and source. Obtain an intact compatible kit; do not rebuild the installed kit.',
  workspace_missing_build: 'Frontend assets are missing. Obtain an intact kit.',
  EEXIST: 'Destination already exists. Repeated or interrupted initialization never overwrites it. Preserve it and choose a fresh external workspace.',
  unsafe_path: 'Use absolute canonical paths without symlinks or dot components.',
  EADDRINUSE: 'Loopback port is occupied. Preserve retained launch evidence.',
};

export async function main(kitRoot, args = process.argv.slice(2)) {
  const [command, workspace, option] = args;
  if (command === 'inspect-handoff' || command === 'reproduce-handoff') {
    if (args.length !== (command === 'inspect-handoff' ? 3 : 4)) throw new Error('usage');
    const archive = absolute(workspace), expected = hashString(option);
    if (command === 'reproduce-handoff') absolute(args[3]);
    const control = { cancelRequested: false, logBytes: 0 };
    const stop = () => { control.cancelRequested = true; control.terminate?.('cancelled'); };
    // Install before kit admission, so interruption never launches a late child.
    process.on('SIGINT', stop); process.on('SIGTERM', stop);
    try {
      const kit = await verifyKit(kitRoot);
      assert(!control.cancelRequested, 'cancelled', 'Handoff action interrupted.');
      const pin = kit.seed.executables.runtimeV3;
      const manifestSha256 = sha256(await readBounded(path.join(kitRoot, 'manifest.json'), 1024 * 1024));
      if (command === 'inspect-handoff') {
        const inspection = inspectRuntimeHandoff(await readBounded(archive, RUNTIME_EXPORT_LIMITS.zipBytes), expected, pin);
        assert(!control.cancelRequested, 'cancelled', 'Handoff inspection interrupted.');
        process.stdout.write(JSON.stringify({ result: 'inspected', scope: inspection.scope, archiveSha256: inspection.archiveSha256,
          profile: inspection.profile, routeMode: inspection.routeMode, routeStates: inspection.stateIds.length,
          routeEdges: inspection.edgeIds.length, previewSha256: inspection.previewSha256, previewBytes: inspection.previewBytes,
          nativeExecuted: false }) + '\n');
      } else {
        const verify = async () => { await verifyKit(kitRoot); assert(sha256(await readBounded(path.join(kitRoot, 'manifest.json'), 1024 * 1024)) === manifestSha256, 'kit_integrity', 'Kit changed during handoff reproduction.'); };
        const receipt = await reproduceRuntimeHandoff({ archivePath: archive, expectedSha256: expected, output: args[3],
          kitRoot, kitManifestSha256: manifestSha256, runtimePin: pin, verifyKit: verify, control });
        process.stdout.write(JSON.stringify({ result: 'passed', scope: receipt.scope, archiveSha256: expected,
          wav: receipt.wav, receipt: 'success.json', nativeCleanupObserved: true }) + '\n');
      }
    } finally { process.removeListener('SIGINT', stop); process.removeListener('SIGTERM', stop); }
    return;
  }

  if (command === 'verify' && args.length === 1) {
    await verifyKit(kitRoot);
    process.stdout.write('Kit integrity and runtime checks passed. No native executable was launched. Manifest hashes detect corruption, not publisher authenticity.\n');
    return;
  }
  if (command === 'init' && args.length === 2) {
    await initKitWorkspace(kitRoot, workspace);
    process.stdout.write('Private workspace initialized and bound to this kit location. Run check, then start.\n');
    return;
  }
  const valid = ['check', 'list'].includes(command) && args.length === 2
    || command === 'start' && (args.length === 2 || args.length === 4 && option === '--recover')
    || command === 'retire' && args.length === 3;
  if (!valid) throw new Error('usage');
  // Signals during integrity checks must not later create an unwanted server.
  // The workspace CLI installs its own shutdown handlers before launching.
  let interrupted = false;
  const stop = () => { interrupted = true; };
  if (command === 'start') { process.on('SIGINT', stop); process.on('SIGTERM', stop); }
  try {
    await checkKitBinding(kitRoot, workspace);
    if (interrupted) { process.stdout.write('Start interrupted before owner acquisition.\n'); return; }
    // Invocation synchronously installs workspace signal handlers before its first
    // await. Remove our pre-admission handlers only after that handoff.
    const operation = workspaceMain(args);
    if (command === 'start') { process.removeListener('SIGINT', stop); process.removeListener('SIGTERM', stop); }
    await operation;
  } finally {
    if (command === 'start') { process.removeListener('SIGINT', stop); process.removeListener('SIGTERM', stop); }
  }
}
export async function runKitCli(kitRoot, args = process.argv.slice(2)) {
  try { await main(kitRoot, args); }
  catch (error) {
    if (Object.hasOwn(MESSAGES, error?.code)) process.stderr.write(MESSAGES[error.code] + '\n');
    // Never print untrusted parser, path, native output or secret-bearing errors.
    process.stderr.write('Kit command failed. Check trusted distribution integrity, Linux x86_64 and the exact Node version stated in manifest.json. Preserve partial workspace and ownership evidence.\n' + USAGE + '\n');
    process.exitCode = 1;
  }
}
