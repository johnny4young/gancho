# Gancho — Architecture

This document records the engineering decisions the code must respect. Product
planning, pricing, and acceptance criteria live in the maintainer's git-ignored
local planning docs.

## Engineering goal

Gancho is a private, local-first system for capture → recall → reuse:

1. capture clipboard material safely,
2. persist and search it locally at interactive speed,
3. sync it across trusted devices without Gancho-operated servers by default,
4. promote valuable items into a curated snippet library, and
5. keep enough platform boundaries that Android, Windows, and Linux clients can
   be added later without replacing the Apple implementation.

The core product bet is not “AI clipboard.” It is trustworthy reuse: the user
can find, understand, transform, and paste the thing they already copied faster
than recreating it.

## The two worlds

| | History | Library |
| --- | --- | --- |
| Lifetime | Ephemeral, governed by retention and expiry rules | Permanent until the user deletes it |
| Entry | Automatic capture on macOS; intentional capture elsewhere | Promoted from a clip or authored directly |
| Contents | Recently copied material | Snippets, templates, pins, reusable references |
| Default privacy posture | Can expire, mask, or be skipped | User-curated, syncable, exportable |

The bridge is the signature gesture: promote a useful clip into the Library in
one action.

## Layering

```text
Apps and extensions (@MainActor by default)
  ├─ macOS menu-bar / panel / paste-back UI
  ├─ iOS + iPadOS app, Share Extension, keyboard, widgets, App Intents
  └─ future visionOS/watchOS/non-Apple shells

Platform adapters
  ├─ ClipboardCore: macOS polling, iOS intentional capture contracts
  ├─ paste-back and permission/onboarding adapters
  └─ extension-safe entry points

Shared engine-room targets (nonisolated + Sendable)
  ├─ GanchoKit: ClipItem, GRDB store, retention, snippets, sync boundary, diagnostics log
  ├─ GanchoAI: deterministic classifiers, annotation, embeddings, QA, model seams
  ├─ GanchoDesign: tokens and shared component primitives
  ├─ GanchoSync: the CKSyncEngine adapter (only module importing CloudKit)
  └─ GanchoMCP: local MCP tools over the store boundary (driven by the `gancho` CLI)

App-layer models and coordinators (actor-isolated when mutable; NO AppKit/UIKit/SwiftUI/CloudKit)
  └─ GanchoAppCore: the testable app logic both shells share and forward to —
       PanelSearchModel + PanelNavigation + PanelCapturePresentation +
       PanelPreviewModel (macOS panel), HistoryListViewModel (iOS list),
       SyncController, ClipIngestionCoordinator, CaptureLifecycleController and
       PasteBackWorkflow (macOS), ReuseController, ClipCurationController,
       ClipEditingController, ClipPreviewLoader, BoardsController,
       EnrichmentService, DeletionCoordinator, RetentionPass,
       LaunchPresentation (macOS), BoardSuggestionService, ClipItemFactory. Store
       access is facet-typed, so each unit runs against an in-memory fake in
       GanchoAppCoreTests.

Persistence and sync implementations
  ├─ GRDB / SQLite / FTS5 local store with content-addressed disk blobs
  ├─ iCloud-side content encryption via CKRecord `encryptedValues`
  ├─ CKSyncEngine over the user's private iCloud database
  └─ future LAN / self-hosted / non-Apple transports behind SyncEngine
```

`DeviceProvenance` accepts an explicit name reader and only normalizes its value.
`PlatformDeviceProvenance` in the shared app shell owns macOS host-name and iOS
UIKit access; macOS includes only that shared source, while the iOS app, widget
and keyboard targets already include the shared capture shell. Each capture reads
the provider once, without caching, entitlement changes or a fallback identifier.
Package tests inject synthetic values and never discover the test machine's name.
Callers of the package's provenance helper must now supply the reader explicitly.

`CoreSpotlightIndexer` remains the one system-index adapter in AppCore, behind
`SpotlightIndexing` and conditional CoreSpotlight availability. The Mac and iOS
composition roots construct it; policy tests inject a fake. Its curated domain,
privacy filtering and reconciliation are unchanged. This explicit adapter is not
permission for feature controllers to import UI frameworks.

App targets stay thin. If feature logic cannot be tested from a SwiftPM target,
it probably lives in the wrong layer.

`GanchoAppCore` depends only on the transport-neutral `SyncEngine`,
`SyncStateStore`, `SyncOptIn`, and `SyncEnablement` contracts in `GanchoKit`. The macOS and
iOS composition roots inject `GanchoSync.SyncEngineFactory`; the app layer
cannot construct or import the CloudKit implementation.

`ClipIngestionCoordinator` is the shared capture workflow: it maps payloads,
persists and deduplicates them, enqueues the durable row, computes and runs the
enrichment plan, and enqueues enriched metadata. Platform shells own only
capture mechanics and presentation effects such as list or widget
refresh, feedback, and Live Activity state.

On macOS, `CaptureLifecycleController` owns the monitor lifecycle rather than
pasteboard content: start/stop/ignore commands, observable status mirroring,
capture-preference persistence, and the event-driven screen-share auto-pause
check. That check reads app names from an index kept from the workspace's
insertions and removals, because reading a running app's properties is a
LaunchServices round trip per app.
`AppModel` remains the observable facade and retains platform composition such
as monitor construction, denylist callbacks, windows, and presentation effects.
`PanelCapturePresentation` converts that content-free runtime state into a
deterministic notice, action, and footer indicator. SwiftUI rendering and AppKit
actions stay in the macOS shell, while notice precedence remains pure and
covered by `GanchoAppCoreTests`.

`PanelPreviewModel` owns the macOS panel's selected-clip preview session:
metadata-first rendering, editability, and rejection of cancelled or stale
loads. It delegates content access and masking to `ClipPreviewLoader`, so the
panel never creates a second privacy policy. Cancellation is checked before a
durable content read and again before loaded state is applied.
`PanelSelectionModel` owns the observable cursor and visible batch selection
while delegating every transition to the pure `PanelSelection` reducer. Its
cursor invariant keeps preview, default actions, and batch actions on the same
selected row after toggles or result reconciliation. `PanelSearchModel`
preserves a public read-only `selection` snapshot for consumers while keeping
all mutation behind row-aware methods on the collaborator.
`PanelSelectionContextBar` renders batch operations from explicit values and
closures rather than reading the app model. `PanelResultsView` renders empty,
flat, and grouped result states from immutable values and a row builder; it
scrolls by the selected clip identity without owning search or selection.
`PanelSheetPresentations` carries the modal layer — board create/rename, the
board-deletion confirmation, and the single sheet slot shared by snippet filling
and board appearance — binding to the owner's state and reaching the app model
only through closures. `PanelView` retains navigation focus, pagination, row
action effects, and the short preview debounce.

`ClipContentVersion` is the shared in-memory revision key for text previews,
thumbnails, and reviewed snippets. It includes `updatedAt`, because local text
edits deliberately retain their deduplication hash, plus masking and expiry
metadata. Usage bookkeeping does not advance the revision. Preview tasks follow
this identity, and thumbnail consumers share a read/decode until the last visible
consumer cancels. Old versions cannot overwrite a newer cached result. The panel
preview and the Library thumbnails re-read the persisted row after their
asynchronous read, so an edit or protection change during it publishes nothing.

`LibraryClipListModel` owns the Library's paged browse requests, cancellation,
loaded-window preservation, and recoverable load failures. The SwiftUI window
retains its independent snippet draft. Confirmed mutations publish content-free
store-change events; the Library and Spotlight coalesce those events independently.
Captures post a separate `captured` event that Spotlight ignores, because a new
clip cannot change the curated set. A closed or minimized Library defers its
refresh until it is shown again; opening the cached Library also refreshes it. Snippet insertion uses
`SnippetBodyLoader` and the existing safe-delivery boundary to reject a changed
template both before its fields are presented and before insertion.

`PasteBackWorkflow` is the one paste sequence every macOS entry point runs: a
stored clip, a transform, a filled snippet, or a Smart Paste result. It hides
the panel, gives focus a beat to return to the target app, posts the paste, and
credits that app in the reuse ledger only when the paste was really posted; a
copy-only outcome credits none. The shell keeps what differs per entry point:
toasts, reuse suggestions, and snippet usage.

`RetentionPass` is the one retention sequence both shells run: purge, record the
secrets that expired on the on-device receipt, enqueue every deletion still
waiting for iCloud — the purge's tombstones and any earlier one not yet
uploaded — then enforce the tier. The enqueue reads tombstones back only after
the purge's transaction commits, and asks whether sync is on only then; the tier
is read when enforcement runs, so a purchase mid-pass is not overwritten. The Mac runs it at launch and every five minutes; iOS runs it on return
to the foreground (at most once per ten minutes), on the way to the
background, and from background refresh.

`LaunchPresentation` decides what a Mac launch opens: onboarding on a first run,
the pasteboard explainer when macOS is refusing reads, and otherwise nothing at
all — a menu-bar agent has no main window. Onboarding outranks the explainer, so
a first run introduces the app before asking anyone to change a system setting.

`ReuseController` owns the reusable session state that follows successful user
actions: the recent metadata page, local use/search signals, exact-threshold
snippet candidates, cyclic selection, paste-stack ordering, and the
reversible-delete window. The candidate is resolved atomically with the third
successful use and excludes sensitive, archived, and existing-snippet rows;
exact equality makes dismissal one-shot without another persistence flag. The
platform shells keep presentation and give a confident board suggestion
priority so curation prompts never compete. The macOS `AppModel` also keeps
AppKit paste-back, toasts, the menu-bar item, and the concrete
sync-aware deletion mutation, while exposing facade properties so views do not
couple themselves to controller composition.

`ClipCurationController` gives macOS and iOS one policy and mutation sequence
for pinning and promoting snippets. It returns content-free outcomes after the
free-tier gate and durable write, and enqueues successful pin changes. Each
shell maps those outcomes to its own paywall, diagnostics, confirmation, and
list refresh; failed writes never produce success feedback.

`ClipEditingController` applies the same durable-write-before-sync boundary to
user-owned clip metadata. Title edits are shared across macOS and iOS, compare
against the authoritative stored row, and enqueue sync only after a real local
change. AI enrichment uses an atomic title-if-empty write, so an asynchronous
suggested title can never replace a title the user saved while enrichment was
running. Explicit text-body edits preserve the user's exact whitespace, reject
blank/sensitive/binary/file/structured-color payloads, recompute the preview and
FTS projection in one transaction, and delete the now-stale semantic vector.
Receiving a changed text body from sync performs the same vector invalidation;
metadata-only remote updates keep the existing vector.

`ClipPreviewLoader` is the privacy boundary for full-content preview surfaces.
It runs only after a clip becomes the active panel selection or the user invokes
the macOS Command-Y sheet, returns the sanitized metadata preview for sensitive
or intrinsically masked kinds without reading durable content, and otherwise
preserves text, binary, and file-reference representations in memory. The macOS
sheet decodes images and rich text lazily, uses a read-only `NSTextView` for
large selectable documents, and never writes a temporary Quick Look file.

`BoardsController` applies the same boundary to board creation, metadata,
deletion, and clip membership. Board limits fail closed if the authoritative
list cannot be read, protected system boards are rejected before persistence,
and sync work is enqueued only after its local mutation or tombstone commits.
The shells receive content-free outcomes and retain selection, refresh,
diagnostic, paywall, and toast behavior.

### Panel refresh ownership

`PanelSelectionModel` retains cursor identity privately while the existing pure
reducer owns the visible selection set and nearest-row fallback. Same-context
refreshes reconcile the current selection at commit time, including changes made
while a request was suspended. A new query/filter context resets selection.
`PanelSearchModel` invalidates refresh/page ownership on context changes; stale
or cancelled pages cannot append or clear a newer loading indicator. Rows and
snippet matches commit together, and changing context clears the old snippet
action immediately. Browse refreshes retain the loaded window in one read, plus
one page only for a selection displaced across its boundary, never an unbounded
scan for a deleted item. A page requested while a refresh runs is deferred and
loaded once the refresh commits.

Panel rows keep one simultaneous tap recognizer for immediate selection and
read the current native mouse-up click count for double-click paste. This avoids
competition between separate single/double SwiftUI recognizers. Native
regression coverage exercises paste, drag, context menus, range selection and
gallery switching; seed readiness is a separate boundary.

### Design tokens

`GanchoDesign` owns colour, type, spacing, elevation and motion; app views
never write a hex value, a shadow or an animation curve of their own.

- **One accent, and it means "Return does this".** The interface is neutral
  graphite: `ink`, `ink2` and `ink3` for text, `hairline` for strokes,
  `ganchoTab(selected:)` (ink on `selectionWash`) for tabs and rows with no
  resting fill, `ganchoChip(selected:)` (`controlFill` at rest, inverse when
  selected) for chips that have one, and `ganchoInverseBadge()` for a label
  that must stand out. `controlFill` is a translucent fill for any surface;
  `surface(.control)` is the opaque level controls sit on. The lime accent is internal to the module and appears in four
  places only: the search caret, `ReturnKeyCap`, the primary verb
  (`GanchoButtonStyle(.primary)`, or `ganchoPrimaryVerb(in:)` on a custom
  label; both draw `AccentFill` with `OnAccentInk`) and `LiveDot`. It still follows the OS theme colour when the user
  picked one. System controls take `controlTint` through `ganchoTinted()`;
  segmented pickers use `ganchoSegmented()`, whose selected segment is the
  inverse fill (white on the control tint is 2.4:1 in dark).
  `DesignTokenGuardTests` lists, by path, the app files allowed to use each
  accent-bearing component; adding one is a design decision. Keys are drawn
  with `KeyCap`.
- **A row is the clip itself.** `ClipCard` is one grammar on every
  platform: a `ClipTile` (28 pt on the Mac, 40 pt on touch), the content in its
  native form over a quiet description, then the source (its app icon on the
  Mac, its name on iOS) and a short age over the key cap. `ClipRowContent`
  decides both lines per kind from what the row already holds (kind, title,
  stored preview, image header) and never guesses: lines are counted only when
  the preview is the whole clip. `ClipTitlePresentation` drops a title that
  repeats the headline, and `ClipPathParts` leads a path with its filename.
  Tiles are neutral with an outline glyph, except where the content is the
  picture: a colour's swatch, an image's thumbnail,
  and `TimeRing` around a lock for a protected clip with a lifetime
  (`Countdown`; ink, red in the last minute). A protected clip shows its
  stored mask and kind; Private Mode shows three dots. Code in rows and cards
  uses `Syntax.tonal`; the editor and the peek keep the full syntax palette.
  The selected row is `selectionWash` and keeps its ⌘N: Return lives on the
  peek dock's primary verb.
- **Type has three roles** (`GanchoType`): Instrument Serif for titles, Geist
  for interface text, Geist Mono for data, keys and captions. The faces are
  bundled and registered per process by `GanchoFonts`, off the main thread at
  launch and on first use otherwise; a role falls back to the system serif,
  sans or mono face if registration fails. `panelFont`
  routes its `design:` through the roles, keeping Dynamic Type on iOS and the
  panel text-size scale on the Mac. Native forms keep the system font.
- **Contrast is computed, not picked.** `Contrast` holds the WCAG maths and
  `ContrastTokenTests` proves every ink on every surface it sits on. Text on
  an accent fill uses `ContrastingForeground`, which picks the accent's own
  dark ink on lime and black or white elsewhere. A status hue used as text
  goes through `ReadableInk`. Controls that paint their own label in the tint
  (borderless menus, button toggles) take `ganchoInkTint()`.
- **Fixed brand colours are byte pairs** (`GanchoTokens.ColorPair`), resolved
  per colour scheme without AppKit. Resolving a dynamic `NSColor` inside
  `ShapeStyle.resolve` off the main thread blocks on the main actor and hangs
  `swift test`, so contrast tests and the ink rule work on `Color.Resolved`.
- **Buttons have roles** (`GanchoButtonStyle`: primary, secondary, tertiary,
  neutral, destructive). Hover and pressed step the fill's lightness by 8 % and
  16 % (`ButtonStates`, `Contrast.stepped`); keyboard focus draws a 2 pt ring in
  ink outside the control.
- **Surfaces and elevation**: `ganchoSurface(level:)` gives the panel, card
  and control levels. On the Mac the opaque panel and card are the graphite
  pairs `ContrastTokenTests` checks (`ColorPair.panel`, and `ColorPair.card`
  composited over it), in light and dark; iOS keeps the system backgrounds.
  The translucent panel keeps its glass. `ganchoElevation` draws a shadow in light
  mode and a top highlight in dark mode, where shadows do not read.
- **Motion** goes through `GanchoMotion` (`quick`, `smooth`, `leave`, `press`,
  and `travel` for content that moves in and leaves on the `leave` curve).
  Under Reduce Motion, settle animations are instant, arrive and leave become a
  100 ms fade and presses do not scale. `DesignTokenGuardTests` fails the build
  on a literal curve, a raw token that skips its `reduceMotion:` function, a
  literal shadow, a raw status hue used as a foreground, or the accent outside
  its budget.

## Platform contracts

| Platform family | What is allowed | What is forbidden |
| --- | --- | --- |
| macOS | Automatic monitoring via cheap metadata polling, then off-main content reads | Reading content before the sensitive-type veto; blocking the main actor on pasteboard permission prompts |
| iOS / iPadOS | Share Extension, `UIPasteControl`, foreground capture, App Intents, keyboard extension with explicit user action | Background pasteboard polling or marketing that implies silent iPhone capture |
| visionOS | iPad-compatible app first; Universal Clipboard and sync viewer workflows | Native spatial UI before usage data justifies the extra surface |
| watchOS | Viewer, pins, complications/widgets, handoff to iPhone | Capture or pasteboard writes that watchOS APIs do not support |
| Android / Windows / Linux | Analysis only for now: capability matrix, data envelope, and stack options | Implementation commitments, capture adapters, or backend work before an explicit post-PMF decision |

## Frozen client contract

The store is not one wide class to everyone. `Packages/GanchoKit/Sources/GanchoKit/ClientContract.swift` splits it into twelve capability **facets** — `ClipReading`, `ClipSearching`, `SourceAppProviding`, `ClipMutating`, `ReuseSuggestionProviding`, `ClipEnriching`, `BoardStoring`, `SnippetStoring`, `StoreStatsProviding`, `PrivateActivityReceiptStoring`, `ExportProviding`, `StoreMaintaining` — plus two compositions: `GanchoClientStore` (the read/search/board/export surface a third-party or cross-target client may depend on) and `FullClipStore` (everything the first-party apps hold, including content-free source-app discovery, atomic local reuse suggestions, and the bounded local activity receipt). Feature code takes the narrowest facet it needs; only the composition root sees the concrete `GRDBClipboardStore`.

That surface is **frozen**: it is the supported API, so changes to it are deliberate, documented, and reviewed. GRDB-shaped members that are not facet witnesses (`migrate()`, `thumbnailURL(for:)`) live behind `@_spi(GanchoInternal)` so they stay off the ambient app-facing and external surface; the few internal call sites (tests, the perf harness) opt in with `@_spi(GanchoInternal) import GanchoKit`. `ContractFreezeTests` enforces this in CI: every frozen facet stays declared, every requirement stays documented, and the SPI-gated members stay gated.

### Local-agent authorization boundary

The MCP server has no ambient authority. Enabling it only opens the protocol
edge; each process must select an `MCPClientGrant` with an expiry, explicit
`MCPContextPack`, exposure scope, and independent read/write mode. The runner
reloads that grant before every tool call, so disable, expiry, and revoke affect
already-running stdio clients. Context filters are expressed in the store query
where possible and rechecked before content reads; an out-of-context identifier
is indistinguishable from a missing one. Sensitive clips are excluded under all
grants, and the ledger schema can carry policy/count/denial metadata only,
plus the grant's board id, selection size and window at call time. After a
row is written the CLI posts `MCPAccessSignal`, a distributed notification
with no object or user info; the app reads the rows after the last id it saw,
so a forged post can only make it re-read rows that already exist.

The CLI and Settings UI are two control surfaces over the same owner-only config
file. Read-only grants omit mutating tools at the protocol edge. Read-write
grants may organize only inside their approved context and cannot create an
arbitrary board or widen their own scope.

### Commercial entitlement boundary

App Store builds use StoreKit transactions as their entitlement authority.
Direct-download builds use the Polar Customer Portal License Keys API instead: activation
returns an instance identifier, scheduled validation confirms or revokes the
seat, and deactivation releases it. Gancho stores the license key, instance
identifier, and validation timestamps as a device-only Keychain record; the
historical `LicenseTokenStore` API and Keychain account remain stable solely to
preserve source and installed-record compatibility.

No direct-download build mints or verifies a local token, embeds a private
payments key, or sends clipboard content across this boundary. Only an explicit
Polar denial revokes an entitlement. Transport errors and unrecognized
responses retain the last confirmed record, subject to the bounded offline grace
policy. A record issued by a previous provider is the exception: nobody can
confirm or revoke it, so it keeps Pro until the user migrates. Keychain replacement updates the existing record in place so a failed
write cannot delete the last confirmed entitlement before its replacement is
durable.

Database internals are split by stable responsibility rather than hidden behind a generic repository. `GanchoDatabaseMigrator` is the only ordered registry for the append-only migration identifiers; feature-owned migration bodies can remain beside their feature but must source their identifier from that registry. `ClipRow` and `PinboardRow` are focused internal domain mappings, while `GRDBClipboardStore` owns the database handle and query/write behavior. `DatabaseMigrationTests` freezes the identifier sequence, upgrades plaintext and SQLCipher fixtures from v1, v8, and v16, and proves a failed DDL migration rolls back before a clean resume.

## Privacy invariants

1. **Veto before read.** `ConcealedType`, `TransientType`, and
   `AutoGeneratedType` veto capture before any content read.
2. **Metadata is not content.** Polling `changeCount` and type lists is the only
   always-on macOS loop. Full content reads are isolated, cancelable, and never
   run on the main actor.
3. **No analytics, and no clipboard content in observability.** No analytics SDK
   is linked. Logs, crash reports, and support bundles may contain metadata
   buckets only.
4. **No silent iOS capture.** iOS, iPadOS, and visionOS capture is user-initiated
   by design and by App Review reality.
5. **Sync through encrypted envelopes.** The local store may index safe metadata,
   but full content must be encrypted before it is synced.
6. **External processing is opt-in.** Any Private Cloud Compute or third-party
   model action is explicit per action and displays the outbound payload.
7. **Clips never leave the app's process for the menu bar.** The status item
   and its menu live in the main app, so recent clips and their previews stay
   in the encrypted store's process; no helper or shared file carries them.
   Debug builds also accept content-free, nonce-validated command
   notifications, which is how UI tests drive the menu.

## Storage and search

Production storage is GRDB over SQLite with FTS5. SwiftData is not the v1 store:
Gancho needs explicit schema control, fast search, portable export/backup, and a
sync layer whose failure modes are visible.

Store shape:

- `clip` metadata table: id, kind, timestamps, source app/device, sensitivity,
  retention, pin state, content hash, and sync state. Image rows also carry
  their pixel size (v27), read from the image header when the bytes are stored
  and never synced: each device reads its own copy, and
  `backfillImageSizes()` fills older or received rows after launch. The peek
  reads a clip's upload state through `UploadStateProviding`, a metadata-only
  query that never opens the payload.
- content-addressed disk blobs for payload bytes and rich representations,
  encrypted in iCloud via `encryptedValues` on sync; the local database is
  whole-database encrypted with SQLCipher (see "Encryption at rest" below).
- FTS5 tables for searchable text, titles, tags, and snippet bodies.
  The index only finds word beginnings, so a fuzzy page with room left is filled
  by a scan of recent clips that applies the same filters and skips sensitive and
  masked clips. The scan considers the newest 10,000 clips of the history, before
  filtering, and reads at most 2,000 of them or 1 MB of text. Callers that rerank
  or merge results ask for the two groups apart (`ClipSearchQuery.WordMatching`),
  so a mid-word match never goes above a ranked one.
- embedding tables for on-device semantic retrieval.
- a `clip_board` junction plus board metadata and board tombstones.
- `clip_app_stats`: local-only UTC-day integer aggregates for the 13-month,
  explicitly clearable private activity receipt; no content-shaped columns.
- `clip.parts` (v30): a double-copy merge's separator and part lengths, JSON,
  synced encrypted; validated against the text on read and cleared by a text
  edit, so stale boundaries are ignored rather than applied. A separator
  change rewrites the clip in place; Split saves each part through
  `ClipIngestionCoordinator` (classifier, secret detector, dedupe, sync) and
  deletes the merged clip only once every part landed.
- `paste_event` (v29): clip id, validated target bundle id and time for Up
  next. Written only while Up next is on and outside Private Mode, erased when
  it is turned off, pruned past 30 days, deleted with its clip (and when a clip
  turns sensitive), never synced or exported.
- tombstones for sync-compatible deletion.
- an open JSON/CSV export so users can leave without data lock-in.

### CSV migration preview

`ClipImporter.readCSV` owns a synchronous, read-only preview. Its scanner visits one
raw row at a time; header interpretation and candidate projection do not retain a
second complete row matrix. Gancho formula guards are removed only when the header
identifies a Gancho export, and only for the projected fields. Candidate order, column
selection (`text` before `contentText`, `pinned` before `isPinned`, first occurrence of
each name), optional fields, and unsupported-row counts keep the established import
contract.

The document is returned only after the entire scanner succeeds. An unterminated
quoted tail takes precedence over an invalid header, and no partially projected
candidates escape after a parse error. Classification, sensitive-content policy,
deduplication, consent, and the eventual transaction remain the app-layer migration
coordinator's responsibilities. The input string and final candidates still live in
memory; this is not a bounded-memory streaming-file API or a measured performance claim.

### Encryption at rest

The whole local database — every table **and the FTS5 index** — is encrypted with
SQLCipher (256-bit AES). We chose whole-database encryption over field-level
encryption deliberately: field-level would leave the FTS index (and therefore the
searchable text) in cleartext, so a stolen `.sqlite` would still leak content.
With SQLCipher a stolen file reveals nothing — no content, previews, titles, or
searchable tokens — and full-text search keeps working unchanged because it runs
inside the decrypted database.

- **Dependency.** Upstream GRDB cannot enable SQLCipher through a plain SwiftPM
  dependency (package traits need Xcode-UI support GRDB still lacks). The supported
  path is a fork that uncomments the marked `// GRDB+SQLCipher:` lines, pulling
  Zetetic's official `sqlcipher/SQLCipher.swift`. Gancho depends on that fork and
  compiles `GanchoKit` with `SQLITE_HAS_CODEC`. No other SQLite library avoids the
  fork (SQLite.swift ships its own `SQLiteCipher.swift` variant; shareup/sqlite
  wraps GRDB; Realm is end-of-life).
- **Key.** A random 256-bit key, never derived from user input, lives in the
  Keychain (`KeychainPassphraseStore`). Entitled builds use
  `kSecAttrSynchronizable` for multi-device restore plus
  `kSecAttrAccessibleAfterFirstUnlock` so background capture can open the store
  while the device is locked. The direct-download Developer ID build has
  intentionally slim entitlements, so when iCloud Keychain access is unavailable
  it falls back to a device-local (`…ThisDeviceOnly`) key that needs no
  entitlement and never leaves the Mac. Reads prefer that device-local key when
  both forms exist, then fall back to the synchronizable key for restores that
  only have the iCloud copy. The key is never logged. On iOS the app writes it
  to a shared keychain access group (`…gancho.keys`) so the keyboard and widget
  extensions — which open the same App Group database — can read it. The share
  extension reads the same key for a different reason: it never opens the
  database, but it seals each queued capture (`StoreContentKey` →
  `SealedEnvelope`) so nothing waits in the App Group container as plaintext,
  and it refuses to deposit at all when it cannot reach the key. The macOS
  app uses its default keychain (`role: .owner`) and runs a local owner-only
  Unix domain socket key broker (`StoreKeyBrokerServer`, `0600`) that
  authenticates peers via kernel `LOCAL_PEERCRED` + `LOCAL_PEERTOKEN`
  (`audit_token_t`) and `SecCodeCheckValidity` against the host's Team ID and
  CLI bundle identifier. The CLI and MCP server open the store with
  `role: .auxiliary` (`loadExistingKey()` with verified broker fallback), so
  entitled synchronizable keys remain reachable while Gancho is running and
  fail closed with `keyUnreachable` when the app is closed or verification
  fails — never creating a competing local key or archiving history. Any
  previously archived `.unreadable-*` generation readable with a current
  Keychain key is surfaced by `ArchivedStoreRecovery` in Privacy Center for
  transactional dual-key merge (the default: re-sealing blobs under the live
  store's key, migrating an isolated temp copy for older schemas/WALs, skipping
  expired sensitive clips, applying the pre-restore retention guard, and
  retiring the source to `.merged-archive-*`) or explicit atomic replace on
  next launch. The merge shares `StoreSnapshotMerge` and its newer-wins and
  sync rules with backup restore (`docs/ARCHIVE-PUBLICATION.md`), with one
  addition because the archive expires: its pins and boards also go to a newer
  clip here when that clip is another record with the same text, one copied again.
  They are only added, and marked (`UploadMark`) so a newer iCloud copy can't drop
  them. The store does not record a removal, so a pin taken off that clip here comes
  back too. On the same record a missing pin or board stays off, and with another
  text neither is added; the archive is kept in both cases. Saved
  filters and recipes come across too: one that differs from the store's is
  added beside it. Sync state, pending deletions, search history, usage counts
  and MCP logs are not imported. Each blob is tried with every reachable key,
  and a clip whose blob does not arrive is left out, never merged as its
  recognized text; a blob the live store already holds is not needed from the
  archive. The source is retired only after the blobs are synced and
  the WAL is checkpointed into the database file. It keeps its name, ready to
  merge again without duplicates, when a reader blocks that checkpoint, while
  it holds a blob that could not be read or opened, or while it holds a text,
  title, keyword, snippet status, pin or board that did not come across; only a blob that is
  not there counts as missing. A clip already here gains the archived title,
  snippet status, keyword and literal flag it lacks, unless it is newer, has
  another text or either one is a secret, and a keyword in use by another snippet
  here is never taken over; backup restore follows the same rule. A keyword cleared
  here is stored as an empty string, not `NULL`, so neither fills it in again;
  the column never syncs. A blob that cannot be written stops the merge
  before any row changes. **Merge clips** is always offered: only a merge can tell
  that nothing is left, and then it says so and retires the archive. Completed restores keep the displaced store in
  `.replaced-by-restore-*` and surface **Undo last restore** independently in
  Privacy Center; undoing swaps it back via the same two-phase journal and
  returns the displaced generation to `.unreadable-*` so it remains mergeable
  without creating a redo loop. A displaced store that no reachable key opens
  also becomes `.unreadable-*`. Superseded copies (`.replaced-by-restore-*`,
  `.merged-archive-*`, plus expired abandoned `.deleting-*`) expire
  automatically on macOS 30 days after their suffix epoch (floored by the
  first-run activation timestamp after updating). Expiry deletes a copy only
  when a reachable key opens it and it is newer than every `.unreadable-*`
  store no key opens, since its clips may have been lost with that store, and
  nothing at all unless the live store of that folder is open and has clips. A
  copy goes once passes have seen it expired for a day, summed in
  `.archived-copy-expiry.json`: the time between two passes counts for an hour at
  most, so no clock jump is enough. The wait starts again when the copy no longer
  looks expired, when the clock is behind the last pass, or when the file is lost
  or damaged.
  `.unreadable-*` and `.set-aside-by-undo-*`
  never auto-expire. Each archive has its own card and **Delete…**. **Delete
  archived copies** permanently removes the `.unreadable-*`, `.replaced-by-restore-*`,
  `.merged-archive-*`, and `.set-aside-by-undo-*` folders under a shared
  generation lease, and refuses while a restore or an archive is scheduled or
  under way. Each folder is renamed to `.deleting-*` before its files go, so
  an interrupted delete never leaves a partial archive to restore; the next
  delete sweeps it. The iOS
  Privacy Center has no restore, so it sizes and deletes through
  `unrestorableArchivedCopies` / `deleteUnrestorableArchivedCopies`, which
  take an `.unreadable-*` archive only when both scopes of the shared App Group
  Keychain group answered (a key or a definite item-not-found) and SQLCipher
  rejects the first page (`SQLITE_NOTADB`) under every key found. An archive a
  key opens is kept, and so is one left unchecked: no key, a failed Keychain
  read, an I/O or temporary-copy failure, or a linked SQLCipher major mismatch.
  A database that is plaintext, empty or not whole pages is kept too, and so is
  an archive where a key opens one of its eight smallest sealed blobs, which
  proves the key right, or where reading them failed. The delete repeats the
  check under its lease, only on the folders offered when the alert opened;
  deleting fewer than that is recorded in Recent issues. A folder already on
  screen stays there only while no key is proven right or wrong for it. Folder
  names are held in memory only. Probes hold no SQLite lock in the App Group
  container, so a suspended app is not killed for one: an archive opens with
  `immutable=1`, and one with WAL frames is copied to the app's own temporary
  folder first. That copy's folder is locked while in use, so the next such
  probe or delete can sweep the copies a killed process left behind. What
  remains is ambiguous: a damaged first page, or a file in another SQLCipher
  format, reports the same `SQLITE_NOTADB` as a wrong key, so such an archive
  is offered when no sampled blob proves the key; the confirmation warns that
  it may become readable later.
- **Wiring.** `GRDBClipboardStore.encrypted(directory:role:)` loads the key
  (`.owner` for apps, `.auxiliary` fail-closed for CLI/MCP) and opens the pool
  with `SQLCipherKeying.configure(db, key: key)`, which checks the expected
  SQLCipher major version, applies `usePassphrase` and pins
  `PRAGMA cipher_compatibility = 4`. When an `.owner` launch hits a decryption
  failure with a stale device-local key, it falls back to the synchronizable key.
  It keeps the local key, which may be the only one that opens an archived
  database. In-memory test stores and the perf harness stay plaintext.
- **Migration.** On the first encrypting launch, a pre-encryption plaintext store
  (detected by its SQLite magic header) is re-encrypted in place with
  `sqlcipher_export`; no clip is lost.
- **Honest claim.** "Data encrypted on disk and in iCloud, without our own
  servers." Never "zero-knowledge" — the Keychain holds the key.

Performance budgets:

- idle macOS capture loop: <0.5% average CPU and no linear memory growth,
- FTS search at 100k items on a current Mac: cold first query <150 ms and warm
  interactive p95 <50 ms, measured separately over reproducibly shuffled rounds,
- semantic retrieval: <100 ms at 10k vectors before it can be user-facing,
- capture pipeline rules/classification before persistence: <10 ms excluding OS
  pasteboard permission stalls,
- UI list interactions: no main-thread content decryption for off-screen rows.

## Sync boundary

`SyncEngine` is a hard boundary. The shared core never imports CloudKit.

Outbound clip metadata and payload come from the same captured `ClipRow`. An edit
that commits while an upload is being prepared cannot substitute its body under
an earlier revision. Acknowledging that earlier revision leaves the newer edit
pending. Binary reads use the captured content-addressed blob hash; if a
concurrent deletion has already removed that blob, the payload is nil rather
than another generation's bytes. The record's system fields and board
membership are still read in separate transactions.

The first production implementation is CKSyncEngine over the user's private
iCloud database. It must persist engine state, system fields, tombstones, quota
errors, offline recovery, and reset handling explicitly. The same boundary is
what later permits LAN peer-to-peer, a self-hosted transport, or non-Apple
clients without rewriting capture, search, or the snippet model.

Inbound delivery is **push where push works, explicit pull where it doesn't**.
CKSyncEngine auto-fetches ONLY zones it believes changed, and that belief is fed
exclusively by push — `fetchChanges()` (even scoped to explicit zone IDs) never
asks the server otherwise; it logs "no zone IDs needing to be fetched" and skips.
Push needs the right entitlement key per platform (`aps-environment` on iOS,
`com.apple.developer.aps-environment` on macOS — the wrong one is silently
dropped at signing) plus an explicit `registerForRemoteNotifications()` at
launch on both shells. That works for the foreground iPhone app; the macOS
menu-bar **agent** (`.accessory`, resident, no key window) is not a reliable
APNs target, so the adapter's `pollRemoteChanges()` asks the server directly —
one `databaseChanges` round-trip when idle, incremental `recordZoneChanges`
pulls (own tokens, persisted beside the engine blob) only when the server
reports news — and applies through the SAME code path as the engine's push-fed
fetches. Every `start()` runs it (panel open, wake, the Mac's poll timer, iOS
foreground). The adapter reports fetch/apply/save trouble content-free to the
`DiagnosticLog` ("Recent issues"), so a sync break is diagnosed from the log,
not by guesswork.

`SyncPullDriver` applies every fetched page through that same path and returns a
candidate checkpoint only after the whole cycle succeeds. Transient per-record
transport errors, partial apply failures and failed transactions prevent
advancement; successful partial writes are safe to replay through LWW. Records a
replay can never fix — undecodable data or a permanent per-record error such as
an unknown item — are skipped and counted so they cannot wedge the zone, and a
page whose local apply keeps failing is accepted with its failures counted after
four consecutive failed polls.
Checkpoint writes are checked before replacing the in-memory cache; the persisted
poll format remains separate from, and unchanged by, CKSyncEngine's opaque state.
A push-delivery failure therefore remains recoverable even if the engine advances
its own fetch state.

Receive failures remain visible until an independent poll succeeds, and an older
poll cannot clear a newer failure. Concurrent explicit pulls join one in-flight
operation; stopping the adapter cancels polling/recovery and invalidates stale
callbacks. Transient failures have at most three automatic recovery attempts with
backoff respecting CloudKit's retry-after minimum. Invalid
checkpoint encoding, permission/account/quota gates and non-advancing pages need
an explicit retry after remediation, not a hot loop. Package fault tests validate
these contracts without a CloudKit account; live account/device acceptance remains
separate.

### Outbound sync durability

`SyncOutboundWork` is the store-backed delegate boundary for pending reads,
record preparation, acknowledgements and conflicts. Failures remain failures:
no empty-queue fallback, no nil-provider batch after a read error, and no
fabricated local-wins result. Local upload intent is persisted before engine
scheduling. Failed acknowledgements leave durable dirty rows/tombstones for
replay on the next explicit sync/start (not an unbounded cloud-write loop against
a failed database); successful acknowledgements compare the sent clip revision
(within half a millisecond, since a CloudKit round trip is not bit-exact) or the
board's editable fields within the database write, so a newer local edit stays
pending. A record whose saved system fields no longer decode is rebuilt without
them; one that still cannot be built is skipped and counted rather than holding
back the rest of the batch.
Deleting a board advances affected clips' revisions in the same transaction as
their dirty flags and removed memberships; an in-flight pre-deletion clip ack
cannot clear the replacement upload.
Clip conflicts reuse the received-page LWW/membership path; boards retain their
existing server-wins contract rather than adding a cloud timestamp field.
An ignored clip conflict requests a save only when a surviving row remains dirty;
a pending tombstone retains its deletion. Automatic registrations after a fetch,
acknowledgement, restart or failed save synchronously preserve deletions already
in the engine queue, even when their earlier store snapshot still listed an
upload. Explicit user upload intents keep their normal restore ordering.

Account/zone identity resets use an additive optional `identityResetZones` field
in the local poll checkpoint file. The reset intent is saved before identity
writes, and cleared only after all writes succeed. A restart, or the next poll,
resumes an incomplete reset before polling/sending. Independent polling uses the same reset
journal for deleted/missing owned zones, without cancelling its own receive
cycle; it re-registers durable pending work before sending. A local reset failure
cannot acknowledge the new database token, even without a push callback.
Original checkpoint files decode with
no reset pending; no cloud schema or database migration is required. A rollback
must finish or retain any pending identity-reset journal before using an older
binary that does not understand it. Live account switching and multi-device
CloudKit acceptance remain separate from deterministic local fault injection.

### When the iCloud data is deleted

Why a zone disappeared decides what happens. A plain deletion, an encrypted-data
reset and `.zoneNotFound` recreate the zone and upload local history again. A
purge, which is the person deleting Gancho's data in iCloud settings (reason
`.purged`, a reason this version does not know, or `.userDeletedZone` on any
fetch, save or delete), stops sync on this device and keeps every local clip.

- The poll file holds two facts, and neither is inferred from which files exist,
  because the engine saves its state before its first fetch. A database token
  means that a first fetch of this account finished. `zonesToCreate` names the
  zones that iCloud has not confirmed yet.
- After a token, any purge is news. A scan from the beginning (a first sync, an
  account change, a reset, an expired token) also lists old purges without a
  date, so there a purge counts while its zone is still gone. Only the first
  poll after a yes ignores it. That waiver is never saved: if the poll fails or
  the app quits first, a listed purge asks again, because it could be newer than
  the yes. Asking twice is cheaper than a wrong upload.
- Without a yes, the device creates no zone ahead. iCloud decides per zone: a
  save gets `.zoneNotFound` and the zone is created, or `.userDeletedZone` and
  sync stops.
- The adapter polls before it creates an engine, and again after a sign-in or
  when the engine itself lists a purge. Until a poll finds no purge, no zone
  save is queued, and records wait for the first finished poll of the account
  and for a zone that is still to be created. A zone stays in `zonesToCreate` until the engine
  reports it saved, because a sign-in clears the engine's pending changes, or
  until a poll shows that it exists, so a later purge can't be undone by it.
- It stops without touching either checkpoint and reports
  `.paused(.iCloudDataDeleted)`. A crash before the shell records the answer
  finds the same purge on the next launch.
- The shell stores `SyncOptIn.pausedAfterPurge`, and `SyncController` then
  forgets the CloudKit identities and removes the checkpoints, in that order.
  Version 0.16.0 reads this answer as `disabled`. Versions up to 0.15.0 have no
  sync question, so a downgrade to one of them uploads the history again.
- Whenever sync stops, for a purge or by hand, the staged plaintext assets are
  deleted.
- The app asks the sync question again. A yes starts like a first sync, which
  ignores the purge it answers. A no leaves sync off until the switch is turned
  on.

Each device decides for itself. A device on an older version still recreates the
zone and uploads its own history, which does not turn sync on anywhere else.


## Intelligence tiers

1. **Tier 0 — deterministic and universal.** `RuleClassifier`, data detectors,
   local formatters (Dev Actions), secret detection and masking, and PII
   redaction. Runs on every supported device with zero network.
2. **Tier 1 — Apple on-device models.** Structured annotations, titles,
   embeddings, OCR, semantic retrieval for board suggestions and grounded
   "ask your clipboard" Q&A, plus Smart Paste rewrites/translation when the
   on-device models are available. Translation prefers Apple's Translation
   framework when the language pair is already installed and falls back to the
   on-device model for every other pair, or when the framework fails for a
   reason other than cancellation; a cancelled request never falls back. Both
   routes receive the same secret-redacted text. Sensitive clips are filtered
   out first, and failures never block capture or paste-back. Main history
   search remains FTS.
3. **Tier 2 — opt-in external or private-cloud actions.** Used only for explicit
   transformations where the user approves the outbound content.

Model seams live in `GanchoAI`; UI and storage should not depend on any concrete
AI provider. Every product embedding goes through `SharedSentenceEmbedder`: one
`NLContextualEmbedding` per process, serialized, whose model unloads after three
idle minutes. Building the embedding loads its tokenizer and weights, which
costs several times one embedding.

## Extension-safe storage

Share extensions, widgets, keyboard extensions, App Intents, and future desktop
extensions must not each invent their own persistence path. They should use a
shared app-group container with a narrow write/read API, short transactions, and
clear conflict behavior. SQLite WAL mode and extension memory limits are design
constraints, not afterthoughts.

## Portability strategy

Non-Apple clients are a future business decision, but the code should not make
them impossible:

- define a versioned content envelope before syncing rich content,
- keep privacy policy and retention rules in shared engine modules,
- keep platform capture adapters replaceable,
- expose a CLI/MCP surface that exercises the same store and sync contracts,
- prove export/import early, and
- document a capability matrix before committing to Android, Windows, or Linux.

For now, non-Apple work stops at analysis: capability matrix, portable envelope,
and stack options. A read/search/paste companion or native capture adapter only
becomes a planned workstream after an explicit product decision.

## Build and quality gates

- `project.yml` is the source of truth for the generated Xcode project.
- `make format`, `make lint`, and `make test` are required before commits.
- `make build` must pass for macOS; `make build-ios` must pass when shared or
  iOS code changes.
- Swift Testing is the unit-test framework. XCTest is reserved for UI tests.
- `make test-snapshots` captures real app surfaces (`make capture-snapshots`,
  `DesignV4SnapshotUITests`, skipped unless `GANCHO_SNAPSHOTS=1`) and compares them with
  swift-snapshot-testing in the standalone `Tests/DesignSnapshots` package,
  whose baselines live in its `__Snapshots__`. Windows are rendered by the app
  itself (`-ui-test-snapshot-dir`, DEBUG only, `cacheDisplay`), never captured
  as a screen region, so a covering window can never end up in an image; the
  render omits material vibrancy. Baselines are recorded on a Retina Mac, so
  neither step runs on the hosted runner; `make record-snapshots` re-records
  them after an intended change.
- Public symbols in engine-room targets require documentation comments that
  explain constraints and rationale.
- User-facing strings go through a String Catalog with English and Spanish from
  the first real UI string.

### Native UI fixture readiness

Synthetic ephemeral captures return their ingestion tasks so test-launch windows
wait for all requested fixtures, including the final history refresh. This does
not serialize the production pasteboard monitor or change its capture policy.
The readiness regression asserts all three sample rows as soon as the panel's
search field is present, without waiting separately for each row.

Visual Library tests opt into `-place-library-for-ui-test` with a disposable
store. It places the window on the primary display because XCTest window
screenshots can fail on displays with negative coordinates. Normal window
placement is unchanged; this fixture does not certify multi-monitor behavior.
Keep failed result bundles, and use a separate DerivedData directory if a stale
compiled module prevents a run from reaching its tests. Never suppress an
assertion or disable screenshots to turn a failed capture into a pass.

## Decisions

1. **Minimum macOS 15.0 on Apple Silicon / iOS 26.** The Foundation Models tier,
   `TranslationSession(installedSource:target:)`, and Liquid Glass require
   `#available(macOS 26.0, iOS 26.0, *)`; `NSPasteboard.accessBehavior` requires
   macOS 15.4+; and `SCScreenshotManager.captureImage(in:)` requires macOS 15.2+
   (earlier 15.0–15.1 captures via `SCShareableContent`).
   `IntelligenceCapability` distinguishes `.requiresMacOS26` from
   `.modelUnavailable`. SDK-27 APIs are adopted only behind `#available`; beta
   SDKs are not installed on work machines.
2. **XcodeGen project.** `Gancho.xcodeproj` is generated; edit `project.yml` and
   run `make project`.
3. **Swift 6 strict concurrency.** App modules default to `@MainActor`; shared
   engine-room targets are nonisolated + `Sendable` unless a type has a real
   isolation requirement.
4. **GRDB + FTS5 + CKSyncEngine.** Explicit local storage and explicit sync beat
   hidden persistence magic for this product.
5. **Native Apple UI first.** Liquid Glass, keyboard access, accessibility, and
   platform idioms are not polish; they are part of the product surface.
6. **No backend by default.** A future backend must be a sync implementation,
   not a prerequisite for the product to function.
7. **Swift on Apple platforms (decided 2026-11-05).** A review of every app's
   stack measured SwiftUI against Electron, Go and Rust UI stacks on Apple
   Silicon; none used less memory. Gancho stays Swift, and non-Apple clients
   follow the portability strategy above. The measurements are in the
   maintainer's private research report, not in this repository.

## Performance signposts and SLOs

The interactive-latency budgets, and the content-free `OSSignposter` intervals
that measure them (see `Apps/Gancho*/Signposts.swift`; the API takes no strings
or values, enforced by `SignpostHygieneTests`):

| Interval (signpost) | Budget (warm p95) | Where it begins → ends |
| --- | ---: | --- |
| `panel-to-first-frame` | < 100 ms | `PanelController.show()` → the first of `PanelView.onAppear` (when a parked hosting view rejoins the panel) and the `.ganchoPanelDidShow` handler |
| `query-to-results` | < 75 ms | search field change → results applied |
| `launch-to-store-ready` | — (cold) | `AppModel.init` start → durable store ready |
| `paste-dispatch` | < 100 ms | paste action → `⌘V` event posted (target-app time excluded) |
| `capture-to-insert` | < 250 ms | ingest accepted → durable insert, both platforms (sync enqueue excluded) |

Baselines are collected from real warm runs, not asserted in CI (device- and
thermal-dependent). `make bench-ui` measures `panel-to-first-frame` and
`paste-dispatch` on the real app through `XCTOSSignpostMetric` (paste goes to
a discarding sink, so no ⌘V reaches another app). `-measure-panel` prints the
panel first-frame wall-clock so a manual run collects samples; the opt-in `GANCHO_PERF=1` harness holds the
scale budgets (FTS, semantic retrieval, board paging). Instruments/energy
traces (30-min idle CPU, repeated-round RSS) are reference-Mac evidence.

Meaning-search race tests suspend source responses explicitly and await the
captured request task through completion before checking stale-delivery
invariants. The task handle is read-only inside the core module and remains
outside its public API; fixed scheduler-yield counts do not stand in for
completed cancellation.

Snippet edits (draft saves and direct `updateSnippet` writes share one helper)
mark changed shared title/body fields for upload in the same transaction as the
edit. Unchanged and keyword-only saves remain local and never clear an
already-pending upload or advance the shared conflict timestamp. This prevents
a local no-op or keyword edit from masking a newer remote title/body edit. Recovery
creates a fresh identity rather than resurrecting a deleted row.

### Native UI evidence privacy

Scope manual attachments to Gancho elements or windows, not the desktop. This
limits capture bounds but does not guarantee privacy: translucent surfaces can
show another application's content through their background. Collect visual
acceptance evidence only on a dedicated runner with a synthetic desktop, not an
owner's active desktop. Keep automatic failure evidence on that isolated runner.
Do not close other apps or change system settings to make local evidence safe.
If unsafe local media is discovered, retain content-free outcomes and logs,
remove only the generated media-bearing artifacts, and regenerate evidence on
an isolated runner. Do not publish the unsafe media or call a skipped capture a
successful visual check.

The manual `ui-tests.yml` workflow defaults to the complete macOS and iPhone suites.
The iPad suite runs only with the `ipad-full` scope: its drag test has failed
intermittently on a simulator, so it stays out of full runs until it proves
stable on the hosted runner. The explicit `interaction-stress` scope runs
the fixed native interaction suites ten times on a clean hosted Mac. The
`ios-interaction-stress` scope repeats the
safe and protected context-menu tests ten times on an iPhone simulator. Each
commit and scope has a separate concurrency group, so runs on two commits of a
branch can be compared. Each scope skips the other platform only for that
supplemental run; a successful full-platform run on the same SHA is still
required. Neither stress run retries failed tests until they pass.

The full suites (`full`, `ios-full`, `ipad-full`) retry a failed test once. A
test that passes only on its retry keeps the run green, but the evidence
collector names it in the run summary and emits a warning.

The manual `ui-test-focus.yml` workflow runs named classes or methods on one
platform, up to 50 times, and fails unless each one has a passing result. Use it
to verify a fix in minutes; it does not replace the full-platform run:

```bash
gh workflow run ui-test-focus.yml --ref <branch> -f platform=macos \
  -f tests="BoardNameUITests PanelUITests/testPanelShortcutRestoresAndRegistersOnLaunch" \
  -f iterations=1
```

The macOS stress job has a 90-minute execution allocation: its 19 tests took
298 seconds in a full-suite sample, so ten rounds plus building do not fit the
ordinary 45-minute job. Full suites and the smaller iOS stress job retain their
45-minute allocation. Test assertions, interaction timeouts, performance budgets
and raw evidence collection are unchanged.

The `feature-stress` UI scope repeats `LibrarySnippetDraftUITests`,
`VisualLibraryUITests`, `ReuseSuggestionUITests`, `TranslationCapabilityUITests`,
`SelectedContextUITests` and `TextRecipeUITests` ten times on macOS, plus the
iOS translation and inline-title editing suites. Its macOS job has the same
90-minute allocation as interaction stress; full platform validation remains
required on the same head. Selectors are fixed, invalid scopes fail closed, and
all individual outcomes remain in the result bundle.

Native text entry is sent character by character and its full field value is
asserted before Save, so incomplete input cannot masquerade as a persistence
regression. The saved-title assertion and its deadline remain unchanged.

Recipe UI coverage also executes a visibly changing transform, checks both previews,
explicitly copies through the isolated test sink, and reopens the original clip to
verify that neither its text nor the clip count changed. Pure delivery tests verify
the writer callback and clipboard/privacy race vetoes separately.

The installed-translation UI journey activates the identified native destination
menu item directly, rather than combining hover with a global Return event. It
keeps the foreground guard and the same result deadline. Disposable-store engines
verify capability routing and presentation without system language assets; their
results are not evidence of real-provider translation quality or latency.


The floating history panel owns its frame and content resize limits in AppKit.
Its `NSHostingView.sizingOptions` is empty: inferred minimum, ideal and maximum
SwiftUI constraints would duplicate that authority and remeasure the full panel
on result-state changes. Hosted phase traces and targeted samples identified
these layout passes delaying main-thread translation delivery after the engine
had already completed. The explicit sizing boundary preserves normal SwiftUI
layout within the supplied frame, saved presets and text scaling; it changes no
engine routing or result timeout. Native translation tests assert that the
panel's frame stays unchanged across delivery, while display-preference tests
cover resizing and relaunch persistence. See Apple's
[`NSHostingView.sizingOptions` documentation](https://developer.apple.com/documentation/swiftui/nshostingview/sizingoptions).

SwiftUI keeps evaluating a hosting view in an ordered-out window, so every
capture, title or embedding write re-rendered the hidden panel. While the panel
is hidden, a store change takes its hosting view out of the window, and the view
rejoins after 60 quiet seconds, catching up in one update. It always rejoins
before the panel orders in. The view and its state survive. Each rejoin runs
`onAppear` and restarts the panel's `.task` work. Reattaching costs a full
update: in `make bench-ui`, opening a parked panel took about 99 ms against
about 45 ms for an attached one, so a burst of copies parks the panel and an
idle panel stays attached.

### Exact cosine ranking

The stored-vector search and in-memory reference index share a package-private
bounded top-K selector. It retains at most K candidates and uses O(log K)
replacement rather than sorting the full corpus. Equal scores fall back to
insertion order in the index and to clip ID in storage. The in-memory index
rejects zero, non-finite, and overflowing norms before mutation; a rejected
insert cannot contaminate subsequent queries. The standalone index benchmark
exercises ranking mechanics, not end-to-end model quality or UI latency.
Storage retrieval has its own scale harness.

