# Gancho — Smart Clipboard

> Your clipboard, everywhere — private by design. Gancho is a local-first
> clipboard history and curated snippet library for Mac, iPhone, iPad, and the
> rest of the Apple platform family, built so future non-Apple clients can join
> without rewriting the core.
>
> *Gancho* means “hook” in Spanish: it is where you hang everything you copy.
> And when something *tiene gancho*, it hooks you.

**[gancho.app](https://gancho.app)** · [Releases](https://github.com/johnny4young/gancho/releases) · [Changelog](CHANGELOG.md)

[![CI](https://github.com/johnny4young/gancho/actions/workflows/ci.yml/badge.svg)](https://github.com/johnny4young/gancho/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/johnny4young/gancho?sort=semver)](https://github.com/johnny4young/gancho/releases/latest)
[![License: FSL-1.1-MIT](https://img.shields.io/badge/License-FSL--1.1--MIT-blue.svg)](LICENSE)
![Platforms](https://img.shields.io/badge/platforms-macOS%20·%20iOS%20·%20iPadOS-blue)
![Swift 6.2](https://img.shields.io/badge/Swift-6.2-orange)

**Status: public v0.16.0; in active development toward 1.0.**
**Source version: v0.16.0.** The published direct download (build 28) supports
Apple Silicon Macs on macOS 15.0 (Sequoia) and later (including macOS 15.0–15.3,
which had no installable release prior to v0.14.0), with model-backed AI and
Liquid Glass gated on macOS 26+. Intel Macs stay on v0.10.2. Local history and
manual OCR are Free; Pro activation through Polar is included.

![The Gancho panel in graphite showing the explicit iCloud sync opt-in prompt over synthetic clipboard history](site/assets/v0.16.0-release.png)

*v0.16.0 with synthetic fixtures.*

[Download v0.16.0](https://github.com/johnny4young/gancho/releases/tag/v0.16.0)
for zero analytics (TelemetryDeck removed completely), opt-in iCloud sync with a
dedicated Privacy switch, board-preserving v2 backups with expiry protection,
in-place archived-history merge and restore undo in the Privacy Center, broader
credential URL detection across YAML/JSON/commands, a macOS launch-deadlock fix,
unified dialog buttons, hardened Polar 404 handling, and Sparkle `2.11.1` — on
top of the cursor-anchored Quick Paste mini-list, Open in browser (`⇧⌘O`) and
Reveal in Finder (`⇧⌘R`), offline local domain monograms for URL rows, Move
pasted item to top, configurable panel fonts and `⌘+`/`⌘-`/`⌘0` zoom, lossless
JSON formatting with **Sort JSON keys**, **Literal text** mode and brace
escapes for code snippets, fuller Maccy history imports, hardened Universal
Clipboard / iPhone Mirroring secret privacy, macOS 15.0 (Sequoia) support on
Apple Silicon, compact high-density list mode (`⌘D`), detachable floating peek
windows (`⌘O`), chained developer actions in `⌘K`, GitHub-flavored Markdown
table previews on Mac and iOS, refined secret detection with local keyed-hash
"Not a secret" / "Mark as secret" overrides, direct-download Pro via Polar
(perpetual license + 1 year of included updates), signature-verified local CLI
and one-step MCP client setup, encrypted iCloud sync metadata, encrypted
history, text recipes, meaning suggestions, selected context for AI tools,
translation with installed languages, free OCR from images or screen regions,
saved filters, and combined text copying. The signed, notarized DMG, checksum,
and signed Sparkle feed are published; Homebrew distributes the same artifact
and bundled CLI. iOS/iPadOS targets require iOS 26, but App Store and TestFlight
distribution remain in preparation.

**Validation boundary:** the signed two-Mac matrix, macOS 15 physical/VM
acceptance, VoiceOver, screen-capture permission/display acceptance, and real
pastes into iPhone Mirroring remain pending after publication. Use disposable
data and backups for those checks; green CI and artifact QA do not certify them.
See the [release notes](docs/releases/v0.16.0.md), [changelog](CHANGELOG.md),
and [release requirements](docs/RELEASING.md).

## Install (macOS)

```bash
brew install --cask johnny4young/tap/gancho
```

Or download the signed, notarized DMG from
[GitHub Releases](https://github.com/johnny4young/gancho/releases/latest). The
cask also puts the `gancho` CLI on your `PATH`.

## The redesigned panel

Redrawn in the v0.12.0 source. The Mac panel is neutral graphite with Gancho's
own typefaces, and lime marks only what Return does. Rows show the clip itself,
the preview says what each key pastes, ⌘K holds every action a clip has, and the
empty, no-match, secret and Private Mode states teach the next key. Search
modes, board and kind chips with counts, an optional ambient colour and the
gallery layout behind ⌘G remain.

<table>
  <tr>
    <td colspan="2"><img src="site/assets/screen-panel-peek.png" alt="Gancho panel in graphite: rows that show each clip, the selected row's lime Return key and a link preview listing what each key pastes"><br><sub>A link names its scheme, host, path, query and fragment, decodes each parameter and lists what Return and ⌥Return paste — parsed on the Mac, never fetched — above one dock: Copy, Plain and Actions on ⌘K. The main button reads Copy because the capture runs without the direct pasting permission (Accessibility on macOS 15–26, Device Control and Data Access on macOS 27.0–27.2, or System & App Protection Override on macOS 27.3+); with it, the button names the app it pastes into.</sub></td>
  </tr>
  <tr>
    <td width="50%"><img src="site/assets/screen-panel-gallery.png" alt="Gancho panel gallery layout in dark mode with a colour clip selected"><br><sub>⌘G shows the history as cards; a color opens with its HEX, RGB, HSL and Swift values and its contrast.</sub></td>
    <td width="50%"><img src="site/assets/screen-panel-ambient.png" alt="Gancho panel with the optional ambient colour behind an image clip"><br><sub>Optional ambient colour: a faint wash of the selected image's own colour, off by default. An image's peek lists its dominant colours.</sub></td>
  </tr>
</table>

<sub>Captured by `MarketingScreensUITests` from the v0.12.0 source with synthetic data.</sub>

## Contents

- [The redesigned panel](#the-redesigned-panel)
- [Product goal](#product-goal)
- [Platform plan](#platform-plan)
- [Current capabilities](#current-capabilities)
- [Build and run from source](#build-and-run-from-source)
- [Layout](#layout)
- [Privacy invariants](#privacy-invariants)
- [More docs](#more-docs)
- [Contributing](#contributing)
- [Acknowledgements](#acknowledgements)
- [License](#license)

## Product goal

Gancho should become the private memory layer for everything people copy and
reuse. Its launch wedge can target developers and power users first, while the
product language remains broad enough for anyone who repeatedly copies work
between devices:

- **Capture safely.** Automatic on macOS, intentional on iOS/iPadOS/visionOS,
  with sensitive pasteboard markers vetoed before any content read.
- **Retrieve instantly.** Exact, fuzzy, and regex history search first; local
  semantic retrieval then grounds Q&A and smart organization.
- **Reuse anywhere.** Paste-back, snippets, templates, pins, and App Intents
  make captured work reusable without changing context.
- **Sync without servers by default.** Apple-platform sync uses the user's
  iCloud account through a `SyncEngine` boundary; future transports plug into
  the same boundary.
- **Earn trust visibly.** No analytics, and no clipboard content in logs,
  diagnostics, or error reports — ever.

Together on macOS: SQLCipher-encrypted local history, opt-in private iCloud
sync (Pro) with no intermediary server, live notices when an MCP client reads
your clips, and free manual OCR for images and screen regions.

## Platform plan

| Platform | Role | Capture model |
| --- | --- | --- |
| macOS | Primary creation surface | Automatic pasteboard monitoring with adaptive polling |
| iOS | Companion and capture surface | Share Extension, `UIPasteControl`, foreground actions, App Intents |
| iPadOS | Power companion | iPad-native navigation and keyboard workflows |
| visionOS | Apple ecosystem coverage | iPad-compatible build first; native spatial UI only if usage justifies it |
| watchOS | Lightweight viewer | Pins/recent items only; watchOS has no pasteboard API |
| Android / Windows / Linux | Future analysis only | Capability matrix and portable data envelope research; no implementation commitment yet |

The engineering rule is simple: platform-specific capture/UI code stays at the
edges; models, privacy policy, storage/search contracts, sync, and intelligence
stay in reusable modules.

## Current capabilities

<table>
  <tr>
    <td width="50%"><img src="site/assets/screen-ocr-peek.png" alt="Text recognized from an image beside the panel preview"><br><sub>Free manual OCR: the recognized text sits beside the image, ready to copy, open or translate.</sub></td>
    <td width="50%"><img src="site/assets/screen-library.png" alt="Library cards for code, color, image and a protected clip"><br><sub>Visual Library cards; a protected clip stays masked.</sub></td>
  </tr>
  <tr>
    <td width="50%"><img src="site/assets/screen-privacy-settings.png" alt="Gancho privacy settings on Mac"><br><sub>Settings › Privacy opens with four tiles: capture, encryption, skipped protected copies and sync.</sub></td>
    <td width="50%" align="center"><img src="site/assets/screen-ios-masked.png" width="260" alt="Masked token preview on iPhone"><br><sub>On iPhone a token stays masked on long-press and is not offered for sharing.</sub></td>
  </tr>
</table>

<sub>Screens captured from the app's UI tests with synthetic data.</sub>

**Capture & privacy**

- macOS pasteboard monitor: adaptive low-power polling, screen-lock and
  private-mode pause, own-write suppression, Universal Clipboard badge, rich
  payloads (text, RTF, HTML, image, file URLs), lossless bursts, off-main reads.
- Sensitive `org.nspasteboard` types (`ConcealedType`, `TransientType`,
  `AutoGeneratedType`) veto capture before any content read. On the Mac, so does
  an excluded app in front when the monitor detects the copy (preloaded password
  managers and banking apps, plus any you add); "ignore next copy".
- On-device sensitive-data detector (cards via Luhn; AWS/Stripe/GitHub/Slack
  keys; PEM keys; probable passwords) with masked previews and short expiry.
- Retention engine: global and per-kind expiry, sensitive auto-expire, pins
  exempt, background purge.

**Storage & search**

- SQLCipher-encrypted GRDB/SQLite store with sealed content-addressed disk
  blobs, lazy thumbnails, paged metadata-only lists, versioned migrations,
  device-aware dedup, and always-available JSON/CSV export.
- FTS5 full-text search (exact / fuzzy / regex; filters by kind, source app,
  date) with dedicated short-prefix indexes so fuzzy recall stays responsive
  while typing. When a fuzzy page has room left, recent clips that hold the text
  inside a word follow the ranked ones. The 100k-item performance harness
  measures cold startup and reproducible warm rounds separately.
- A 512-dimension on-device embedding index used by Ask your clipboard and
  auto-board suggestions. Main history search remains FTS5 exact/fuzzy/regex.

**macOS app**

- Menu-bar agent and resizable floating panel (⇧⌘V), solid by default with an
  optional translucent Liquid Glass background: keyboard-first, type-to-search, composable source/kind/board/date filters, editable titles and
  explicit Save/Cancel text refinement, per-kind previews, a privacy-safe
  read-only full-content preview (⌘Y), paste-back via synthetic ⌘V
  (layout-aware keycodes, plain-text paste, restore-previous), onboarding,
  Settings, and the Privacy Center. A Compact/Standard/Large Panel size picker
  that shows the active preset, the translucent background option, and text
  size persist across relaunches.
- Pins and boards (multi-membership collections) and a unified Library for
  boards and snippets. Boards can use a fixed accessible color and an optional
  emoji identity that persists and syncs across Mac, iPhone, and iPad. A local,
  one-time suggestion offers to promote a clip to a snippet after its third
  successful reuse.
- Multi-selection via Shift or Command-click, with batch add-to-stack,
  add-to-board, and delete-with-Undo actions. Selected file clips drag together
  as independent file URLs when the whole selection is file-safe.
- Curated snippets and pins can be donated to Spotlight with structural
  redaction and a Settings switch that removes Gancho's system index immediately.
- Guided Maccy/CSV history import uses a read-only preview, source validation,
  atomic deduplication, cancellation, and a content-free final summary.

**iPhone & iPad app**

- Intentional capture only: Save button, `UIPasteControl`, Share Extension, and
  App Intents / Shortcuts. Keyboard extension with history, widgets, iPad split
  view, source-app filtering, editable clip titles and text, and on-device
  enrichment of clips captured on the device.

**On-device intelligence** (zero network — every tier runs on the device)

- Deterministic tier-0 classifier — 17 kinds (URL, email, phone, address, date,
  color, JWT, JSON, UUID, code + language, credit card, tracking number, …) in
  under 5 ms.
- Manual image OCR on macOS (Free): the recognized text appears in
  the panel's peek beside the image, one selectable region per line. Copy a
  line or all of it, edit inline, and save only on request. It works with
  automatic OCR disabled, never copies a recognized secret automatically,
  preserves newer clipboard copies, and never rewrites the source image.
- Screen-region OCR on macOS (Free): press Control–Option–T or
  choose **Copy text from screen** in the menu, then drag with the hook-and-crosshair
  cursor. Escape cancels. The shortcut is configurable in Settings. Capture
  permission is requested only when invoked; each selection stays on the display
  where its drag began. Non-sensitive results copy as plain text without pasting
  or saving the capture; recognized secrets require explicit review. **Review**
  allows editing, copying and explicitly saving a clip;
  a newer clipboard copy is preserved. See [screen OCR](docs/SCREEN-OCR.md).
- Apple Intelligence titles (fallback-safe), automatic screenshot OCR (Pro), and semantic
  indexing for grounded Q&A and board suggestions — each behind a per-stage
  toggle on the Intelligence screen.
- Developer actions (JWT decode, JSON pretty/minify, Base64, URL parse, color
  conversion, UUID formats), also exposed as App Intents. In the Mac peek they
  sit under **More actions**, which remembers whether it is open.
- Smart Paste — rewrite a clip before pasting (summarize, fix grammar, change
  tone, key points), translate, and redact PII — all on-device and secret-safe.
- Ask your clipboard — grounded Q&A over history (semantic retrieval + the
  on-device model), with sensitive clips filtered out.
- Auto-board — suggest the board a clip belongs to from its semantic neighbors.
- **Up next** (Mac, off by default in **Settings › Capture › Open
  Intelligence…**) — offers a clip you have pasted from Gancho at least twice
  into the app in front, says why, and pastes it with `⌘↩`. Ranked by recency
  and frequency, without Apple Intelligence or the cloud. Its local 30-day log
  holds clip IDs, target bundle IDs, and times only; it skips secrets and masked
  kinds, never syncs or exports, and is erased when Up next is turned off.

**Sync & integrations**

- `CKSyncEngine` over the user's private iCloud database behind the `SyncEngine`
  boundary (clips, board membership, deletions) with a visible sync status. Earlier
  development builds passed real-device smoke; the signed v0.16.0 matrix remains
  pending and must use the released bytes.
- `gancho` CLI and a local, opt-in MCP server with expiring, revocable
  per-client grants, explicit board/time context, independent read/write
  permission, no sensitive clips over MCP, a metadata-only access log in
  **Privacy Center → Agent access**, and visible live read auditing (menu-bar
  dot for 2 minutes and a HUD with client, count, scope, and **Revoke**, both
  quiet in Private Mode and during screen sharing and switchable in
  **Settings › Integrations**, with an **Exposed to agents** badge on exposed
  Library boards), plus a VS Code "Save Selection" command — see
  [docs/INTEGRATIONS.md](docs/INTEGRATIONS.md).

**Monetization & operations**

- StoreKit 2 purchase / restore / entitlement plumbing with a contextual paywall
  and free-tier limits (the App Store products are owner-gated).
- No analytics SDK and no usage events; crash and support bundles remain
  content-free.
- The private activity receipt exposes bounded per-app totals without syncing,
  exporting, or retaining clipboard content.

**Engineering**

- XcodeGen project; Swift 6 strict concurrency (app targets `@MainActor`,
  engine-room targets nonisolated + `Sendable`); a bilingual (English + Spanish)
  String Catalog gate; accessibility (VoiceOver, Dynamic Type,
  reduce-transparency); and shared platform-neutral coordinators in
  `GanchoAppCore` behind durable store and transport-neutral sync boundaries.
- CI covers build/test/lint, an enforced production-source coverage floor,
  serialized StoreKit purchase/restore automation, and scale performance.

## Build and run from source

Prerequisites: an Apple Silicon Mac with macOS 15.0+ to run (macOS 26+ for Liquid Glass and on-device Foundation Models), Xcode 26+ to build, and
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
Install SwiftLint (`brew install swiftlint`) for the lint check below.

```bash
git clone https://github.com/johnny4young/gancho.git
cd gancho
make test    # package unit tests (Swift Testing)
make lint    # check formatting and SwiftLint
make open    # generate Gancho.xcodeproj and open Xcode
```

In Xcode, select the **Gancho** scheme and run it for **My Mac**. The app
lives in the menu bar. A normal launch uses your local clipboard history;
use the existing UI test fixtures for synthetic capture and screenshot work.

The Makefile selects full Xcode when Command Line Tools are active and Xcode
is installed at its standard path. For another Xcode installation, set
`DEVELOPER_DIR` to its `Contents/Developer` directory in the shell. Initial
builds fetch the pinned dependencies; keep the checked-in lockfiles unchanged.
See [dependency maintenance](docs/DEPENDENCIES.md) before intentionally updating them.

`make hooks` is optional: it installs this clone's versioned pre-commit and
pre-push hooks (lint before commits; lint and tests before pushes).
The explicit `make lint` check above works without installing a hook.

| Target | What it does |
| --- | --- |
| `make project` | Regenerate `Gancho.xcodeproj` from `project.yml` |
| `make build` | Build the macOS app (unsigned Debug) |
| `make build-tests` | Build the macOS app and its test bundles without running them |
| `make build-ios` | Build the iOS app (unsigned Debug, generic device) |
| `make install-ios` | Build the iOS app team-signed and install it on the connected iPhone/iPad |
| `make test` | Run package unit tests |
| `make coverage` | Run package tests with coverage and enforce the production-source floor |
| `make test-storekit` | Run serialized StoreKit purchase/restore entitlement automation |
| `make test-ui` / `make test-ui-ios` / `make test-ui-ipad` | Run the macOS / iPhone / iPad XCUITest suites |
| `make release-check` | Verify `project.yml`, `CHANGELOG.md`, and release templates are in sync |
| `make package-macos` | Build `dist/Gancho-<version>.zip` for release QA |
| `make qa-release` | QA the newest release ZIP, or `ARTIFACT=/path/to/Gancho.app` |
| `make site-check` | Verify the static website and its product-truth contract under `site/` |
| `make format` / `make lint` | Format / verify Swift sources |
| `make hooks` | Opt in to the versioned pre-commit and pre-push checks |
| `make clean` | Remove generated project and build artifacts |
| `make open` | Generate and open the Xcode project |

### Run on a real device

The keyboard, widgets, and the "ready to paste" Live Activity only come alive on
hardware. Plug in an iPhone/iPad, trust the Mac, then:

```bash
make install-ios                      # auto-detects the connected device
make install-ios IOS_DEVICE=<uuid>    # or target one explicitly
make install-ios DEVELOPMENT_TEAM=<team-id>
```

`make install-ios` team-signs the build (Xcode-managed provisioning, so the app
and its extensions get profiles on first run) and installs it with `devicectl`.
The Makefile defaults to the maintainer's development team, but forks and CI can
override `DEVELOPMENT_TEAM` without editing the file. Open Gancho on the device
from the Home Screen. List devices and their UUIDs with
`xcrun devicectl list devices`. After installing, enable the keyboard in
Settings → General → Keyboard → Keyboards → Gancho (turn on Full Access for clip
history), and Live Activities under the Gancho app's settings.

### Release and website workflow

Release metadata is intentionally boring and synchronized:

- `project.yml` owns `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`.
- `CHANGELOG.md` keeps `[Unreleased]` plus the newest released `## [x.y.z]`
  entry matching `MARKETING_VERSION`.
- `docs/releases/vX.Y.Z.md` contains the curated, outcome-led GitHub Release
  body for the current version, including install/update instructions,
  availability limits, and verified artifact evidence.
- `.github/workflows/release.yml` gates tagged `v*` releases with
  `make release-check`, lint, tests, macOS build, iOS build, packaging, and
  artifact QA before publishing the signed DMG, checksum, curated release note,
  Homebrew cask update, and signed appcast.
- `.github/workflows/pages.yml` deploys the landing from `site/` to Cloudflare
  Pages (`https://gancho.app`) and keeps the signed Sparkle appcast on GitHub
  Pages (`https://johnny4young.github.io/gancho/appcast.xml`, the app's feed URL).

See [CHANGELOG.md](CHANGELOG.md) and [docs/RELEASING.md](docs/RELEASING.md) for
the full release runbook, signing/notarization secrets, and manual QA checklist.

## Layout

```text
Apps/GanchoMac          macOS menu-bar agent + floating panel
Apps/GanchoiOS          iPhone/iPad app (+ Share, keyboard, widgets)
site/                   Cloudflare landing source + signed appcast source
CHANGELOG.md            Release notes that must match MARKETING_VERSION
docs/releases/          Curated GitHub Release notes, one file per version
docs/RELEASING.md       Release/versioning, signing, QA, and Pages runbook
docs/PRODUCT-TRUTH.md   Tested matrix tying public claims to source evidence
Packages/GanchoKit      One SwiftPM package — seven library products + a CLI:
  GanchoKit               models, GRDB store, retention, snippets, sync boundary
  ClipboardCore           pasteboard adapters, capture + intelligence policy
  GanchoAI                on-device classifiers, annotation, embeddings, QA
  GanchoDesign            shared design tokens and components
  GanchoSync              CKSyncEngine adapter (the only module importing CloudKit)
  GanchoAppCore           shared platform-neutral application coordinators
  GanchoMCP               local MCP tools over the store boundary
  gancho                  CLI + stdio MCP server
docs/ARCHITECTURE.md    Engineering decisions and invariants
project.yml             XcodeGen source of truth for Gancho.xcodeproj
```

`Gancho.xcodeproj` is generated and git-ignored. Change `project.yml`, then run
`make project`.

## Privacy invariants

- Never store content tagged with `org.nspasteboard.ConcealedType`,
  `org.nspasteboard.TransientType`, or `org.nspasteboard.AutoGeneratedType`.
- Never add an analytics SDK, and never put clipboard content in logs, crash
  reports, issue templates, or support bundles.
- The Privacy Center's activity receipt stores only per-day integer totals and
  validated, bounded app identifiers on that device, retains 13 rolling months,
  never syncs or exports, and can be cleared without deleting history.
- iOS, iPadOS, and visionOS use intentional capture only. No background
  pasteboard polling on those platforms.
- Any external model or transport must be opt-in per action and show exactly
  what would leave the device.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the full architecture and
platform strategy.

## More docs

- [Selected context for AI](docs/SELECTED-CONTEXT.md)
- [Text recipes](docs/TEXT-RECIPES.md)
- [Scoped hybrid retrieval](docs/HYBRID-RETRIEVAL.md)
- [On-device translation](docs/TRANSLATION.md)
- [Snippet draft recovery](docs/SNIPPETS.md)
- [Everything else, by topic](docs/README.md)

## Contributing

Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md) for the full
guide. In short: branch off `main`, keep the change coherent, open a PR against
`main`, and get CI green (macOS + iOS builds, package tests with an 80% coverage
floor, swift-format + SwiftLint, and the metadata/site/product-truth gates).
PRs merge with a merge commit once the branch is up to date with `main` and
every review thread is resolved; the branch is deleted automatically on merge. Please read
the [Code of Conduct](CODE_OF_CONDUCT.md); report security issues per the
[Security Policy](SECURITY.md).

## Acknowledgements

Gancho is built on excellent open-source work, including
[GRDB.swift](https://github.com/groue/GRDB.swift) and
[SQLCipher](https://www.zetetic.net/sqlcipher/) for encrypted local storage,
[KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) for the
global hotkey, and [Sauce](https://github.com/Clipy/Sauce) for
keyboard-layout handling.

## License

[FSL-1.1-MIT](LICENSE) © 2026 Johnny Young.
