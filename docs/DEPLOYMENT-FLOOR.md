# Deployment floor — minimum OS

Gancho's source floor is `macOS 15.0 / iOS 26`, and the Mac app builds for Apple
Silicon only (`ARCHS[sdk=macosx*]: arm64` in `project.yml`; platforms in
`Packages/GanchoKit/Package.swift`). The published v0.13.0 DMG and signed Sparkle
feed declare `macOS 26`; source builds on this branch run on Sequoia (`15.0+`)
with macOS 26+ enhancements gated by availability, and the next release will
update the published Sparkle feed and Homebrew cask to match. v0.10.2 was the
last universal DMG and remains the final release for Intel Macs.

## How the floor is enforced

- The deployment target itself is the gate: any newer API used without an
  availability guard is a compile error in every regular build.
- The app's `LSMinimumSystemVersion` (`15.0`) and its single `arm64` slice stop
  it from launching on Intel Macs or macOS 14 and earlier.
- Sparkle's `generate_appcast` reads both from the bundle and writes
  `sparkle:minimumSystemVersion` and `sparkle:hardwareRequirements` into the
  new item. `scripts/generate-appcast.sh` fails the release if either is
  missing or wrong (`15.0` and `arm64`), so an older or Intel Mac is never
  offered an update it cannot open.
- `scripts/homebrew/gancho.rb` (the source-built CLI formula) targets
  `depends_on macos: :sequoia`. `packaging/Casks/gancho.rb` tracks the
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
  Sequoia point releases report `.allowed`).
- **macOS 15.2+ (`#available(macOS 15.2, *)`):**
  `SCScreenshotManager.captureImage(in:)` in `ScreenTextCapture`; macOS
  15.0–15.1 captures the selected display region through `SCShareableContent`,
  `SCContentFilter`, `SCStreamConfiguration`, and
  `SCScreenshotManager.captureImage(contentFilter:configuration:)`.

## Apple Intelligence

`IntelligenceCapability` (GanchoAI) separates OS support from runtime readiness
(`.available`, `.requiresMacOS26`, `.modelUnavailable`):

- `-simulate-sequoia-capabilities` forces `.requiresMacOS26` on macOS so UI
  tests can verify the macOS 15 capability notice on macOS 26+ hosts.
- `-simulate-model-unavailable` forces `.modelUnavailable` so UI tests and
  snapshots stay independent of the host's Apple Intelligence state.
