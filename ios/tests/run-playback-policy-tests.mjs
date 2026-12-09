// Run through tools/run.mjs. Actual Foundation policy tests require an Apple SDK; no simulator/Pods needed.
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

if (process.platform !== 'darwin') {
  console.error('Native playback policy tests require macOS and Xcode Command Line Tools. No native test ran.');
  process.exit(2);
}
const ios = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const cache = process.env.NITOM_CACHE;
if (!cache) throw new Error('Run with node tools/run.mjs node ios/tests/run-playback-policy-tests.mjs');
const output = path.join(cache, 'tmp', 'ios-playback-policy');
fs.mkdirSync(output, { recursive: true });
function run(command, args) {
  const result = spawnSync(command, args, { stdio: 'inherit', cwd: ios });
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status ?? 1);
}
for (const debug of [0, 1]) {
  const binary = path.join(output, debug ? 'debug' : 'release');
  run('xcrun', ['--sdk', 'macosx', 'clang++', '-std=c++20', '-fobjc-arc', '-fmodules', `-DDEBUG=${debug}`,
    '-framework', 'Foundation', '-framework', 'CoreFoundation', 'Nitom/NitomPlaybackPolicy.mm',
    'Nitom/NitomPlaybackRecovery.mm', 'Nitom/NitomMediaCachePolicy.mm', 'Nitom/NitomMediaCacheStore.mm',
    'Nitom/NitomMediaCache.mm', 'tests/PlaybackPolicyTests.mm', 'tests/MediaCacheTests.mm', '-o', binary]);
  run(binary, [path.join(output, debug ? 'debug-data' : 'release-data')]);
}
