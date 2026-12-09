import { fileURLToPath } from 'node:url';
import path from 'node:path';
import { generateWebAssets } from './web_assets.mjs';
// Dependency-free type erasure; strict TypeScript checking is a separate gate.
await generateWebAssets(path.dirname(fileURLToPath(import.meta.url)));
process.stdout.write('Built local production frontend.\n');
