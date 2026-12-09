import path from 'node:path';
import { parseLaunchArguments } from './launch_args.mjs';
import { createLaunchAccess } from './launch_access.mjs';
import { startServer } from './server.ts';
import { readBounded, record } from './safety.ts';

const launch = parseLaunchArguments(process.argv.slice(2), process.env.PORT);
const configPath = path.resolve(launch.configPath);
const config = record(JSON.parse((await readBounded(configPath, 64 * 1024)).toString('utf8')));
if (launch.port !== undefined) config.port = launch.port;
const running = await startServer(config);
let releaseLaunchAccess;
try {
  releaseLaunchAccess = await createLaunchAccess({ workRoot: config.workRoot, origin: running.origin, token: running.token });
} catch (error) {
  await running.close();
  throw error;
}
process.stdout.write(`Bugu local editor: ${running.origin}/#token=${running.token}\n`);
process.stdout.write('Linux local-only. Original projects are read-only; save-as publishes a new branch.\n');
let stopping = false;
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => {
  if (stopping) return;
  stopping = true;
  running.close().finally(() => releaseLaunchAccess()).catch(() => { process.stderr.write('Shutdown incomplete; preserve the owned working directory for inspection.\n'); process.exitCode = 1; });
});
