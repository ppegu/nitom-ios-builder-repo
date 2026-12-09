#!/usr/bin/env node
// Dependency-free owner runner. The public builder never needs private app tooling or credentials.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const parent = path.dirname(root);
let cacheRoot = root;
try {
  const marker = JSON.parse(fs.readFileSync(path.join(parent, 'nitom.workspace.json'), 'utf8'));
  if (Object.values(marker.projects ?? {}).some((relative) => path.resolve(parent, relative) === root)) {
    cacheRoot = parent;
  }
} catch {
  // Independent cloud checkout: caches stay under this repository.
}
const cache = path.join(cacheRoot, '.cache');
const directories = {
  NITOM_CACHE: cache,
  npm_config_cache: path.join(cache, 'npm'),
  BUNDLE_PATH: path.join(cache, 'bundle'),
  BUNDLE_USER_HOME: path.join(cache, 'bundler'),
  CP_HOME_DIR: path.join(cache, 'cocoapods'),
  CP_CACHE_DIR: path.join(cache, 'cocoapods-cache'),
  TMPDIR: path.join(cache, 'tmp'),
  TMP: path.join(cache, 'tmp'),
  TEMP: path.join(cache, 'tmp'),
};
for (const directory of Object.values(directories)) fs.mkdirSync(directory, { recursive: true });
const [command, ...args] = process.argv.slice(2);
if (!command) throw new Error('Expected a command');
const child = spawn(command, args, {
  cwd: root,
  env: { ...process.env, ...directories, COCOAPODS_DISABLE_STATS: 'true' },
  stdio: 'inherit',
  windowsHide: true,
});
child.on('error', (error) => {
  console.error(error.message);
  process.exitCode = 1;
});
child.on('exit', (code) => {
  process.exitCode = code ?? 1;
});
