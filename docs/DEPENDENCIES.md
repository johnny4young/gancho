# Dependency management

How Gancho's dependencies stay current without ever letting automation touch
the storage, encryption, signing, or updater path.

## The three lanes

| Lane | Covers | Mechanism |
| --- | --- | --- |
| Dependabot | GitHub Actions; safe SwiftPM packages | Weekly grouped PRs (`.github/dependabot.yml`); security advisories arrive separately, ungrouped |
| Upstream canary | GRDB, SQLCipher.swift, Sparkle, Sauce, KeyboardShortcuts | Weekly workflow (`upstream-canary.yml`) compares `scripts/upstream-pins.env` against the latest upstream releases and opens ONE deduplicated issue on drift |
| Hand-rebased fork | `johnny4young/GRDB.swift` (branch `sqlcipher-7.12.1`) | This runbook only — excluded from Dependabot by name |

**Nothing auto-merges.** The repository has no auto-merge workflow, and the
encrypted store (GRDB fork + SQLCipher.swift), the signing pipeline, and the
Sparkle updater are excluded from Dependabot entirely. A canary report is a
prompt for a human, never a change.

## Pins (`scripts/upstream-pins.env`)

One file records the upstream versions Gancho builds against. The canary
cross-checks the pins that have a tracked source of truth — `SPARKLE` against
`scripts/fetch-sparkle.sh`, `SAUCE` and `SQLCIPHER` against the package lock,
and `KEYBOARDSHORTCUTS` against the app lock — so a pin cannot silently drift
from what the repo actually builds. Update a pin only inside the PR that adopts
the new version.

## Reproducible resolution

Gancho has two dependency roots and therefore two canonical locks:

- `Packages/GanchoKit/Package.resolved` records the standalone package graph
  used by `swift test` and the CLI build.
- `Dependencies/Package.resolved` records the app-wide Xcode graph: every
  GanchoKit dependency plus the project-level `KeyboardShortcuts` package.

`swift-snapshot-testing` lives outside both graphs, in the standalone test
package `Tests/DesignSnapshots` with its own `Package.resolved`. UI test
bundles cannot load Swift Testing, which the library imports, so the UI suite
only captures PNGs and this package compares them. Dependabot watches only
`Packages/GanchoKit`, so the library is bumped by hand.

The generated `Gancho.xcodeproj` remains ignored. XcodeGen's post-generation
hook copies the app lock to the workspace location Xcode expects; never edit
that generated copy. `make dependency-check` proves shared dependencies resolve
to the same revisions in both graphs. Normal SwiftPM and Xcode gates disable
automatic resolution, so an incompatible manifest fails instead of silently
rewriting a lock.

After deliberately changing a package requirement, run
`make resolve-dependencies`. Review both lock diffs and the manifest change,
run the matrix below, and commit them together. Do not run a resolver and then
commit whichever generated lock happened to change. A Dependabot SwiftPM PR
will initially fail the lock-coherence gate until its package update is also
resolved into the app-wide lock with this command.

## Runbook: rebasing the GRDB fork

The fork exists because SQLCipher support requires trait edits GRDB does not
ship. Its branch name encodes the upstream base (`sqlcipher-7.12.1`).

1. **Fetch + branch.** In a clone of `johnny4young/GRDB.swift`:
   `git remote add upstream https://github.com/groue/GRDB.swift` →
   `git fetch upstream --tags` → create `sqlcipher-<newTag>` from the new
   upstream tag.
2. **Re-apply the patch.** Cherry-pick the fork's patch commits (everything on
   the old branch after the old base tag). The patch is deliberately minimal:
   `Package.swift` gains the `SQLCipher.swift` dependency and the `SQLCipher`
   define; `GRDBSQLite` (system SQLite) is removed in favor of
   `GRDBSQLCipher`. Resolve `SQLCipher.swift` to its current release and record
   it — this is the `SQLCIPHER` pin.
3. **Diff the patch.** `git diff <newTag>..sqlcipher-<newTag>` must show ONLY
   the SQLCipher enablement. Anything else means an upstream conflict was
   resolved wrong — stop and re-do the cherry-pick.
4. **Point Gancho at it.** Update the exact fork revision in
   `Packages/GanchoKit/Package.swift`, run `make resolve-dependencies`, and
   update `GRDB`/`SQLCIPHER` in `scripts/upstream-pins.env`.
5. **Test matrix (all must pass before the PR):**
   - `make test` (package suite; includes `GRDBEncryptionTests`,
     `GRDBRawKeyAdoptionTests`, migration + durability suites);
   - `make build && make build-ios` (both shells compile);
   - `GANCHO_PERF=1 make bench` (FTS + semantic budgets at scale);
   - a real-store migration check on a device day: the signed build must open
     the existing encrypted store (see `docs/SECURITY-MODEL.md`).
6. **Rollback.** The old branch is never deleted. Reverting the Gancho-side
   pin commit (branch name + pins) is a complete rollback; no store migration
   is implied by a GRDB rebase alone. If a rebase DID migrate the schema,
   restore from the pre-update backup instead of downgrading in place.
7. **SQLCipher 5 requires an explicit migration, never a drop-in bump.** Every
   encrypted connection goes through `SQLCipherKeying.configure`, which pins
   `PRAGMA cipher_compatibility = 4` and rejects an unexpected `cipher_version`
   major before creating directories, acquiring recovery leases, or opening or
   archiving any database. Moving to SQLCipher 5 must keep existing format-4
   stores readable (via format-4 compatibility or an explicit `sqlcipher_export`
   migration into a new format-5 database with atomic swap and rollback
   verification) and keep the frozen SQLCipher 4 reference database fixture
   (`SQLCipher4ReferenceFixture.swift`) opening cleanly before bumping
   `SQLCipherKeying.expectedMajorVersion`. On any GRDB rebase, also re-check
   `GRDBClipboardStore.formatValidationSQL` against GRDB's
   `Database.validateFormat()` probe statement.

## KeyboardShortcuts

KeyboardShortcuts is an app-level macOS dependency, not part of GanchoKit.
`Apps/GanchoMac/GlobalShortcuts.swift` owns the stable shortcut names and
initial panel binding; changing those raw names would orphan existing user
preferences. Feature controllers register handlers, while Settings and
onboarding use `ShortcutRecorder`, which retains the package's native Cocoa
recorder and manages recording-time registration through public AppKit focus APIs.

Version 3.0.1 is temporarily held by an exact requirement in `project.yml`.
Version 3.1.0 loses the consumed-event result in its local menu monitors and
replays an already handled event. A signed native fixture sent one non-repeat
four-modifier V key press with a menu open: 3.0.1 delivered one down/one up,
while the final strict 3.1.0 control delivered no down callbacks and two up
callbacks, reposting the same key-up event twice. This proves the dependency's menu
behavior in an isolated app, not the complete Gancho composition or the
lowest supported macOS. Do not relax the exact requirement until the native
consumed-event gate passes with the proposed replacement.

Run the following with a local Git checkout containing the canonical app-lock
revision and an existing trusted signing identity:

```bash
KEYBOARDSHORTCUTS_CHECKOUT=/path/to/KeyboardShortcuts \
SHORTCUT_MENU_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
make test-shortcuts-menu
```

The gate
exports that exact revision into a disposable signed fixture, opens a native
menu, and asserts one down/one up callback and no replay for one non-repeat
four-modifier V press. It does not launch Gancho or use its store or preferences.
This interactive gate is separate from package tests and needs a signed
XCUITest runner in an active desktop session.

The 3.0 Swift 6 implementation replaced the
registration engine and renamed `Name(default:)` to `Name(initial:)` without
changing Gancho's stored Carbon key-code/modifier representation. Signed UI
coverage must prove that an existing shortcut restores and has an active
registration without rewriting the maintainer's preference.

The isolated recorder gate is `make test-shortcuts-recorder`, using the same
checkout and signing environment. Before Gancho's integration, on macOS
26.6.2 exact 3.0.1 passed four of five cases: restoration,
cancellation/switching, replacement/relaunch, and
conflict rejection/clearing. Re-recording an already registered binding stays
in recording mode; the same case passes with unmodified 3.1.0. Version 3.0.1
keeps Carbon hot keys registered while pausing callbacks, whereas 3.1.0
temporarily unregisters them so recording can receive the event. This is an
existing limitation of the version already selected by the base branch, not
complete recorder acceptance. Retain the failing assertion and require both
native gates before accepting a future replacement; do not trade the confirmed
menu replay regression for a passing recorder case.

Gancho's shared recorder integration observes `NSWindow.firstResponder` through
its supported KVO contract. A shared MainActor lease disables global registration
while the native recorder holds focus and restores the previous global enabled
state on focus loss, window resignation/closure, detach or dismantle. It preserves
stored values, per-name flags, handlers and native conflict handling; no dependency
source is patched. Window updates reconcile reused field editors. The fixture
compiles this same production source and keeps the original regression checks,
adding globally disabled and individually disabled restoration cases, plus
synchronous focus-completion coverage after ordinary text-field editor reuse. All eight
cases and the independent menu gate must pass on the retained exact version;
the historical four-of-five result is not relabeled as passing integration proof.
The current signed integration run on macOS 26.6.2 passes all eight cases with
zero skips and a fresh synchronous focus measurement for each recording
gesture. Early field-editor ownership uses public view-hierarchy membership
as well as the mature delegate/currentEditor association. A negative wrapper
control omitting that early recognition fails the timing assertion before
recording input; the independent menu gate still passes without replay.
This is evidence on the tested runtime, not minimum-OS or whole-app certification.

Treat every future major update as its own PR. Review the complete upstream API
and registration-lifecycle delta, update `project.yml`, refresh the app lock
with `make resolve-dependencies`, update `KEYBOARDSHORTCUTS` in
`scripts/upstream-pins.env`, and run package, macOS/iOS build, conflict, and
signed shortcut-registration gates before merge.

## Sparkle

Sparkle is not an SPM dependency: `scripts/fetch-sparkle.sh` downloads the
release tarball and verifies a pinned SHA-256. Updating = new version + new
checksum in that script (the canary's `SPARKLE` pin cross-checks it), then the
signed direct-download DMG must build with re-signed helpers and pass
`codesign --verify --deep --strict` before merging. Both `package-macos-dmg.sh`
and signed `package-macos-zip.sh` builds invoke `scripts/finalize-app-signing.sh`
to re-sign auxiliary executables and Sparkle's nested helpers inside-out and
verify that they match the host app's non-adhoc `TeamIdentifier`.

## Bundled typefaces

Three typefaces ship inside the `GanchoDesign` resource bundle
(`Packages/GanchoKit/Sources/GanchoDesign/Resources/Fonts/`) and register per
process (`GanchoFonts`); no target declares them in its Info.plist.
They are not packages: no lane watches them, so an update is a hand-made PR.

| Typeface | File | Version | Source (`google/fonts`) | Licence |
| --- | --- | --- | --- | --- |
| Instrument Serif Regular | `InstrumentSerif-Regular.ttf` (70 KB) | 1.000 | `ofl/instrumentserif` at `0b58fb37` | OFL 1.1 |
| Geist (variable `wght`) | `Geist-Variable.ttf` (169 KB) | 1.800 | `ofl/geist` at `121c8e30` | OFL 1.1 |
| Geist Mono (variable `wght`) | `GeistMono-Variable.ttf` (172 KB) | 1.701 | `ofl/geistmono` at `121c8e30` | OFL 1.1 |

SHA-256 of the bundled files:

```text
498efd461f6ddfcb7a111bf9a565709d2085d48201d501ead960d93e84ffbb88  InstrumentSerif-Regular.ttf
73894e0448cae90a92b6c2f8732b7bb9acb7b94c418bff559dad4a18e1de9659  Geist-Variable.ttf
d00e590b8eb3a59acc329b2d044fd143ae935090b7da33199ebee27cc7de8196  GeistMono-Variable.ttf
```

The licence texts live in `THIRD-PARTY-NOTICES.md`. To update a face, replace
the file with the upstream one unmodified (the OFL reserves the font names for
unmodified copies), update this table and the checksum, and run `make test`:
`GanchoFontsTests` proves each face still registers and that every weight the
interface uses resolves its own instance.

The website serves the same three faces from `site/assets/fonts/` as WOFF2
subsets (Latin, punctuation, arrows; `wght` 400–700 for Geist and 400–600 for
Geist Mono), about 70 KB in all. Neither face declares a Reserved Font Name, so
the subsets keep their names; the licence texts sit beside them in
`LICENSE.txt`. Rebuild them after updating a face, with `fonttools` and
`brotli` installed:

```sh
FONTS=Packages/GanchoKit/Sources/GanchoDesign/Resources/Fonts
RANGE="U+0020-007E,U+00A0-00FF,U+0131,U+0152-0153,U+02C6,U+02DA,U+02DC,U+2010-2027,U+2030-203A,U+2044,U+20AC,U+2122,U+2190-2193,U+21A9,U+21E7,U+2212,U+2215,U+2248,U+2260,U+2264-2265"
fonttools varLib.instancer "$FONTS/Geist-Variable.ttf" wght=400:700 -o /tmp/geist.ttf
fonttools varLib.instancer "$FONTS/GeistMono-Variable.ttf" wght=400:600 -o /tmp/geist-mono.ttf
pyftsubset /tmp/geist.ttf --unicodes="$RANGE" --layout-features='*' --name-IDs='*' --flavor=woff2 --output-file=site/assets/fonts/geist-latin.woff2
pyftsubset /tmp/geist-mono.ttf --unicodes="$RANGE" --layout-features='*' --name-IDs='*' --flavor=woff2 --output-file=site/assets/fonts/geist-mono-latin.woff2
pyftsubset "$FONTS/InstrumentSerif-Regular.ttf" --unicodes="$RANGE" --layout-features='*' --name-IDs='*' --flavor=woff2 --output-file=site/assets/fonts/instrument-serif-latin.woff2
```

## December 2026 storage stack refresh

### Sparkle 2.11.1 → 2.11.2

[The release](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.2)
addresses `GHSA-x8vx-9cjg-vr2f` (high severity: local privilege escalation to
root code execution when `Autoupdate` has no Team ID — unsigned or ad-hoc signed —
and runs in the system domain). Even on 2.11.2, elevated-privilege updates of
apps installed in user-writable parent folders remain a residual risk; keep apps
in admin/root-controlled folders (`/Applications`). It also bundles `#3004`,
`#2998` (delta creation hang), `#3003` (`loadUnaligned` in `generate_appcast`),
`#3002` (`NSLock` in `generate_appcast`), and `#2990` (exact match for
code-signing extended attributes).

The download pin, published SHA-256 digest
(`5bf1bedbee125ed4de7fa2499969976ba5bd8e2a5bd0c2e3a6ad8757178ac528`), and canary
pin moved together in `scripts/fetch-sparkle.sh` and `scripts/upstream-pins.env`.
Nested helpers remain the same four binaries (`Downloader.xpc`, `Installer.xpc`,
`Autoupdate`, `Updater.app`), still shipped ad-hoc upstream.

Helper re-signing and `get-task-allow` stripping now live in
`scripts/finalize-app-signing.sh`, shared by `package-macos-dmg.sh` and signed
`package-macos-zip.sh` builds. It fails closed on entitlement read, lint, or
removal errors, rejects missing Sparkle helpers, and verifies that the host app,
`Sparkle.framework`, and all four nested helpers share the same non-adhoc
`TeamIdentifier`. For `package-macos-zip.sh`, Sparkle is only compiled behind
`GANCHO_DIRECT_DOWNLOAD` (enabled by `package-macos-dmg.sh`), so ZIP helper
re-signing is defense in depth and a notarization fix; unsigned development ZIP
builds still carry ad-hoc helpers. Signed `package-macos-zip.sh` builds without
a provisioning profile still fail in `xcodebuild` (exit 65) because
`Apps/GanchoMac/Gancho.entitlements` requests iCloud and Push Notifications.

The [Sparkle](#sparkle) merge gate passed on December 31, 2026: a Developer
ID-signed direct-download DMG built from this change (not notarized) passed
`codesign --verify --deep --strict --verbose=2`, and `codesign -dvv` reported
`TeamIdentifier=JGWX5ZT2N2` with `flags=0x10000(runtime)` and no ad-hoc
signature on `Gancho.app`, `Sparkle.framework`, and all four nested helpers.
`codesign -d --entitlements :- Gancho.app` confirmed no `get-task-allow` with
production CloudKit/APS entitlements intact.

### Sparkle 2.11.0 → 2.11.1

[The release](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.1)
fixes a heap underflow and overflow when a crafted binary delta is applied
(`GHSA-gp69-q8j4-86h7`), hardens delta patching and signature decoding, and
fixes resuming an update that carries `informationalUpdate`. Exposure here is
low: `site/appcast.xml` lists no delta, and a delta would also need a valid EdDSA
signature. The nested helpers are the same four, and the hardening adopted with
2.11.0 stays as it was.

The download pin, the SHA-256 digest and the canary pin moved together. The
[Sparkle](#sparkle) merge gate and the signed updater smoke check still apply.

### Sparkle 2.10.1 → 2.11.0

[The release](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.0)
hardens release-notes link handling (verifying links are user-initiated),
adds `SUAllowsPackageUpdates` to disable `.pkg` installer updates when an app
ships `.dmg`/`.zip` archives only, and introduces signed-appcast bundle
identifier validation (`<sparkle:bundleIdentifier>` with `SURequireSignedFeed`).
`GHSA-rw5q-p75w-q253` applies to sandboxed apps with
`SUEnableInstallerLauncherService` enabled (the direct-download channel is
unsandboxed and does not enable that service), so this update is adopted as
preventive hardening alongside setting `SUAllowsPackageUpdates = false` in
`project.yml` (`Apps/GanchoMac/Info.plist`). Signed appcast rollout
(`SURequireSignedFeed` / `SURequireFeedBundleIdentifier`) stays deferred until
an explicit migration strategy for clients on `≤ 2.10.1` is planned.

The download pin, published SHA-256 digest, and canary pin moved together in
`scripts/fetch-sparkle.sh` and `scripts/upstream-pins.env`. Nested helpers
remain the same four binaries (`Downloader.xpc`, `Installer.xpc`, `Autoupdate`,
`Updater.app`). The [Sparkle](#sparkle) merge gate passed on December 21, 2026:
a Developer ID-signed direct-download DMG built from this change, with all
nested helpers re-signed, passed `codesign --verify --deep --strict` (not
notarized). Before the next release, run the signed updater smoke check and
inspect the first `generate_appcast` output against `site/appcast.xml`.

- **GRDB fork `7.11.1` → `7.12.1`.** Rebased `johnny4young/GRDB.swift` onto
  upstream `v7.12.1` on branch `sqlcipher-7.12.1`
  (`55926b2ec8768c085ce14e18741c4fc61a0766f0`), leaving `sqlcipher-7.11.1`
  untouched for rollback. The diff against `v7.12.1` touches only `Package.swift`
  to enable `GRDBSQLCipher` with `SQLCipher.swift` `from: "4.22.0"`. Brings the
  WAL snapshot ordering workaround, `SharedValueObservation` deadlock/ordering
  fixes, schema-change statement recompilation, and read reentrancy
  optimizations. Verified `Database.validateFormat()` still executes
  `SELECT * FROM sqlite_master LIMIT 1`, matching
  `SQLCipherKeying.formatValidationSQL`.
- **SQLCipher.swift `4.19.0` → `4.22.0`.** Both canonical locks pin `4.22.0`
  (`356aa093b6b29a66b015f6adb11cf08663504a48`). Updates the SQLite baseline to
  3.55.0, registers `sqlcipher_export()` on connection init, improves `rekey`
  error handling, and updates the manifest `watchOS` floor to v9 for Xcode 27.
  Storage format remains SQLCipher 4 (`SQLCipherKeying.expectedMajorVersion == 4`)
  and the frozen 4.19.0 reference fixture (`SQLCipher4ReferenceFixture.swift`)
  continues to open cleanly. SQLCipher 5 (`5.0.0-rc.1`) stays out of scope until
  an explicit migration path is built.

## October 2026 maintenance review

### Sparkle 2.10.0 → 2.10.1

[The release](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.1)
fixes premature installation from NFC Unicode paths, release-note URL whitespace,
custom-prefix appcast parsing, and localization/appcast-generation details. Its
macOS 12 floor stays below Gancho's. The download pin, the checksum (the release
asset's published digest) and the canary pin moved together in
`scripts/fetch-sparkle.sh` and `scripts/upstream-pins.env`.

The [Sparkle](#sparkle) merge gate passed on November 2, 2026: a Developer
ID-signed direct-download DMG built from this change, with the nested helpers
re-signed, passed `codesign --verify --deep --strict`. It was not notarized.
Before the next release, run the signed updater smoke check and compare the
first `generate_appcast` output with the published feed, because 2.10.1 changes
how that tool writes `sparkle:format` and `sparkle:locales`.

### October 5 canary updates

SQLCipher and Sparkle adopted the stable releases reported by the October 5
canary. KeyboardShortcuts 3.1.0 is deferred after native validation; its
intentional hold does not suppress the canary's newer-release warning. This
maintenance changes dependencies without rebasing the GRDB fork or changing
the application schema.

- **SQLCipher.swift 4.17.0 → 4.19.0.** The existing GRDB fork requirement
  (`from: "4.17.0"`) already admits this version. The annotated release tag
  peels to `39f212458aeb88e33bdac2200a793a3f0d55d32b`; both canonical locks
  use that commit. Its Swift 6.0 / macOS 10.13 / iOS 12 floors fit Gancho.
  [Zetetic's advisory](https://www.zetetic.net/blog/2026/09/08/sqlcipher-4.19.0-release/)
  describes two low-risk issues in older versions: unquoted attached schema
  aliases in `sqlcipher_export` and invalid `hexkey` URI input. Gancho uses a
  fixed `encrypted` alias and `usePassphrase`, not a `hexkey` URI. The reviewed
  paths do not establish exploitability in Gancho; the update still brings
  upstream error-handling and migration fixes. The encryption migration test
  now covers an apostrophe in the directory name and reopening after export.
- **KeyboardShortcuts remains at 3.0.1.** Its annotated tag peels to
  `49c3fc04ea827f816df67843bfcc57286b47ff06`. The app requirement is exact so
  deliberate dependency resolution cannot silently restore the rejected
  3.1.0 release (`772133d9dbe800fdac0473226822994c5c162c58`).
  [The upstream delta](https://github.com/sindresorhus/KeyboardShortcuts/compare/3.0.1...3.1.0)
  changes menu tracking, synthesized Fn handling, and recorder pause/resume;
  it does not require changing Gancho's stable names or stored key codes, but
  native validation found the consumed-event regression described above.
- **Sparkle 2.9.6 → 2.10.0.**
  [The release](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.0)
  raises its macOS floor to 12, below Gancho's floor, and fixes update progress,
  delta handling, and signed-feed diagnostics. The tarball checksum is the
  official release asset's SHA-256. The fetch cache now records both version
  and checksum; an old unmarked framework can no longer silently survive a
  pin update. Offline fixture tests cover reuse, invalidation, missing tools,
  forced downloads, and preservation after failed verification.

### Verification and release gates

The lock revisions above were checked against the upstream annotated tags and
immutable commit manifests. The exact KeyboardShortcuts hold requires
regenerating the app lock and reviewing its origin hash; shared package pins
must remain unchanged. CI must consume both
locks with automatic resolution disabled and pass dependency coherence,
formatting, lint, package encryption/raw-key/migration/durability tests,
StoreKit tests, and both app builds. A local fixture test is not evidence that
the real Sparkle binary was downloaded or signed correctly.

Before releasing the October 5 updates, also record the results that ordinary
unsigned PR CI cannot supply:

- `GANCHO_PERF=1 make bench` for storage/search budgets.
- A signed build reopening a backed-up, existing store produced by the old
  SQLCipher version, checking clips and binary payloads; fresh test databases
  created and reopened with the new version do not prove cross-version upgrade.
- A signed direct-download DMG with re-signed helpers and
  `codesign --verify --deep --strict`, plus the signed updater smoke check.
- Signed shortcut restoration without preference changes, re-recording the
  existing shortcut, cancelling/switching recorders, conflict rejection, and
  function-key activation with a menu open. Check the lowest supported macOS
  and a current supported system. Package conflict tests do not exercise the
  global registration or AppKit recorder lifecycle.
