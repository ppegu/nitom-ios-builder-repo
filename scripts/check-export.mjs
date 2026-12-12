#!/usr/bin/env node
// Shared by the private exporter and the public CI repository. No package dependencies.
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const STATIC = new Set([
  '.gitattributes',
  '.gitignore',
  '.npmrc',
  '.github/workflows/build-ios.yml',
  'README.md',
  'Gemfile',
  'Gemfile.lock',
  'package.json',
  'package-lock.json',
  'export-manifest.json',
  'scripts/check-export.mjs',
  'scripts/build-ios.mjs',
  'tools/run.mjs',
]);
const NATIVE_EXT =
  /\.(?:h|m|mm|cpp|swift|plist|storyboard|xcprivacy|entitlements|xcconfig|xcscheme|pbxproj|json|png|jpg|jpeg|webp|svg|ttf|otf)$/i;
const SECRET = [
  /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/,
  /\bgh[pousr]_[A-Za-z0-9]{36,}\b/,
  /\bgithub_pat_[A-Za-z0-9_]{40,}\b/,
  /\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/,
  /\bAIza[0-9A-Za-z_-]{35}\b/,
  /\b(?:sk_live_|rk_live_)[A-Za-z0-9]{16,}\b/,
  /["'](?:private_key|client_secret|refresh_token)["']\s*:\s*["'][^"']{12,}["']/i,
];
const FORBIDDEN_BUNDLE = [
  '/_local/google-id-token',
  'dev.listener@nitom.example',
  'KitGalleryScreen',
  'sourceMappingURL=',
];

export function sha256(data) {
  return createHash('sha256').update(data).digest('hex');
}
export function assertNoCredentials(text, file) {
  if (SECRET.some((pattern) => pattern.test(text))) throw new Error(`Credential pattern found in ${file}`);
}
export function allowedExportPath(file) {
  if (STATIC.has(file)) return true;
  if (/^ios\/(?:Podfile(?:\.lock)?|\.xcode\.env)$/.test(file)) return true;
  if (file === 'ios/bundle-nitom.sh') return true;
  if (
    [
      'ios/tests/PlaybackPolicyTests.mm',
      'ios/tests/MediaCacheTests.mm',
      'ios/tests/run-playback-policy-tests.mjs',
    ].includes(file)
  )
    return true;
  if (/^ios\/Config\/(?:Debug|Release|Public)\.xcconfig$/.test(file)) return true;
  if (/^ios\/Nitom\/Fonts\/(?:Inter|Unbounded)-OFL\.txt$/.test(file)) return true;
  if (file === 'ios/prebuilt/main.jsbundle') return true;
  if (/^ios\/prebuilt\/assets\//.test(file))
    return /\.(?:png|jpg|jpeg|webp|gif|ttf|otf|mp4|m4a|mp3|wav|pdf)$/i.test(file);
  if (/^ios\/(?:Nitom\/|Nitom\.xcodeproj\/)/.test(file)) return NATIVE_EXT.test(file);
  if (/^native-specs\/(?:package\.json|NitomSpec\.podspec)$/.test(file)) return true;
  return /^native-specs\/generated\/[A-Za-z0-9_./-]+\.(?:h|m|mm|cpp)$/.test(file);
}

export function listExportFiles(root) {
  const files = [];
  function walk(dir, prefix = '') {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      if (prefix === '' && entry.name === '.git') continue;
      const rel = `${prefix}${entry.name}`;
      if (entry.isSymbolicLink()) throw new Error(`Symlink forbidden: ${rel}`);
      if (entry.isDirectory()) walk(path.join(dir, entry.name), `${rel}/`);
      else if (entry.isFile()) files.push(rel);
      else throw new Error(`Non-regular file forbidden: ${rel}`);
    }
  }
  walk(root);
  return files.sort();
}

export function auditExport(root, { checkManifest = true } = {}) {
  root = fs.realpathSync(root);
  const files = listExportFiles(root);
  const hashes = {};
  for (const file of files) {
    // Metro asset paths can include the original directory name "src"; only binary/media extensions are allowed there.
    const bundledAsset = file.startsWith('ios/prebuilt/assets/');
    if (
      !allowedExportPath(file) ||
      (!bundledAsset && /(?:^|\/)(?:src|backend|docs|node_modules|Pods|build|xcuserdata)(?:\/|$)/i.test(file)) ||
      /(?:^|\/)Local\.xcconfig$/i.test(file)
    ) {
      throw new Error(`Not on the public export allowlist: ${file}`);
    }
    const bytes = fs.readFileSync(path.join(root, file));
    const text = bytes.toString('utf8');
    assertNoCredentials(text, file);
    if (file.endsWith('.sh') && text.includes('\r')) throw new Error(`Shell script must use LF line endings: ${file}`);
    if (/[A-Z]:[\\/](?:Users|Nitom)[\\/]|\/Users\/[^/]+\//.test(text))
      throw new Error(`Local absolute path found in ${file}`);
    if (file === 'ios/prebuilt/main.jsbundle') {
      // Hermes bytecode magic, independent of bytecode version. No plain app JS is exported.
      if (bytes.length < 64 || bytes.readBigUInt64LE(0) !== 0x1f1903c103bc1fc6n)
        throw new Error('Expected compiled Hermes release bytecode');
      for (const marker of FORBIDDEN_BUNDLE)
        if (text.includes(marker)) throw new Error(`Development/source-map marker in bundle: ${marker}`);
    }
    if (file !== 'export-manifest.json') hashes[file] = sha256(bytes);
  }
  for (const required of [
    'tools/run.mjs',
    'package.json',
    'package-lock.json',
    'ios/Podfile',
    'ios/bundle-nitom.sh',
    'ios/prebuilt/main.jsbundle',
    'ios/Nitom.xcodeproj/project.pbxproj',
    'native-specs/NitomSpec.podspec',
    'native-specs/generated/NitomSpec.h',
    'ios/Nitom/NitomMediaCache.h',
    'ios/Nitom/NitomMediaCache.mm',
    'ios/Nitom/NitomMediaCachePolicy.h',
    'ios/Nitom/NitomMediaCachePolicy.mm',
    'ios/Nitom/NitomMediaCacheStore.h',
    'ios/Nitom/NitomMediaCacheStore.mm',
    'ios/Nitom/NitomShare.h',
    'ios/Nitom/NitomShare.mm',
    'ios/Nitom/NitomPhotos.h',
    'ios/Nitom/NitomPhotos.mm',
    'ios/Nitom/NitomUploadFiles.h',
    'ios/Nitom/NitomUploadFiles.mm',
    'ios/tests/PlaybackPolicyTests.mm',
    'ios/tests/MediaCacheTests.mm',
    'ios/tests/run-playback-policy-tests.mjs',
  ]) {
    if (!files.includes(required)) throw new Error(`Required export file missing: ${required}`);
  }
  const pkg = JSON.parse(fs.readFileSync(path.join(root, 'package.json'), 'utf8'));
  if (pkg.codegenConfig || pkg.scripts?.postinstall || pkg.scripts?.prepare)
    throw new Error('Public manifest must not scan private app specs or run project install hooks');
  for (const [name, version] of Object.entries({ ...pkg.dependencies, ...pkg.devDependencies })) {
    if (
      name.startsWith('@nitom/') ||
      (version.startsWith('file:') && !(name === 'nitom-native-specs' && version === 'file:native-specs'))
    ) {
      throw new Error(`Private/local source dependency forbidden: ${name}`);
    }
  }
  const lock = JSON.parse(fs.readFileSync(path.join(root, 'package-lock.json'), 'utf8'));
  for (const [key, value] of Object.entries(lock.packages || {})) {
    if (key && !key.startsWith('node_modules/') && key !== 'native-specs')
      throw new Error(`External lockfile path forbidden: ${key}`);
    if (String(value.resolved || '').includes('../') || String(value.resolved || '').includes('@nitom/'))
      throw new Error(`Private lockfile resolution: ${key}`);
  }
  if (checkManifest) {
    const manifest = JSON.parse(fs.readFileSync(path.join(root, 'export-manifest.json'), 'utf8'));
    if (manifest.format !== 1 || JSON.stringify(hashes) !== JSON.stringify(manifest.sha256))
      throw new Error('Export manifest does not match the complete allowlisted file set');
  }
  return { files: files.length, hashes };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const result = auditExport(path.resolve(process.argv[2] || '../ios-builder'));
    console.log(
      `Public iOS export audit passed: ${result.files} files; hashes, allowlist and credential/source checks passed.`,
    );
  } catch (error) {
    console.error(`iOS export rejected: ${error.message}`);
    process.exitCode = 1;
  }
}
