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
  pre-push hook and default owner PR CI compile only `Packages/GanchoKit`.
  The `compile-apps` CI job compiles `Apps/GanchoMac` and `Apps/GanchoiOS` on
  `run_macos && swift` runs (pushes to `main`, forks, bot/non-owner PRs,
  manifest changes, and PRs labeled `ci: macos`), while `build-apps` also
  compiles both on manual dispatch; run `make build` / `make build-ios` before
  pushing app code on owner PRs without `ci: macos`.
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

Compiling at the floor is necessary, not sufficient: pull request CI and local
gates run on macOS 26+, so the pre-26 `#available` branches above never execute
there. Two checks look for an app that does not open on macOS 15:

- `scripts/check-macos-floor-links.py`, run by `scripts/qa-release.sh`, rejects
  a bundle whose binaries need a newer macOS, link `FoundationModels` strongly,
  or depend on a library that is not in the app.
- `.github/workflows/macos-15-canary.yml` launches the packaged app on GitHub's
  `macos-15` runner and waits for the welcome window. `release.yml` requires it
  before publishing. That gate launches an unsigned build, so a failure caused
  only by signing shows up in the `release_tag` run, which launches the
  published DMG. GitHub starts failing `macos-15` jobs on November 1, 2027
  (brownouts; the image is retired on November 29), and a release fails with
  them, so replace the lane before then.

The runner is the last macOS 15 release, so smoke-test a signed build in macOS
15.0, 15.1 and 15.4 VMs on Apple Silicon: capture, paste-back, storage, the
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
