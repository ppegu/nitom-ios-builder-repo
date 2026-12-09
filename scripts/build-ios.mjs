#!/usr/bin/env node
// macOS only. No Apple account, certificates, provisioning profiles or signing secrets.
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const CACHE = path.join(ROOT, '.cache');
const DIST = path.join(ROOT, 'dist');
function run(command, args, cwd = ROOT, capture = false) {
  const result = spawnSync(command, args, {
    cwd,
    env: process.env,
    encoding: 'utf8',
    stdio: capture ? ['ignore', 'pipe', 'inherit'] : 'inherit',
  });
  if (result.status !== 0) throw new Error(`${command} failed (${result.status ?? result.error?.message})`);
  return result.stdout?.trim();
}
export function publicBuildSettings(env) {
  const api = String(env.NITOM_API_BASE_URL || '').trim();
  if (api) {
    if (/[\r\n\t\0$]/.test(api)) throw new Error('Invalid API base URL characters');
    const url = new URL(api);
    if (
      url.protocol !== 'https:' ||
      url.username ||
      url.password ||
      url.search ||
      url.hash ||
      !url.pathname.endsWith('/v1')
    ) {
      throw new Error('API base URL must be public HTTPS, end in /v1 and contain no credentials/query/fragment');
    }
  }
  const ios = String(env.NITOM_GOOGLE_IOS_CLIENT_ID || '').trim();
  const web = String(env.NITOM_GOOGLE_WEB_CLIENT_ID || '').trim();
  for (const id of [ios, web]) {
    if (id && !/^[A-Za-z0-9-]+\.apps\.googleusercontent\.com$/.test(id))
      throw new Error('Expected a public Google OAuth client ID, not a credential');
  }
  const reversed = ios ? `com.googleusercontent.apps.${ios.split('.')[0]}` : 'nitom-unconfigured';
  return {
    args: [
      `NITOM_API_BASE_URL=${api}`,
      `NITOM_GOOGLE_IOS_CLIENT_ID=${ios}`,
      `NITOM_GOOGLE_WEB_CLIENT_ID=${web}`,
      `NITOM_GOOGLE_REVERSED_CLIENT_ID=${reversed}`,
    ],
    configured: { api: Boolean(api), googleSignIn: Boolean(ios && web) },
  };
}
export function validateToolchain({ xcode, ruby, bundler }) {
  if (!xcode.startsWith('Xcode 26.3\n')) throw new Error(`Expected Xcode 26.3, found ${xcode}`);
  // Bundler 4 prints the version alone; earlier releases prefixed it with "Bundler version".
  const bundlerVersion = /^(?:Bundler version )?(\d+\.\d+\.\d+)$/.exec(bundler)?.[1];
  if (ruby !== '3.3.12' || bundlerVersion !== '4.0.19')
    throw new Error(`Expected Ruby 3.3.12 and Bundler 4.0.19; found ${ruby}, ${bundler}`);
  return { xcode, ruby, bundler: bundlerVersion };
}
if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    if (process.platform !== 'darwin')
      throw new Error('A macOS host with the pinned Xcode is required; Windows cannot build an iOS app');
    for (const name of ['tmp', 'bundle', 'bundler', 'cocoapods', 'cocoapods-cache', 'derived-data'])
      fs.mkdirSync(path.join(CACHE, name), { recursive: true });
    Object.assign(process.env, {
      NITOM_PREBUILT_IOS: '1',
      TMPDIR: path.join(CACHE, 'tmp'),
      BUNDLE_PATH: path.join(CACHE, 'bundle'),
      BUNDLE_USER_HOME: path.join(CACHE, 'bundler'),
      CP_HOME_DIR: path.join(CACHE, 'cocoapods'),
      CP_CACHE_DIR: path.join(CACHE, 'cocoapods-cache'),
      COCOAPODS_DISABLE_STATS: 'true',
    });
    const manifest = JSON.parse(fs.readFileSync(path.join(ROOT, 'export-manifest.json'), 'utf8'));
    // Check immutable inputs even when npm/Pods/build directories already exist locally.
    for (const [file, hash] of Object.entries(manifest.sha256)) {
      const actual = createHash('sha256')
        .update(fs.readFileSync(path.join(ROOT, file)))
        .digest('hex');
      if (actual !== hash) throw new Error(`Export input changed: ${file}`);
    }
    const xcode = run('xcodebuild', ['-version'], ROOT, true);
    const ruby = run('ruby', ['-e', 'print RUBY_VERSION'], ROOT, true);
    const bundlerOutput = run('bundle', ['--version'], ROOT, true);
    const { bundler } = validateToolchain({ xcode, ruby, bundler: bundlerOutput });
    const settings = publicBuildSettings(process.env);
    const rubyLocked = fs.existsSync(path.join(ROOT, 'Gemfile.lock'));
    if (rubyLocked) process.env.BUNDLE_FROZEN = 'true';
    run('bundle', ['install', '--jobs', '4', '--retry', '3']);
    const podsLocked = fs.existsSync(path.join(ROOT, 'ios', 'Podfile.lock'));
    run('bundle', ['exec', 'pod', 'install', ...(podsLocked ? ['--deployment'] : [])], path.join(ROOT, 'ios'));
    run('xcodebuild', [
      '-workspace',
      'ios/Nitom.xcworkspace',
      '-scheme',
      'Nitom',
      '-configuration',
      'Release',
      '-sdk',
      'iphoneos',
      '-destination',
      'generic/platform=iOS',
      '-derivedDataPath',
      path.join(CACHE, 'derived-data'),
      'CODE_SIGNING_ALLOWED=NO',
      'CODE_SIGNING_REQUIRED=NO',
      'CODE_SIGN_IDENTITY=',
      'DEVELOPMENT_TEAM=',
      ...settings.args,
      'build',
    ]);
    const app = path.join(CACHE, 'derived-data', 'Build', 'Products', 'Release-iphoneos', 'Nitom.app');
    if (!fs.existsSync(path.join(app, 'Nitom')) || !fs.existsSync(path.join(app, 'main.jsbundle')))
      throw new Error('Release device app or embedded bundle missing');
    const payload = path.join(DIST, 'Payload');
    fs.mkdirSync(payload, { recursive: true });
    fs.cpSync(app, path.join(payload, 'Nitom.app'), { recursive: true });
    run('/usr/bin/ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', 'Payload', 'Nitom-unsigned.ipa'], DIST);
    fs.rmSync(payload, { recursive: true });
    for (const [source, name] of [
      [path.join(ROOT, 'Gemfile.lock'), 'Gemfile.lock'],
      [path.join(ROOT, 'ios', 'Podfile.lock'), 'Podfile.lock'],
    ]) {
      fs.copyFileSync(source, path.join(DIST, name));
    }
    const ipa = fs.readFileSync(path.join(DIST, 'Nitom-unsigned.ipa'));
    fs.writeFileSync(
      path.join(DIST, 'build-info.json'),
      `${JSON.stringify(
        {
          xcode,
          ruby,
          bundler,
          builtAt: new Date().toISOString(),
          commit: process.env.GITHUB_SHA || null,
          signed: false,
          platform: 'iphoneos',
          configuration: 'Release',
          inputExportBuiltAt: manifest.builtAt,
          npmLockSha256: createHash('sha256')
            .update(fs.readFileSync(path.join(ROOT, 'package-lock.json')))
            .digest('hex'),
          ipaSha256: createHash('sha256').update(ipa).digest('hex'),
          hadRubyLock: rubyLocked,
          hadPodLock: podsLocked,
          configured: settings.configured,
        },
        null,
        2,
      )}\n`,
    );
    console.log('Unsigned device Release IPA ready in dist/Nitom-unsigned.ipa. Re-sign locally before installation.');
  } catch (error) {
    console.error(`iOS build failed: ${error.message}`);
    process.exitCode = 1;
  }
}
