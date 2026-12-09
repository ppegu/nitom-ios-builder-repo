# Nitom iOS builder

This public repository builds the native iOS app around a privately compiled, production Hermes bundle. It contains
native iOS sources, generated native module interfaces, assets, dependency manifests/locks and build tooling. It has
no original app JavaScript/TypeScript, app source maps, backend, private product documentation or signing secrets.
Compiled code can still be inspected or reverse engineered; minification and bytecode are not secrecy guarantees.

**Build status, 2026-12-09:** the audited builder is published at
[`ppegu/nitom-ios-builder-repo`](https://github.com/ppegu/nitom-ios-builder-repo).
The [first successful macOS build](https://github.com/ppegu/nitom-ios-builder-repo/actions/runs/48220854309) passed
the native Foundation harness (64 policy and 70 cache assertions in each of Release and Debug, 268 total), compiled
the physical-device arm64 Release app with Xcode 26.3 and produced `Nitom-unsigned.ipa`. The downloaded IPA passed
archive, arm64 executable, compiled Hermes/assets and unsigned-package verification; its SHA-256 is
`4bdf4174eb6a77891bc12af34e086516b047a07e9134896a2dbd5aee3ae835f5`. The resolved Ruby and Pod lockfiles have been
captured for subsequent locked builds. No real API URL or Google OAuth client IDs were configured in that build;
Sideloadly installation and on-device sign-in/playback acceptance remain pending.

The current app bundle identifier is **`app.nitom.mobile`**, selected for the `nitom.app` domain. The first
artifact above used a superseded development identifier. The manual workflow now has public staging API and
Google iOS/web client defaults; check the latest Actions run for the rebuilt artifact and its configuration.
The staging API base is `https://nitom-staging-api.pranpegu997.workers.dev/v1`. Real device acceptance remains
separate from build and artifact verification.

## Build and install

1. Open **Actions → Build unsigned iOS app → Run workflow**. Review the prefilled public staging API base URL
   (ending `/v1`) and Google iOS/web OAuth client IDs; override them for another environment. These identifiers are not secrets; never enter a client
   secret or token. Empty inputs produce an unconfigured build, recorded in `build-info.json`; real API/sign-in
   acceptance requires configured inputs. Pushes and pull requests do not start builds.
2. Download the `Nitom-unsigned-ios-…` artifact after a successful run. It contains `Nitom-unsigned.ipa`, build hashes
   and the resolved Ruby/Pod lockfiles. The archive contains `Payload/Nitom.app`, built for a physical iOS device in
   Release mode. It is deliberately unsigned, so it cannot be installed directly.
3. Extract the downloaded artifact, then open `Nitom-unsigned.ipa` in [Sideloadly](https://sideloadly.io/index.html)
   on your own computer. Connect and select your iPhone, choose the IPA, enter your own Apple account and start the
   local signing/install flow. Follow Sideloadly's device pairing and
   [Developer Mode guidance](https://sideloadly.io/faq) if prompted. Do not give this public repository or its Actions workflow your Apple ID, password, certificate,
   provisioning profile or app-specific password. The workflow does not use any Apple account.

Signing with a personal team has Apple's expiry/device/capability limitations. Push notifications, associated domains,
app groups, Keychain groups and other restricted entitlements may need a paid team and matching provisioning. An
unsigned build or a successful Sideloadly installation does not establish that those services, real Google OAuth,
backend configuration, media playback or all iOS device acceptance checks work. The builder does not bypass signing
or entitlement requirements. Local re-signing may change the bundle identifier and affect OAuth/Keychain behaviour.

## Inputs and repeatability

Keep the private `app/` and this `ios-builder/` directory as siblings. Refresh this repository using the private app's
`scripts/export-ios-builder.mjs` through its tool runner; do not copy the private source tree
here. The exporter runs Metro with development disabled and minification enabled, verifies that dev sign-in/screens
are absent, compiles with the pinned Hermes compiler and generates native interfaces privately. The public local
`native-specs` dependency contains generated ObjC++ headers/code plus codegen provider metadata; dependency codegen
still runs on macOS from public npm packages. There are no raw private TurboModule TS specs here.

Run commands through this repository's dependency-free `tools/run.mjs`; it keeps npm, Ruby, CocoaPods and
temporary files in the owning cache. A registered sibling workspace shares its `.cache`; an independent
cloud checkout uses this repository's `.cache`.

Before publishing, run `node tools/run.mjs node scripts/check-export.mjs .` on a clean export. It rejects non-allowlisted files,
symlinks, app sources/maps, credential patterns, local absolute paths, private package resolutions and changed/missing
manifest files. This is a conservative automated check, not a guarantee that every possible secret can be detected.
Review the complete staged Git file list as well. Run the audit before dependency installation adds ignored outputs.
For a workflow/build-tool-only update, the private exporter accepts `--refresh-build-tools`: it verifies that every
non-tooling file still matches the previous manifest before updating tooling hashes. App/native/dependency changes
require a full export.

The workflow pins action commit SHAs, Node 22.22.2, Ruby 3.3.12, Bundler 4.0.19 and Xcode 26.3 on `macos-15`;
`ruby/setup-ruby` selects the fixed Ruby/Bundler pair rather than relying on the image default. Public hosted images can change, so a
missing Xcode fails explicitly. npm uses `npm ci` with the exported lock. The first macOS build resolves Ruby/Pods
when their locks are absent and reports `hadRubyLock`/`hadPodLock` as false. Copy those artifact lockfiles back into
the private app (`Gemfile.lock`, `ios/Podfile.lock`), then export again. Later builds freeze Ruby and use Pod deployment
mode. A first unlocked dependency resolution is not a reproducible locked native build.

The real macOS Foundation/cache harness result above establishes execution of those native tests. It does not
establish compilation of the complete app, AVPlayer integration or an installable artifact. Check the actual
Actions result and test the resulting app on a device before claiming iOS completion. Build artifacts expire after seven days.

Before archiving, Actions compiles and executes the native Foundation-only playback URL, listening-clock and
recovery-checkpoint and persistent-cache tests in both Debug and Release. This native test source and its build script are
included in the public export; they contain no app JavaScript or TypeScript source. The full archive step also
compiles the AVPlayer bridge and video surface, which these standalone policy tests do not exercise.

Action pins were verified against their upstream releases:
[checkout v6.0.2](https://github.com/actions/checkout/releases/tag/v6.0.2),
[setup-node v6.1.0](https://github.com/actions/setup-node/releases/tag/v6.1.0),
[upload-artifact v6.0.0](https://github.com/actions/upload-artifact/releases/tag/v6.0.0).
[setup-ruby v1.348.0](https://github.com/ruby/setup-ruby/releases/tag/v1.348.0) selects Ruby/Bundler.
The selected Xcode is listed in the
[hosted macOS 15 Intel image inventory](https://github.com/actions/runner-images/blob/main/images/macos/macos-15-Readme.md).
