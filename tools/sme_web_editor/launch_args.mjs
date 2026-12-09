/** Only the managed preview's fixed loopback flag tuple is accepted. */
export function parseLaunchArguments(args, environmentPort) {
  if (!Array.isArray(args) || ![1, 6].includes(args.length) || typeof args[0] !== 'string' || !args[0] || args[0].startsWith('--')) throw new Error('Usage: node start.mjs launch.json [--host 127.0.0.1 --port PORT --strictPort]');
  function port(value, allowZero) {
    if (typeof value !== 'string' || !/^\d{1,5}$/.test(value)) throw new Error('Invalid local port');
    const number = Number(value);
    if (number < (allowZero ? 0 : 1) || number > 65535) throw new Error('Invalid local port');
    return number;
  }
  const environment = environmentPort === undefined ? undefined : port(environmentPort, true);
  let selected = environment;
  if (args.length === 6) {
    if (args[1] !== '--host' || args[2] !== '127.0.0.1' || args[3] !== '--port' || args[5] !== '--strictPort') throw new Error('Only strict loopback preview flags are supported');
    selected = port(args[4], false);
    if (environment !== undefined && environment !== selected) throw new Error('Conflicting local port selections');
  }
  return { configPath: args[0], port: selected };
}
