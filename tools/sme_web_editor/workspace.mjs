import { pathToFileURL } from 'node:url';
import { initWorkspace, checkWorkspace, listRuns, startWorkspace, retireWorkspace } from './workspace_core.mjs';

export async function main(args = process.argv.slice(2)) {
  const [command, root, option, value] = args;
  if (command === 'init' && args.length === 4 && option === '--config') {
    await initWorkspace(root, value); process.stdout.write('Workspace initialized. Run check before start.\n');
  } else if (command === 'check' && args.length === 2) {
    await checkWorkspace(root); process.stdout.write('Preflight passed. No native executable was launched.\n');
  } else if (command === 'list' && args.length === 2) {
    for (const run of await listRuns(root)) process.stdout.write(`${run.runId} ${run.state}${run.recoverFrom ? ` recovery-source=${run.recoverFrom}` : ''}\n`);
  } else if (command === 'retire' && args.length === 3) {
    await retireWorkspace(root, option); process.stdout.write('Dead owner lease archived. All prior run evidence retained.\n');
  } else if (command === 'start' && (args.length === 2 || args.length === 4 && option === '--recover')) {
    // Install handlers before startup; a signal during preflight/publication waits
    // for startup to settle rather than silently abandoning ownership.
    let requested = false, running, stopping;
    const stop = () => { requested = true; if (running && !stopping) stopping = running.close().catch(() => { process.stderr.write('Shutdown incomplete; preserve workspace evidence.\n'); process.exitCode = 1; }); };
    process.on('SIGINT', stop); process.on('SIGTERM', stop);
    try {
      running = await startWorkspace(root, value);
      if (requested) { stop(); await stopping; }
      else {
        process.stdout.write(`Bugu local editor: ${running.origin}\nRun: ${running.runId}\nPrivate launch handoff: ${running.handoff}\nOpen the URL in that private file locally; do not share it. Ctrl-C closes this run. Recovery requires explicit selection in the editor.\n`);
      }
    } catch (error) { process.removeListener('SIGINT', stop); process.removeListener('SIGTERM', stop); throw error; }
  } else throw new Error('usage');
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(error => {
    const messages = {
      executable_changed: 'Pinned executable hash differs. Review the trusted build and configuration.',
      invalid_executable: 'A pinned executable is not Linux ELF.',
      workspace_missing_build: 'Frontend assets are missing or unreadable. Run npm run build in the editor directory.',
      workspace_stale_build: 'Frontend assets are stale. Run npm run build with this Node runtime.',
      workspace_active_lease: 'An owner lease exists. Stop its process normally, or explicitly retire its run only after confirmed process exit.',
      workspace_owner_active: 'Owner PID is still present. Active owners and reused PIDs cannot be retired.',
      workspace_owner_scope: 'Owner boot or PID namespace differs. Preserve the workspace; retirement/recovery is blocked.',
      workspace_lease_mismatch: 'Selected run does not match the owner lease. Inspect list and private lease metadata.',
      workspace_maintenance: 'Interrupted maintenance is unresolved. Preserve the workspace and use a fresh workspace.',
      workspace_permissions: 'Workspace directories must be current-user-owned 0700 and configuration files 0600.',
      invalid_fields: 'Seed or workspace metadata has missing or unsupported fields. Follow the documented strict schema.',
      unsafe_path: 'Paths must be absolute, canonical, regular and free of symlink components.',
      workspace_input_conflict: 'Workspace must be disjoint from registered inputs and frontend assets.',
      workspace_run_limit: 'Workspace retained-run limit reached. Preserve evidence and initialize a new workspace.',
      workspace_run_missing: 'Selected recovery run is not present. Use list for exact retained IDs.',
      invalid_run_id: 'Recovery and retirement require an exact UUID from list.',
      unsupported_runtime: 'This launcher requires Linux and Node 24.3 or newer.',
      EADDRINUSE: 'Configured loopback port is occupied. Review port configuration and retained launch evidence.',
      ENOENT: 'A required input or owner metadata file is missing. Check configuration and retained evidence.',
      EACCES: 'Access or executable permission is missing. Review trusted input permissions.',
      EPERM: 'Process or filesystem access is uncertain. Preserve ownership evidence.',
      EEXIST: 'Destination already exists. Initialization and run publication never overwrite existing data.',
    };
    if (Object.hasOwn(messages, error?.code)) process.stderr.write(messages[error.code] + '\n');
    // Do not echo parser/OS/native messages, paths, tokens, or untrusted input.
    process.stderr.write('Workspace command failed. Check private configuration, permissions, build assets and retained owner evidence.\nUsage: workspace.mjs init ABS_WORKSPACE --config ABS_SEED | check|list|start ABS_WORKSPACE [--recover RUN_ID] | retire ABS_WORKSPACE RUN_ID\n');
    process.exitCode = 1;
  });
}
