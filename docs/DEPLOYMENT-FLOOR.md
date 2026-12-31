# Deployment floor — minimum OS

Gancho's source floor is `macOS 15.0 / iOS 26`, and the Mac app builds for Apple
Silicon only (`ARCHS[sdk=macosx*]: arm64` in `project.yml`; platforms in
`Packages/GanchoKit/Package.swift`). The published v0.16.0 DMG, signed Sparkle
feed, and Homebrew cask declare `macOS 15.0` on Apple Silicon (`:sequoia`), with
macOS 26+ enhancements gated by availability. v0.10.2 was the last universal DMG
and remains the final release for Intel Macs.

## How the floor is enforced

- The deployment target itself is the gate: any newer API used without an
  availability guard is a compile error. `make test`, `make coverage`, the
  pre-push hook and PR CI compile only `Packages/GanchoKit`; the app targets
  (`Apps/GanchoMac`, `Apps/GanchoiOS`) are compiled by `make build`,
  `make build-ios`, the UI and StoreKit targets, and the manual `build-apps`
  CI job, so run `make build` before pushing app code.
- The app's `LSMinimumSystemVersion` (`15.0`) and its single `arm64` slice stop
  it from launching on Intel Macs or macOS 14 and earlier.
- Sparkle's `generate_appcast` reads both from the bundle and writes
  `sparkle:minimumSystemVersion` and `sparkle:hardwareRequirements` into the
  new item. `scripts/generate-appcast.sh` fails the release if either is
  missing or wrong (`15.0` and `arm64`), so an older or Intel Mac is never
  offered an update it cannot open.
- `scripts/homebrew/gancho.rb` (the source-built CLI formula) targets
  `depends_on arch: :arm64` and `depends_on macos: :sequoia` (its Xcode 26
  build dependency needs macOS 15.6+). `packaging/Casks/gancho.rb` tracks the
  published DMG and switches to `depends_on macos: :sequoia` when the release
  notes for `MARKETING_VERSION` state a `15.x` floor (`ReleaseMetadataTests`
  and `scripts/check-product-truth.sh`).

## Availability gates

- **macOS 26+ (`#available(macOS 26.0, iOS 26.0, *)`):**
  `FoundationModels` (also `#if canImport(FoundationModels)`: `FoundationModelAnnotator`,
  `SmartPasteService`, `ClipboardQAService`, `TranslationRouting` fallback),
  `TranslationSession(installedSource:target:)` (`#if canImport(Translation)`),
  and Liquid Glass (`GanchoSurface`, `PanelTranslucency`). On macOS 15, Glass
  panels/surfaces render the opaque high-contrast surface with window shadow,
  and model/translate rows fall back or stay hidden while deterministic
  classification, redaction, and OCR continue running.
- **macOS 15.4+ (`#available(macOS 15.4, *)`):**
  `NSPasteboard.general.accessBehavior` in `SystemPasteboardAccessPolicy` (earlier
  Sequoia point releases report `.allowed`). macOS 27.2 removed the
  `EnablePasteboardPrivacyDeveloperPreview` default. In live probes on macOS
  27.2.1 (`26B131`), fresh apps reported `.alwaysAllow` (never `.default`) and
  saw no prompt, so enforcement appears inactive. `.default` keeps mapping to
  `.allowed`: `NSPasteboard.h` documents it as the state before the first prompt.
- **macOS 15.2+ (`#available(macOS 15.2, *)`):**
  `SCScreenshotManager.captureImage(in:)` in `ScreenTextCapture`; macOS
  15.0–15.1 captures the selected display region through `SCShareableContent`,
  `SCContentFilter`, `SCStreamConfiguration`, and
  `SCScreenshotManager.captureImage(contentFilter:configuration:)`.

## Runtime evidence

Compiling at the floor is necessary, not sufficient: regular PR CI runs on
macOS 26+, so the pre-26 `#available` branches above never execute there.
Before publishing a release at this floor, three checks cover macOS 15:

- **Mach-O linkage gate (`scripts/check-macos-floor-links.py`):** runs in
  `scripts/package-macos-dmg.sh`, `scripts/package-macos-zip.sh`,
  `scripts/qa-release.sh`, and the release/canary workflows. It inspects every
  executable in `Contents/MacOS/` and every embedded binary under
  `Contents/Frameworks/*.framework` for `arm64`, `minos <= 15.0`, reachable
  `@rpath` entries inside the bundle (exempting only literal `/usr/lib/swift/`
  install names), and weak-only linkage for post-15.0 frameworks such as
  `FoundationModels.framework`. `Translation.framework` shipped in macOS 15.0
  and is intentionally allowed as `LC_LOAD_DYLIB` (its macOS 26-only
  initializers remain guarded by `#available(macOS 26.0, *)`).
- **Automated macOS 15 smoke & canary (`.github/workflows/macos-15-canary.yml`
  and `verify-macos-15` in `.github/workflows/release.yml`):** runs
  `scripts/smoke-launch-macos.sh` on GitHub Actions `macos-15` to verify the
  linkage gate, `gancho-cli --help`, and a throwaway-store first launch showing
  the welcome window. The manual canary workflow also supports `release_tag`
  (to smoke-test a published DMG) and `package-tests-macos-15` using the newest
  preinstalled `/Applications/Xcode_26*.app`. GitHub scheduled `macos-15`
  runner deprecation for August 2, 2027 and retirement for November 29, 2027;
  migrate or re-gate `verify-macos-15` before brownouts begin.
- **VM-only point-release checks:** smoke-test a signed build in macOS
  15.0, 15.1 and 15.4 VMs on Apple Silicon for capture, paste-back, storage, the
  menu-bar agent, the panel and surfaces without glass, the 15.0–15.1 screen-OCR
  capture fallback, pasteboard access before 15.4, licensing, and a Sparkle
  update.

## Apple Intelligence

`IntelligenceCapability` (GanchoAI) separates OS support from runtime readiness
(`.available`, `.requiresMacOS26`, `.modelUnavailable`):

- `-simulate-sequoia-capabilities` forces `.requiresMacOS26` on macOS so UI
  tests can verify the macOS 15 capability notice on macOS 26+ hosts.
- `-simulate-model-unavailable` forces `.modelUnavailable` so UI tests and
  snapshots stay independent of the host's Apple Intelligence state.
