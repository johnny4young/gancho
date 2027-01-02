# Gancho — Threat Model & Data-Flow Privacy Spec

Gancho keeps capture and recognition local, with optional sync to the user's
private iCloud database. Explicit exports, paste-back and authorized local-agent
access can deliver content outside Gancho; those recipients have their own
retention and network behavior. This document defines the app's boundaries,
not a guarantee about what an authorized destination does afterwards.

## Data flow (content vs metadata)

```mermaid
flowchart LR
    A[Pasteboard change] -->|changeCount + types\nMETADATA ONLY| B{Vetoes}
    B -->|concealed/transient marker\ndenylisted app · ignore-next| X[Dropped — reason logged,\nnever content]
    B --> C[Full read\nCONTENT, off-main]
    C --> D[Classify + sensitive scan\non-device, in-process]
    D --> E[(SQLite + disk blobs\nlocal, user's account)]
    E --> F[FTS index\nlocal]
    E -->|user-enabled; field/asset protections below| G[(User's iCloud\nprivate DB)]
    E --> H[Paste-back\nwrites pasteboard + self marker]
    E --> I[Export\nuser-initiated file]
    E -->|curated, opt-in| S[Local Spotlight index]
    E -->|explicit scoped grant| M[Local MCP client]
    E -.->|CONTENT NEVER| T[Crash logs /\nsupport bundles]
```

Primary storage and delivery locations are the pasteboard, the encrypted local
store (rows and content-addressed blobs), the sealed iOS share inbox, optional
private iCloud records, and user-chosen exports. Recognition/review also holds
transient content in process memory; sync asset staging uses lifecycle-bounded
files as described below. Opt-in Spotlight stores sanitized titles/previews of
eligible curated clips in the local system index, not raw history. A scoped MCP
grant permits eligible content to be read by the authorized local client;
Gancho cannot retract bytes already delivered to that client. Each read is
made visible as it happens: the CLI posts a name-only distributed
notification, the app reads the new content-free ledger rows and shows a
menu-bar dot and a HUD with Revoke, which stops the client's next call.

Protected outbound surfaces use the same intrinsic-kind rule as passive
presentation: flagged clips and JWT, credit-card and secret kinds remain
protected even when their `isSensitive` flag is false. iCloud sync, drag-out,
the keyboard, and iOS sharing all exclude that content; previously uploaded
masked-kind records are retracted via tombstone on migration or inbound apply.
Freshly captured bare JWTs receive a 30-minute default local expiry while
keeping `isSensitive = false` so local Decode JWT stays usable until expiry.
Copying one again renews it. A pin, a board or a snippet keeps it past that date,
and the 30 minutes restart when the last of those is removed. Until they pass, no
history limit removes or hides the token, so one let go after its history limit
stays up to 30 minutes longer than that limit allows. The upgrade gives the same
lifetime to bare JWTs already in history that nothing keeps.
Protected clips have no iCloud record, so deleting one is per device: a copy that
synced to another device before this rule stays there until it is deleted or
expires on that device.
The kind is set at capture or import: a token typed into an existing text clip,
or saved directly as a snippet, is not reclassified and syncs like other text.
Lazy payload reads recheck metadata, revision, expiry and cancellation before
delivery; the keyboard also filters before its result limit. iOS sharing loads
the full permitted content, not a cached text preview. Private Mode hides the
macOS menu-bar menu's previews as well as the panel's.

JSON, CSV and archive export apply this intrinsic rule when excluding sensitive
content. An explicit full export and the app's intentional copy/reveal paths
remain distinct user-controlled operations. Synthetic export, CoreTransferable
and asynchronous-delivery tests exercise these boundaries; they do not certify
every third-party destination or replace device/VoiceOver acceptance.

The inbox is the short-lived handoff from the share extension to the app. That
extension uses the inbox rather than opening the store; it seals captures with the
same content key (`StoreContentKey` → `SealedEnvelope`) and the app unseals it
on the next drain. Without that key the extension refuses to deposit rather
than writing plaintext. The keyboard, the widgets and the intents that
read history store most waiting captures before the app opens, as described under
Durable share handoff. Everything else —
ignore events, purge logs, and private activity totals — is counters and
timestamps by construction (the types carry no content field).

The private activity receipt's
`clip_app_stats` rows contain a validated, bounded bundle identifier, a UTC day,
and integer capture/reuse/skip/protection/expiry counters only. Rows remain on
that device, are pruned beyond a rolling 13 months, never sync or export, and
can be erased from the Privacy Center without deleting clips or changing
settings.

Up next's `paste_event` rows hold a clip id, a validated target bundle
identifier and a time. They exist only while the user has turned Up next on,
never for secrets or masked kinds, stay on that device for a rolling 30 days,
never sync or export, and are erased when Up next is turned off.

## Turning iCloud sync on

Pro makes sync available; it never starts it. `SyncEnablement` also requires
this device's own answer (`SyncOptIn`), and until it is a yes no sync engine
exists, so nothing can be queued for upload. The app asks once where sync could
run, and the switch stays in Settings › Privacy on the Mac and in the Privacy
Center on iOS. Turning it off stops the engine and keeps both the local history
and what is already in iCloud. A device that was syncing before the question
existed keeps syncing and is asked whether to continue. The answer is stored per
device: it does not sync and is not part of a settings export.

On macOS, fresh installs default to a 30-day global retention window (existing
installs keep their 1-year window or saved choice). iOS keeps the 1-year default
because it has no history-limit setting. If a fresh Mac still has that untouched
30-day default when iCloud sync is enabled, a backup or archived history is
restored, or clips are imported from another clipboard manager, the app promotes
its retention window to 1 year first so the first purge pass does not prune or
tombstone older history. Importing a settings file that carries the untouched
default keeps this device's own window. A window the user selected is not
promoted.

## Sync record: encrypted vs plain, field by field

`ClipRecordMapper` is the only code that knows the CloudKit record shape. The
rule it implements: anything that can carry clipboard content rides
`encryptedValues` (end-to-end encrypted in the user's private database);
metadata the sync machinery needs for ordering and conflict resolution stays
plain. CloudKit production schema types are one-way — a plain
field can never become encrypted in place, so moving a field across this line
would mean introducing a NEW field and migrating writers, never converting.

| Field | Placement | Why |
| --- | --- | --- |
| `contentText` | encrypted | The clip body itself. Text over 700 KB travels in `contentAsset`, because CloudKit rejects a record over 1 MB. |
| `title` | encrypted | Derived from content (user- or AI-written). |
| `preview` | encrypted | A prefix or masked form of the content. |
| `parts` | encrypted | A merged clip's separator and part lengths (no text), so Split works on every device. Lengths reveal the content's shape, so they ride encrypted. |
| `contentAsset` | `CKAsset` | Binary payloads and long text; CloudKit encrypts assets by default, like `encryptedValues`. Local staging is plaintext but lifecycle-bounded (see `ClipRecordMapper`). |
| `kind` | plain | Closed enum token; lets a device render list rows without decrypting. |
| `encryptedContentHash` | encrypted | Dedupe key (SHA-256 of canonical content + kind). Short content such as a PIN could be guessed from a plain hash, so it rides encrypted; devices dedupe after decrypting. Never cleared when the local value is empty, so a row an older version blanked cannot erase it. |
| `encryptedSourceDeviceName` | encrypted | Provenance: the OS-provided name of the device the copy came from, stamped at capture. iOS can supply a generic model name without the user-assigned-device-name entitlement; no extra entitlement or fallback identifier is requested. Feeds the `(contentHash, sourceDeviceName)` dedupe key and the iOS detail view. |
| `contentHash`, `sourceDeviceName` | plain, no longer written | Versions up to 0.12.0 wrote both in plain. A re-sent clip clears them; a clip already in iCloud keeps them until it is re-sent. Decoding prefers a plain value, because only an older version writes one. Older versions cannot read the encrypted fields and blank both values locally; after the update, sync refetches those clips. |
| `createdAt` / `updatedAt` / `lastUsedAt` / `expiresAt` | plain | Ordering and last-writer-wins conflict resolution. |
| `sourceAppBundleID` | plain | Provenance: which app the copy came from. A bounded identifier, not content. |
| `isPinned` | plain | Structural flag. |
| `isSensitive` | plain | Structural flag gating masking/expiry on the receiving device. Neither flagged sensitive clips nor masked-preview kinds (`.secret`, `.creditCard`, `.jwt`) upload; any legacy record arriving from an older client is rejected and retracted via tombstone. |
| `tags` | plain | Today carries only `lang:<id>` snippet-language tokens — a bounded vocabulary, not content. Free-form user tags WOULD be content; placement must be revisited before any user-facing tagging ships. |
| `boardIDs` | plain | Structural membership (UUIDs). Board *names* and emoji sync encrypted on the `Board` record. |
| `contentTypeIdentifier` | plain | UTI from a bounded vocabulary; needed to decode the asset. |

## No analytics

Gancho links no analytics SDK and records no usage events. Versions up to
v0.15.0 included the TelemetryDeck SDK for content-free diagnostics: on by
default through v0.5.0, off until explicit consent from v0.6.0.

At launch, `LegacyAnalyticsCleanup` deletes what those versions left on the
device: the saved choice, the first-use dates, the paywall, purchase and developer-action
counters, the SDK's own defaults suite, and any unsent Gancho signals in its cache
file. Outside a sandbox other apps share that file, so it is cleaned once and left
alone when it changes meanwhile. A file that does not parse is deleted whole once a
later launch finds the same bytes, since no SDK can load it; only their SHA-256 is kept
between launches. Events already delivered to the provider cannot be recalled by the app.

## Threat table

| Threat | Mitigation | Verified by |
| --- | --- | --- |
| Password-manager copies entering history | `org.nspasteboard` veto BEFORE any read + preloaded bundle denylist | unit tests (manager type shapes), opt-in real-pasteboard test |
| Secrets copied by accident | on-device detector → masked stored preview + 10-min expiry (never syncs); on macOS, externally copied unflagged masked items (detected secrets, card numbers, and bare JWTs) are also cleared from `NSPasteboard.general` after 60 s if the pasteboard `changeCount` has not advanced (on by default, configurable in Settings › Privacy; turning off the setting cancels the pending clear, and so does marking a detected secret as not a secret, an action that bare JWTs, and card numbers while secret detection is off, do not offer; quitting Gancho does not wipe another app's copy) | 28-pattern suite, `SyncLocalSecretsTests`, `ExternalSecretAutoClearTests`, `ExternalSecretAutoClearPolicyTests` |
| Bare JWTs copied for inspection | classifier masks preview + 30-min default expiry while keeping Decode JWT usable; a clip classified as a JWT never syncs to iCloud, and exports leave it out by default; on macOS, the same 60 s pasteboard auto-clear applies while the setting is enabled | `ClipItemFactoryTests`, `SyncLocalSecretsTests`, `RecopyPolicyTests`, `OutboundPrivacyTests`, `ExternalSecretAutoClearPolicyTests` |
| Screen sharing exposing the panel | private mode + share auto-pause (no `NSWindow.sharingType` — breaks DisplayPort, Maccy #1136) | unit tests on the pause path |
| The copy-time action HUD showing a copy on screen | off by default; never in Private Mode, while the screen is shared, or for a sensitive or masked clip; a one-time code is always shown masked; it shows only a color's value or a link's host | `CopyActionPolicyTests`, `CopyActionsUITests` |
| The notch shelf reading a drag the user didn't drop | hover decides from the drag's type list only; content is read once, at the drop, and re-checked against the capture veto; no global event monitor; refused in Private Mode, while the screen is shared or with a denylisted app in front, re-checked before every save or copy; secrets never filed on a board, recognized secrets never copied | `NotchShelfTests`, `NotchShelfUITests` |
| Content leaking into logs/crashes | NO logging APIs in engine modules; debug prints content-free | automated source sweep (`NoContentLoggingTests`) |
| Shortcuts, Siri or a widget reading or changing saved clips on a locked iPhone | every iOS intent that returns, copies, pins or answers from clips declares `authenticationPolicy = .requiresLocalDeviceAuthentication`; only saving the current clipboard, switching the widget's board and Clear Sensitive Clips (a panic button that deletes and shows nothing) run while locked. The clip list that Siri or Shortcuts can offer before an intent runs asks for the same from iOS 27.3; earlier versions have no such setting | `IOSIntentAuthenticationTests` |
| Extensions corrupting/duplicating the store | the share extension uses a sealed inbox; keyboard and App Intent entry points can open the shared encrypted store through `IntentStore`. Cross-process database coordination and app-side dedupe remain required. The inbox receipt commits in the clip's own transaction, so several processes storing one shared item keep one clip | inbox unit tests, `InboxLandingTests`, WAL cross-process test |
| Sync conflicts duplicating or resurrecting clips | hash+device dedupe key, last-writer-wins, tombstones | store tests; on-device verification checklist for the live path |
| External AI seeing clips | tier 0/1 are fully on-device; tier 2 (PCC/external) is per-action opt-in, off by default | architecture boundary (`ClipAnnotating`) |
| Exports grabbed by other software | exports are explicit user actions to user-chosen paths; no auto-export | settings/export code path |
| Lost/stolen device | content sits in the OS user account protected by FileVault/iOS data protection and SQLCipher 4 + sealed blobs; store directories enforce `0700` and database (`gancho.sqlite`, `-wal`, `-shm`), blob, thumbnail, and sync-state files enforce `0600` (tightened on open for prior installs). Writable SQLite connections enable `PRAGMA secure_delete = ON`, so the bytes of a deleted clip are overwritten instead of lingering in freelist pages. Its words leave the FTS5 search index later: deleting or editing a clip only marks them, and the app then merges the index in short transactions. That takes a second or two for most histories and longer as the index grows (about 20 s for a 138 MB index on a busy Mac). Until it finishes, the words of the deleted text can still be read from the index with the database key, although search no longer returns the clip. The pending work is recorded with the change itself: if the app closes midway, or an extension or the CLI made the change, the words stay until the app next runs, which continues the merge where it stopped. On iOS the merge runs only while the app is active or in a background purge, which waits up to 20 s for it. The first launch after an upgrade also clears what earlier versions left in the index. In both cases the main file keeps the old bytes until a checkpoint copies the scrubbed pages into it. The app runs that checkpoint when the merge ends, and the work stays recorded as pending until it has copied everything: if a reader holds it back, or iOS suspends the store before or during it, the words stay in the main file until the app next runs the scrub or another checkpoint gets there first. Older `-wal` frames can still hold them until the WAL is truncated or its frames are reused; no automatic `VACUUM` runs at launch, so freelist pages of plaintext stores from earlier versions are reclaimed over time. Sensitive items expire on their own. macOS purges every five minutes on a timer. iOS purges on leaving the app and again through an opportunistic background refresh, so a phone that is never opened again narrows to those windows rather than expiring on a schedule iOS does not offer — the background refresh is granted at the OS's discretion, not on request. Between purges, list, search, count, content and MCP reads already hide rows retention would purge | retention engine, expired-visibility, `StorageHygieneTests`, and `ClipIndexScrubTests` |
| Support bundles leaking content | support/diagnostics may include settings snapshot + counters ONLY (snapshot is content-free by schema); the in-app error log (`DiagnosticLog`, the Privacy Center "Recent issues" + "Copy for support") stores a category, a fixed operational message, and a timestamp only — never clip text, capped in memory, never persisted or uploaded | `SettingsSnapshotTests.contentFree`, `DiagnosticLogTests` |
| Private activity receipt grows or becomes a shadow history | `clip_app_stats` accepts bounded bundle IDs plus UTC days and integer counters only; atomic upserts prune beyond 13 months; Privacy Center exposes an independent clear action; the table never syncs or exports | `PrivateActivityReceiptTests` schema, retention, concurrency, and clear coverage |
| Direct-download license activation leaking the user's real Mac name | `/activate` sends only the license key and a random anonymous label (`"Gancho Mac · XXXX"` using 4 unambiguous characters) stored alongside the Keychain record; `/validate` and `/deactivate` send only the license key and `instance_id`; `Host.current().localizedName` is never sent for new activations (pre-existing instances keep their earlier portal label until deactivated and reactivated) | `LicensePurchaseHandlerTests`, host-name source sweep |

## Release checklist (blocks the release if any item fails)

1. `make test` green — includes the no-content-logging sweep, localization
   gate, and masking suites.
2. Grep release diff for new `print(`/`Logger`/`os_log` in engine modules —
   the sweep enforces this automatically.
3. No analytics SDK, module, or usage event was added. `PrivacyManifestTests`
   checks only the dependency files and privacy manifests.
4. PrivacyInfo.xcprivacy matches reality before App Store submission.
5. Complete the manual VoiceOver + 1Password smoke in
   `docs/ACCESSIBILITY.md` and attach the evidence to the release record.

## Public derivability

This file contains no internal planning references and is safe to publish
as-is (it is, deliberately, the long-form version of the website's privacy
page).

### Intentional capture authorization

An iOS paste gesture authorizes a read, not an exception to reserved marker
policy. Direct pasteboard reads inspect metadata across all items; system paste
providers inspect the union of provider and pasteboard types before loading any
object. A changed, newly protected or cancelled read is not persisted; in a
multi-item paste, unsupported items are skipped and one failed load does not
discard the readable ones.
Intent/control and keyboard capture reuse the app ingestion coordinator, including
configured local sensitive retention and actual durable duplicate identity. A
failed store open or insert never produces a Saved confirmation. Device-local
retention/intelligence settings are stored in the App Group, so the app and those
extensions read one copy; this is not cross-device preference synchronization.

### Durable share handoff

Reading an App Group inbox file no longer removes it. The host commits the clip
and a content-free local delivery receipt in one SQLite transaction, then
acknowledges the exact file bytes only after post-commit work. A replayed receipt
performs no second insert or recency bump; it can retry sync scheduling and
best-effort enrichment before acknowledgment. A deleted clip stays deleted.
Receipts are not linked by cascading deletion and never sync to CloudKit.

Drains serialize across asynchronous commits; each drain sweeps the whole inbox in
small batches, and a request that arrives mid-drain triggers another sweep.
Unreadable files and sealed files that cannot authenticate stay queued regardless
of age: a wrong key is not evidence of corruption. Confirmed malformed plaintext
and authenticated malformed JSON are discarded as poison. Receipts older than
90 days are pruned only when no delivery file remains in the inbox; an unreadable
directory blocks pruning. An in-memory fallback cannot acknowledge durable shares.

The keyboard (with Full Access), the widgets and the intents that read history
land waiting captures first: they commit the same clip and receipt and leave the
file in the inbox. The app's drain finds the receipt, never inserts again, applies
the share sheet's title, boards and pin, and then removes the file. The receipt is
the only coordination between processes: whichever commits first wins, and a
process killed midway leaves either the whole clip or nothing. Landing never
creates a key or a store.

Landing never stores an item that the app would mark sensitive or mask. It stays
sealed in the inbox until the app opens, which is when its short lifetime starts,
so it cannot expire before the person sees it. Files over 256 KB, which includes
most photos, and unreadable files also wait for the app. One process lands one
file at a time and stops after two seconds.

Clear Sensitive Clips is the exception: after deleting the stored clips it checks
every waiting file and removes the sensitive ones without ever storing them. It
commits a receipt first, which stops an app drain that had already read such a file
from bringing it back. It says so when a file could not be checked, or when the
same text is already saved as an ordinary clip: both are then left as they are. A receipt whose
clip was deleted or has expired counts as gone: the app removes the file and shows
nothing.
The receipt migration is additive; a behavior rollback must retain the registered
migration and receipts rather than erase delivery history.
