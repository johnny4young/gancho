# Gancho release announcements

Ready-to-paste announcement texts for every published Gancho release, newest
first. One entry per release: a short post for X/Bluesky with its character
count stated as X counts it (each link is 23), and for feature releases a Hacker News and a Reddit text. Every
text leads with the concrete thing that shipped and names the limits the
audience would find in five minutes anyway. Copy from here when posting; this
file is a working record, not the changelog.

Gancho: a local-first, encrypted clipboard history and snippet library for
Mac (iPhone and iPad apps in the repository, not distributed yet). Free and
FSL-1.1-MIT source-available; Pro is a perpetual direct purchase via Polar with
1 year of included updates. Site: https://gancho.app.

## v0.16.0 — 2026-12-29

Zero analytics (TelemetryDeck removed completely), opt-in iCloud sync, board-preserving v2 backups with restore protection, in-place archived-history merge & undo, and credential URL detection across logs and commands.

![The Gancho panel in graphite showing the explicit iCloud sync opt-in prompt over synthetic clipboard history](https://gancho.app/assets/v0.16.0-release.png) (local asset — attach when publishing)

### X / Bluesky — 249 characters

Gancho 0.16.0 (macOS 15+, Apple Silicon): zero analytics (TelemetryDeck removed), opt-in iCloud sync, board-preserving v2 backups with expiry protection, archived-history merge & undo, and credential URL detection everywhere. https://gancho.app

### Hacker News

**Title:** `Show HN: Gancho 0.16 – local-first Mac clipboard manager, now zero-analytics with opt-in iCloud sync and archived-history merge`

**Text:**

Gancho is a local-first, SQLCipher-encrypted clipboard history and snippet library for macOS (Apple Silicon, macOS 15.0+): no intermediary sync server, optional sync through your own private iCloud database, source-available under FSL-1.1-MIT.

0.16 tightens every boundary where clipboard data lives, restores, or leaves the device:

- **Zero analytics:** Removed the TelemetryDeck SDK and optional diagnostics completely. First launch cleans up the old preference, first-use dates, unused purchase counters, and any identifier or unsent events left on disk by earlier versions. The local private activity receipt, content-free recent issues, and manual support bundles stay local.
- **iCloud sync waits for your yes:** Activating Pro no longer starts uploading local history automatically. Gancho asks once in a modal prompt, and a switch in Settings › Privacy (Privacy Center on iOS) turns sync on or off at any time while keeping existing local and iCloud history intact.
- **Merge an archived history or undo a restore (macOS Privacy Center):** If Gancho ever had to set aside an older encrypted store, **Merge clips** brings its clips, boards, pins, snippets, saved filters, and recipes into the live store without relaunching—asking first if older clips would expire—and **Undo last restore** switches back cleanly. Superseded copies wait 30 days of observed use before cleanup and stay intact if anything couldn't be merged.
- **Board-preserving v2 backups & restore protection:** `.ganchoarchive` backups now include boards and board membership, ask before restoring clips past the retention window or their own expiry date, and preserve newer iCloud edits, pins, boards, cleared snippet keywords, and pending deletions.
- **Credential URLs caught anywhere + launch & licensing hardening:** Password-bearing URLs (including `#`-prefixed passwords and 4+ char database URIs) are now caught inside YAML, JSON, assignments, and shell commands (`docker run -e`, `git clone`). Also fixed a macOS launch font deadlock, tightened Polar 404 handling so non-Polar responses never revoke Pro or leak seats, and updated Sparkle to 2.11.1.

Limits, honestly: Apple Silicon only (Intel Macs stay on 0.10.2). Model-backed AI and Liquid Glass require macOS 26. Backups include clips and boards, not text recipes yet. Physical-device acceptance (two-Mac sync matrix, VoiceOver walkthrough, macOS 15 physical/VM checks) stays tracked against the published bytes; iOS/iPadOS apps are in the repo and not yet on the App Store.

### Reddit (r/macapps)

**Title:** `Gancho 0.16.0 — local-first, encrypted Mac clipboard manager (zero analytics, opt-in iCloud sync, board-preserving backups, archived-history merge & undo)`

**Text:**

Gancho 0.16.0 is out for Apple Silicon Macs on **macOS 15.0 (Sequoia) and later**:

- **Zero analytics:** TelemetryDeck and optional diagnostics are completely removed, and first launch cleans up any leftover preference or SDK files from earlier versions.
- **Opt-in iCloud sync:** Activating Pro no longer starts uploading automatically—Gancho asks once, and you can toggle sync any time in Settings › Privacy (Privacy Center on iOS).
- **Merge archived history & undo restore (macOS Privacy Center):** Merge set-aside histories (clips, boards, pins, snippets, filters, recipes) into your live history without relaunching, or undo a restore cleanly.
- **Board-preserving v2 backups & restore protection:** Backups now carry boards and ask before restoring clips older than your history limit so you can file them in a **Restored** board, pin them, or keep history forever.
- **Credential URLs caught everywhere + stability fixes:** Detects logins inside URLs in YAML, JSON, env assignments, and CLI commands; fixes a macOS launch freeze, hardens Polar license 404 handling, unifies dialog buttons, and updates Sparkle to `2.11.1`.

Local history and manual OCR stay free forever. Direct Pro via Polar is a perpetual license + 1 year of included updates ($19.99 Early Adopter through March 15, 2027, $25 regular; renewing after 12 months is optional). Signed, notarized DMG and Homebrew cask (`brew tap johnny4young/tap && brew install --cask gancho`). Source-available under FSL-1.1-MIT.

### Platform notes

> Do not publish before tagging and publishing `v0.16.0` on GitHub Releases.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.16.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15+, Apple Silicon)

## v0.15.0 — 2026-12-24

Cursor-anchored Quick Paste mini-list, Open in browser (⇧⌘O) and Reveal in Finder (⇧⌘R), offline domain markers, lossless JSON formatting with Sort JSON keys, Literal text snippets, fuller Maccy imports, and Universal Clipboard secret hardening.

![Gancho panel in graphite showing a link row with its offline domain monogram, the link preview, and the Information block](https://gancho.app/assets/v0.15.0-release.png) (local asset — attach when publishing)

### X / Bluesky — 266 characters

Gancho 0.15.0 (macOS 15+, Apple Silicon): cursor Quick Paste mini-list, Open in browser/Finder (⇧⌘O/⇧⌘R), offline URL monograms, lossless JSON + Sort keys, Literal text snippets, fuller Maccy imports, and stricter Universal Clipboard privacy. https://gancho.app

### Hacker News

**Title:** `Show HN: Gancho 0.15 – local-first Mac clipboard manager with cursor Quick Paste, lossless JSON, and strict paste-back privacy`

**Text:**

Gancho is a local-first, SQLCipher-encrypted clipboard history and snippet library for macOS (Apple Silicon, macOS 15.0+): no intermediary sync server, optional sync through your own private iCloud database, source-available under FSL-1.1-MIT.

0.15 focuses on daily recall speed and tightening the boundary between your Mac's clipboard and Universal Clipboard:

- **Cursor-anchored Quick Paste mini-list:** Optional global shortcut opens a compact 9-item popover right at the cursor in pure recency order (honoring the new Move pasted item to top preference without floating pins); `1`–`9` pastes, `⌥1`–`⌥9` pastes as plain text, with live Private Mode / secret masking.
- **Zero-network convenience:** `⇧⌘O` opens `http`/`https` clips in your browser, `⇧⌘R` reveals local file paths in Finder without ever executing files, and standard URL rows get 1-letter domain monograms computed 100% locally with zero favicon fetches.
- **Lossless JSON formatting + Sort JSON keys:** Pretty-print and Minify now edit only insignificant whitespace (and drop trailing commas) instead of round-tripping through `JSONSerialization`, keeping original key order, duplicate keys, and exact numeric literals (`1.0`, `19.99`, large integers), bounded to 1 MiB across Mac, iOS, and Shortcuts.
- **Code snippets keep their braces & richer Maccy imports:** A per-snippet Literal text switch (auto-enabled for code clips and `gancho save --language`) pastes verbatim, template mode adds `\{`/`\}` escapes, and Maccy imports now keep pins, custom titles, and original copy dates.
- **Universal Clipboard & unflagged-secret boundaries:** Paste-backs stay off Universal Clipboard (while ordinary clips still paste into iPhone Mirroring), unflagged secrets and secret parts of merged clips write concealed on both copy and paste with 60 s / quit auto-clear (and are not pasted into iPhone Mirroring), and `gancho copy --local-only` keeps ordinary CLI copies on one Mac.

Limits, honestly: Apple Silicon only (Intel Macs stay on 0.10.2). Model-backed AI and Liquid Glass require macOS 26. Physical-device acceptance (two-Mac sync matrix, VoiceOver walkthrough, macOS 15 physical/VM checks) remains tracked against the published bytes; iOS/iPadOS apps are in the repo and not yet on the App Store.

### Reddit (r/macapps)

**Title:** `Gancho 0.15.0 — local-first, encrypted Mac clipboard manager (cursor Quick Paste, Open/Reveal actions, lossless JSON, literal code snippets, Universal Clipboard privacy)`

**Text:**

Gancho 0.15.0 is out for Apple Silicon Macs on **macOS 15.0 (Sequoia) and later**:

- **Cursor-anchored Quick Paste mini-list:** Optional global shortcut pops a compact 9-clip list right at your mouse cursor with instant `1`–`9` / `⌥1`–`⌥9` pasting.
- **Open in browser (`⇧⌘O`) & Reveal in Finder (`⇧⌘R`):** Act on URLs and local file paths directly from the panel or Detached Peek without ever executing files.
- **Readable panel & typography:** 100% offline domain monograms for URL rows, Move pasted item to top, Geist/System/Monospace content fonts, 4 text sizes with `⌘+`/`⌘-`/`⌘0` zoom, fresh-open reset, and progressive `Esc`.
- **Lossless JSON + Sort JSON keys:** Pretty-print and Minify preserve key order, duplicate keys, and exact numbers; Sort JSON keys is now an explicit action.
- **Literal text snippets & fuller Maccy imports:** Code snippets keep their `{braces}` automatically, and Maccy imports keep pins, custom titles, and copy dates.
- **Stricter pasteboard privacy:** Paste-backs stay off Universal Clipboard (ordinary clips still paste into iPhone Mirroring); secrets, flagged or not, stay on this Mac and clear after 60 s or on quit. Plus `gancho copy --local-only` and Sparkle `2.11.0`.

Local history and manual OCR stay free forever. Direct Pro via Polar is a perpetual license + 1 year of included updates ($19.99 Early Adopter through March 15, 2027, $25 regular; renewing after 12 months is optional). Signed, notarized DMG and Homebrew cask (`brew tap johnny4young/tap && brew install --cask gancho`). Source-available under FSL-1.1-MIT.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.15.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15+, Apple Silicon)

## v0.14.0 — 2026-12-19

macOS 15.0 (Sequoia) support restored on Apple Silicon, compact high-density list mode (⌘D), detachable floating peek windows (⌘O), chained ⌘K developer actions, GitHub-flavored Markdown tables on Mac and iOS, and keyed-hash "Not a secret" overrides.

![Gancho panel in graphite showing compact high-density rows, a rendered GitHub-flavored Markdown table preview, and the detach floating peek control](https://gancho.app/assets/v0.14.0-release.png) (local asset — attach when publishing)

### X / Bluesky — 274 characters

Gancho 0.14.0 (macOS 15+, Apple Silicon): Sequoia support restored, compact list mode (⌘D), detachable floating peek windows (⌘O), chained ⌘K dev transforms, Markdown table previews, and keyed-hash "Not a secret" overrides. Free locally, FSL-1.1-MIT. https://gancho.app

### Hacker News

**Title:** `Show HN: Gancho 0.14 – local-first Mac clipboard manager, back on macOS 15 Sequoia`

**Text:**

Gancho is a local-first, SQLCipher-encrypted clipboard history and snippet library for macOS: no intermediary sync server, optional sync through your own private iCloud database, source-available under FSL-1.1-MIT.

0.14 brings Gancho back to **macOS 15.0 (Sequoia)** on Apple Silicon while adding the highest-leverage panel workflows from daily use:

- **macOS 15.0 (Sequoia) support restored:** Apple Silicon Macs on macOS 15.0+ can now install Gancho directly. Model-backed AI (`FoundationModels`), `TranslationSession`, and Liquid Glass stay behind `#available(macOS 26.0, *)`, and screen-region OCR falls back cleanly to `SCShareableContent` on 15.0–15.1.
- **Compact high-density list mode (`⌘D`):** Single-line rows fit 25–30 recent clips on screen at once without losing keyboard navigation, search highlights, redaction, or VoiceOver labels.
- **Detachable floating peek windows (`⌘O`):** Pop any non-sensitive clip or active transform pipeline into a persistent floating window with an Always-on-top toggle, per-clip deduplication, live store sync, and automatic Private Mode / screen-share masking.
- **Chained developer actions in `⌘K`:** Picking a transform appends to the current pipeline (up to 8 steps, 1 MiB cap) instead of replacing it — e.g., Base64 decode → Pretty-print JSON — suggesting next steps for the output kind while keeping the last valid output if a step fails.
- **GitHub-flavored Markdown tables (Mac + iOS):** Aligned, horizontally scrollable table previews with a Preview / Raw toggle that keeps raw copy, paste, and inline editing exact.
- **Refined secret detection & "Not a secret" overrides:** Stops false positives on sudoers/shell scripts, URLs, file paths, emails, container refs, and timestamps. Flagged clips can be demoted to normal with "Not a secret" (storing only per-device keyed HMAC-SHA256 hashes, never plaintext) or reverted with "Mark as secret", plus per-category toggles and matched-rule labels.

Limits, honestly: Apple Silicon only (Intel Macs stay on 0.10.2). Model-backed AI and Liquid Glass require macOS 26. Physical-device acceptance (two-Mac sync matrix, VoiceOver walkthrough, macOS 15 physical/VM checks) stays tracked against the published bytes; iOS/iPadOS apps are in the repo and not yet on the App Store.

### Reddit (r/macapps)

**Title:** `Gancho 0.14.0 — local-first, encrypted Mac clipboard manager (macOS 15 Sequoia support, compact list, detachable peek windows, chained ⌘K actions, Markdown tables)`

**Text:**

Gancho 0.14.0 is out for Apple Silicon Macs on **macOS 15.0 (Sequoia) and later**:

- **Back on macOS 15 Sequoia:** Apple Silicon Macs on 15.0+ get the full local-first encrypted clipboard, OCR, recipes, snippets, CLI/MCP, and iCloud sync (model-backed AI and Liquid Glass remain gated on macOS 26+).
- **Compact list mode (`⌘D`):** Switch to single-line rows from the toolbar or Settings › General to scan 25–30 clips at once.
- **Detachable floating peek windows (`⌘O`):** Keep any clip or transform pipeline floating on screen with Always on top, live updates, and Private Mode masking.
- **Chained ⌘K transforms:** Run Base64 decode → Pretty-print JSON (up to 8 steps) right in the peek without leaving your keyboard.
- **Markdown table previews (Mac + iOS):** Aligned GFM tables with horizontal scroll and a Raw / Preview toggle.
- **Smarter secret detection + Light Mode polish:** Fewer false positives on shell scripts and URLs, one-click "Not a secret" / "Mark as secret" overrides backed by local HMAC hashes, per-category toggles, and crisper Light Mode & Increased Contrast legibility across Settings and editors.

Local history and manual OCR stay free forever. Direct Pro via Polar is a perpetual license + 1 year of included updates ($19.99 Early Adopter through March 15, 2027, $25 regular; renewing after 12 months is optional). Signed, notarized DMG and Homebrew cask (`brew tap johnny4young/tap && brew install --cask gancho`). Source-available under FSL-1.1-MIT.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.14.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15+, Apple Silicon)

## v0.13.0 — 2026-12-16

Direct-download Pro via Polar (perpetual license + 1 year of updates), verified local CLI key broker, archived history recovery and cleanup on Mac and iOS, one-step MCP client setup, and deep privacy and capture hardening.

![The Gancho panel in its graphite look, with rows that show each clip and a link preview that lists what each key pastes](https://gancho.app/assets/v0.13.0-release.png) (local asset — attach when publishing)

### X / Bluesky — 270 characters

Gancho 0.13.0 (macOS 26, Apple Silicon): direct Pro via Polar ($19.99 Early Adopter, perpetual + 1 yr updates), archived history recovery/cleanup on Mac & iOS, signature-verified CLI key broker, one-step MCP connect, and stricter secret handling. https://gancho.app

### Hacker News

**Title:** `Show HN: Gancho 0.13 – encrypted Mac clipboard manager with verified CLI key broker and one-step MCP`

**Text:**

Gancho is a local-first clipboard history and snippet library for macOS: SQLCipher-encrypted on device, no intermediary sync server, optional sync through your own private iCloud database.

0.13 focuses on durability, security boundaries, and direct distribution:

- **Signature-verified local CLI key broker:** The bundled `gancho` CLI and `gancho mcp` server now fetch the SQLCipher key from the running Mac app over a peer-verified local Unix socket (`LOCAL_PEERCRED` + `LOCAL_PEERTOKEN` + code signature validation) instead of reading the Keychain directly, failing closed when Gancho isn't running.
- **One-step MCP setup:** `gancho connect` (and Settings › Integrations) writes the scoped, expiring client grant and client config atomically, with live store-change signals back to the app.
- **Archived history recovery & cleanup:** Privacy Center on Mac can restore preserved encrypted stores on relaunch, cancel a scheduled restore, or undo an interrupted one; both Mac and iOS Privacy Centers can permanently delete unopenable archived copies.
- **Stricter secret & capture boundaries:** Pasted secrets, explicit OCR secret copies, and decoded recipe secrets write concealed (`ConcealedType`, `.currentHostOnly`, 60 s auto-clear); snippet placeholders, recipes, and paste-back check veto markers across all pasteboard items before reading; per-type size caps fall back from oversized rich text to plain text and transcode multi-resolution Retina TIFFs to GPS-free PNGs; and CloudKit content hashes and device names now travel encrypted.
- **Polar direct licensing & FSL-1.1-MIT:** Direct-download Pro moved to Polar with a perpetual license + 1 year of included updates ($19.99 Early Adopter through March 15, 2027; renewing after 12 months is optional and Pro + iCloud sync keep working without it).

Limits, honestly: requires Apple Silicon and macOS 26 (older Macs stay on 0.10.2). The signed two-Mac sync matrix, VoiceOver walkthrough, and real iPhone/iPad acceptance remain pending on the published bytes; iOS/iPadOS apps are in the repo but not yet on the App Store.

### Reddit (r/macapps)

**Title:** `Gancho 0.13.0 — local-first, encrypted Mac clipboard manager (Polar Pro, archived history recovery, verified CLI/MCP, privacy hardening)`

**Text:**

Gancho 0.13.0 is out for Apple Silicon Macs on macOS 26:

- **Direct Pro via Polar:** perpetual Pro license + 1 year of included updates ($19.99 Early Adopter through March 15, 2027, $25 regular; renewing after 12 months is optional, Pro and iCloud sync keep working). Local history and manual OCR stay free forever.
- **Archived history recovery & cleanup:** restore, cancel, undo, or delete unopenable archived encrypted stores from Privacy Center (Mac + iOS).
- **Verified CLI key broker & one-step MCP connect:** `gancho` / `gancho mcp` authenticate with the running app over a code-signature-verified local socket, and `gancho connect` wires up Claude Desktop / Cursor / Claude Code / Windsurf in one step.
- **Capture & privacy hardening:** concealed writes + 60 s auto-clear for pasted, OCR, and decoded recipe secrets; detect-before-read veto checks across all pasteboard items; per-type size caps + Retina TIFF-to-PNG transcoding without GPS; encrypted CloudKit hashes and device names.

Available as a signed, notarized DMG and Homebrew cask (`brew tap johnny4young/tap && brew install --cask gancho`). Source-available under FSL-1.1-MIT. iOS/iPadOS distribution is still in preparation.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.13.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 26, Apple Silicon)

## v0.12.0 — 2026-11-21

A full redesign around one rule — a single lime accent marks what Return does — plus every clip action on ⌘K and a Mac app that spends a fraction of the work on each copy.

![The Gancho panel in its graphite look, with rows that show each clip and a link preview that lists what each key pastes](https://gancho.app/assets/v0.12.0-release.png) (local asset — attach when publishing)

### X / Bluesky — 252 characters

Gancho 0.12.0 (macOS 26, Apple Silicon): a full redesign in graphite where one lime accent marks only what Return does, every clip action on ⌘K, and each copy down from ~295 to 46 ms of CPU in indicative measurements. Free, MIT. https://gancho.app

### Hacker News

**Title:** `Show HN: Gancho 0.12 – a Mac clipboard manager redesigned around one accent color`

**Text:**

Gancho is a local-first clipboard history and snippet library for macOS: SQLCipher-encrypted on the Mac, no servers of ours, optional sync through your own private iCloud database. 0.12 is a redesign, and the rule behind it is small: the interface is neutral graphite, and lime appears only on what Return does — the selected row's key and the preview's main verb. Blue, indigo and orange are gone; red is left for errors, Delete, access denied and a secret's last minute.

Most of the work went into making each surface say what it will do. Rows show the clip itself (a link's site, a color's swatch, code in its typeface, a secret's mask inside a ring that counts down). A link's preview names its scheme, host, path, query and fragment, decodes each parameter and lists what Return, ⌥Return and the Markdown link paste. ⌘K opens one action panel for everything a clip can do. An empty history shows the three keys of the loop, and a search that finds nothing offers what the other modes found, one ↓ away. The footer only lists keys that work right now.

The part I didn't expect: each copy was doing a lot of hidden work. Titles, search and board suggestions each loaded their own language model, and the hidden panel redrew on every copy. Sharing one model and stopping the redraws took a copy from about 295 to 46 ms of processor time and memory after a burst from about 121 to 64 MB (Debug builds, 20 copies on a busy Mac, so indicative). At rest a Release build went from about 7 to 1.3 ms of processor time per second.

Limits, honestly: the signed two-Mac sync matrix, VoiceOver, screen-OCR permission checks and real iPhone and iPad acceptance are still pending on the released bytes. The Compact panel size opens at 492 pt, not 480. The iPhone app shares the new look in the repo but has no distribution path yet. Requirements are unchanged from 0.11: Apple Silicon and macOS 26.

MIT licensed. The DMG and the Homebrew cask ship the same notarized bytes.

### Reddit (r/macapps, r/opensource)

**Title:** `Gancho 0.12.0 — open-source Mac clipboard manager, redesigned around one accent color (local-first, encrypted)`

**Text:**

Gancho 0.12 is a redesign of the whole app:

- Neutral graphite, with lime only on what Return does
- Rows that show the clip itself: a link's site, a color's swatch, a secret's countdown ring
- ⌘K for every action a clip has: verbs, transforms, recipes, Smart paste
- A link preview that lists what each key will paste
- Empty and no-match states that teach the next key
- Each copy down from ~295 to 46 ms of CPU (indicative)

Free and MIT; Pro is a one-time purchase for higher limits, on-device intelligence and encrypted iCloud sync. Needs Apple Silicon and macOS 26. Two-Mac sync and VoiceOver acceptance on the released build are still pending.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.12.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 26, Apple Silicon)

## v0.11.1 — 2026-11-07

Windows you open from the menu bar or a notice come up in front of the app you're using, with the keyboard, and Gancho does less work while it waits.

### X / Bluesky — 259 characters

Gancho 0.11.1 (macOS 26, Apple Silicon): Settings, the Library, Pro and the other windows you open from the menu bar now come up in front of the app you're using, with the keyboard, and Gancho wakes up less often while idle. Free, MIT. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.11.1
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 26, Apple Silicon)

## v0.11.0 — 2026-11-03

A rebuilt panel with paste runs, one Transform list and a visible record whenever a local AI client reads your clips. It is also the first release that needs an Apple Silicon Mac with macOS 26.

![The Gancho panel with search modes, board and kind chips, and a link peek above its action dock](https://gancho.app/assets/v0.11.0-release.png)

### X / Bluesky — 278 characters

Gancho 0.11.0 (macOS): rebuilt panel and peek, paste runs that show "3 of 5", one Transform list, snippets that fill themselves, and a HUD that names any local AI client reading your clips. Now needs Apple Silicon and macOS 26; older Macs stay on 0.10.2. https://gancho.app

### Hacker News

**Title:** `Show HN: Gancho 0.11 – local-first Mac clipboard manager that shows when an AI agent reads it`

**Text:**

Gancho is a clipboard history and snippet library for macOS. History is SQLCipher-encrypted on the Mac, there are no servers of ours, and sync is optional through your own private iCloud database. 0.11 rebuilds the panel, the peek, the Library and Settings, and I raised the floor to do it: Apple Silicon and macOS 26 only. Intel and macOS 15 Macs stay on 0.10.2, and neither Sparkle nor the Homebrew cask offers them this update.

The change I care about most is agent visibility. When a local AI client reads your clips through `gancho mcp`, the menu-bar icon shows a dot and a HUD names the client, what it read and what it was allowed, with a Revoke button. If software you connected is reading your clipboard, that should be something you can see while it happens. "Prepare context for AI…" can also share an image's recognized text, or a reviewed copy of its pixels with the metadata removed.

The rest is about reuse. A paste run checks what already went in, reads "3 of 5", and Skip, Back and Reset move through it, with a small strip that stays visible when the panel is closed. ⌘T holds one list of actions, text transforms, recipes and on-device Smart paste, with a step pipeline that shows the text before and what will paste after. Snippets get `{clipboard}`, `{date}` and `{cursor}` placeholders. Optional shortcuts stay off by default: Up next, Merge double copies, actions after copying, and the Notch shelf.

Two behavior changes to know about. Secrets stop syncing: passwords and keys stay on the device that copied them, and secrets uploaded by earlier versions are deleted from iCloud. Migrations can't be undone, so back up first.

Limits, honestly: the signed two-Mac sync matrix, VoiceOver, screen-OCR permission checks and real iPhone and iPad acceptance are still pending on the released bytes. A clip made with Merge double copies is plain text and loses its formatting. Backups don't include boards or recipes yet. The iPhone and iPad apps are rebuilt in the repo but have no distribution path.

MIT licensed. The DMG and the Homebrew cask ship the same notarized bytes.

### Reddit (r/macapps, r/opensource)

**Title:** `Gancho 0.11.0 — open-source Mac clipboard manager with paste runs and a visible record of AI reads (local-first, encrypted)`

**Text:**

Gancho keeps your clipboard history encrypted on your Mac and never sends what you copy anywhere. 0.11.0 rebuilds the app and adds:

- Search modes (Exact, Fuzzy, Regex, Meaning) with `app:`, `type:`, `board:`, `device:` and `before:` filters you can save.
- Paste runs that read "3 of 5", with Skip, Back and Reset and a strip that stays visible with the panel closed.
- One Transform list on ⌘T, with the text before and what will paste after.
- Snippet placeholders: `{clipboard}`, `{date}` and `{cursor}`.
- A HUD that names a local AI client when it reads your clips through `gancho mcp`, with Revoke.
- Optional shortcuts, off by default: Up next, Merge double copies, actions after copying, Notch shelf.
- Private Mode with a timer, and previews hidden while you share your screen.

Limits: Apple Silicon and macOS 26 only, and older Macs stay on 0.10.2. Secrets no longer sync. Cross-device sync is still unverified on a two-Mac matrix. Free and MIT; Pro is a one-time purchase.

### Platform notes

> Requires Apple Silicon and macOS 26. Intel and macOS 15 Macs stay on 0.10.2. The iPhone and iPad apps aren't distributed by the DMG or the cask.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.11.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 26+, Apple Silicon)

## v0.10.2 — 2026-10-16

Clips whose stored image or file was left under an earlier encryption key are repaired, restored from iCloud, or counted and removable in the Privacy Center.

### X / Bluesky — 251 characters

Gancho 0.10.2 (macOS): images and files left encrypted under an earlier key are repaired when you copy them again or restored from iCloud; the Privacy Center counts the rest and can remove them from this device only. Free, MIT. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.10.2
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.10.1 — 2026-10-16

One clip whose saved data can't be read on a Mac no longer stops every iCloud upload behind it.

### X / Bluesky — 236 characters

Gancho 0.10.1 (macOS): one clip whose saved data can't be read no longer stops every iCloud upload with a repeating sync error. That clip is skipped and counted in Recent issues; everything else syncs. Free, MIT. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.10.1
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.10.0 — 2026-10-16

Reviewed ways to reuse what you copied: text recipes you preview before copying, off-by-default meaning suggestions, and a one-hour, read-only handoff of exactly the clips you pick to an AI tool.

![The Gancho panel, solid by default, with a link peek and developer actions collapsed](https://gancho.app/assets/v0.10.0-release.png)

### X / Bluesky — 259 characters

Gancho 0.10.0 (macOS): text recipes you preview before copying, off-by-default meaning suggestions, and one-hour read-only AI access to only the clips you pick. Panel opens solid on your newest clip. Recipes stay on the Mac. Free, MIT. https://gancho.app

### Hacker News

**Title:** `Show HN: Gancho 0.10 – local-first Mac clipboard manager, now with reviewed text recipes`

**Text:**

Gancho is a clipboard history and snippet library for macOS. History is SQLCipher-encrypted on the Mac, there are no servers of ours, and sync is optional through your own private iCloud database. 0.10.0 is about reusing what you copied without giving up that boundary.

The rule behind every new feature is that nothing runs on your clipboard without you seeing the result first. Text recipes chain up to eight deterministic steps (clean OCR text, dedupe lines, redact personal data) and show the output before anything reaches the pasteboard. Three presets ship; recipes are encrypted on the Mac, never synced, and deleted presets can be restored.

Selected context for AI tools works the same way. You pick clips, review them as bounded Markdown, and either copy that or grant an MCP client read-only access to exactly those clips for one hour. If a clip changes after you reviewed it, the grant stops serving it instead of handing over the new text.

Meaning suggestions are off by default. Turn on "By meaning" and a separate "Related by meaning" section appears under the normal results, which stay exactly as they were. The semantic index is on-device and built only with Pro; on Free the panel says the clips are not indexed instead of pretending. On macOS 26, Translate now uses Apple's on-device Translation framework for language pairs you already installed, even without Apple Intelligence.

The panel also changed: solid by default (the glass is one setting away), every open starts on the newest clip with search focused, and developer actions sit behind More actions. The open Library now follows edits made in the panel. An app-wide review tightened privacy and sync: expired clips disappear everywhere at once, metadata-only MCP access can no longer search clip bodies, deletions made while sync was off stay deleted, and the CLI refuses to save or copy secrets unless asked.

Limits, honestly: macOS 15.4+ and macOS only; the iPhone/iPad apps are in the repo with no distribution path yet. Recipes are not synced and not included in backups yet. The signed two-Mac sync matrix, real Sequoia and VoiceOver checks are still pending on the released bytes.

MIT licensed. The DMG and the Homebrew cask ship the same notarized bytes.

### Reddit (r/macapps, r/opensource)

**Title:** `Gancho 0.10.0 — open-source Mac clipboard manager adds text recipes and reviewed AI context (local-first, encrypted)`

**Text:**

Gancho keeps your clipboard history encrypted on your Mac and never sends what you copy anywhere. 0.10.0 adds ways to reuse clips, each one reviewed before it does anything:

- Text recipes: up to eight deterministic steps (clean OCR text, dedupe lines, redact personal data), previewed before copying. Encrypted on the Mac, never synced.
- By meaning (off by default): a separate section of related clips under your search; normal results are unchanged. Needs the Pro on-device index.
- Selected context for AI: reviewed, bounded Markdown, or read-only MCP access to exactly those clips for one hour.
- Translation with languages already installed on macOS 26, no Apple Intelligence required.
- The panel opens solid on your newest clip; developer actions sit behind More actions.
- Privacy and sync hardening across the app, including a CLI that refuses to save or copy secrets unless asked.

Limits: macOS 15.4+ only, recipes aren't in backups yet, and cross-device sync is still unverified on a two-Mac matrix. Free and MIT; Pro is a one-time purchase.

### Platform notes

> macOS only. Meaning suggestions need the Pro semantic index; installed-pair translation needs macOS 26. The two-Mac sync matrix, real Sequoia and VoiceOver checks have not been run on the released bytes.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.10.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.9.1 — 2026-09-29

The panel's Text size preference now actually scales the panel; in 0.9.0 Small, Standard and Large looked the same.

### X / Bluesky — 232 characters

Gancho 0.9.1 (macOS): Settings › Panel › Text size now really scales the panel (in 0.9.0 it changed nothing), and two sync failures that used to pass silently now leave a content-free note in Recent problems. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.9.1
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.9.0 — 2026-09-28

The Mac history panel was redesigned: one toolbar, rows that show what each clip is, a peek with a hero card and an action dock, and nothing new that reads, stores or sends anything.

![The redesigned Gancho panel: one toolbar, kind-coloured rows and a link peek with an action dock](https://gancho.app/assets/v0.9.0-release.png)

### X / Bluesky — 279 characters

Gancho 0.9.0 (macOS): the clipboard panel redesigned. One toolbar, rows that show what each clip is, a peek with a hero card and an action dock, ⌘G gallery, optional ambient colour. Links are parsed on the Mac, never fetched. Free, MIT, encrypted history. https://gancho.app

### Hacker News

**Title:** `Show HN: Gancho 0.9 – open-source, local-first clipboard manager for Mac, panel redesigned`

**Text:**

Gancho is a clipboard history and snippet library for macOS (with iPhone/iPad apps that are not distributed yet). Everything stays on the machine: SQLCipher-encrypted history, no servers of ours, optional sync through the user's own private iCloud database. 0.9.0 is the first release since the panel was rebuilt, so this is mostly about the part you look at all day.

The design constraint that shaped it: the panel must never make a network request because of what you copied. So a copied link gets a hero card with its host and full URL parsed locally, no favicon, no metadata fetch. The row tile shows the host's initial instead. Same for images: the peek shows Live-Text regions from on-device OCR, nothing leaves the Mac.

What changed: three stacked toolbar rows became one (boards, type filters as glyph chips, source-app filter, saved filters). Rows carry identity in the tile: the real colour swatch, the image thumbnail, syntax-tinted code. The peek closes with an action dock (Paste, Paste plain, Copy text from image, Pin, Board) with keys, and Return still pastes. Motion sits behind one Reduce Motion policy, so every animation is instant when the OS says so. Two optional layouts are remembered: ⌘G shows the history as a grid of cards, and an ambient colour lays a faint field of the selected clip's colour under the list, never while Reduce Transparency or Increase Contrast is on.

Also in this release: the Library's snippet editor no longer loses the body you typed when a sync finishes or you click another snippet (it auto-saves on leaving, plus ⌘S), and the peek hides its hero and derived content in Private Mode.

Limits, honestly: the DMG is macOS 15.4+ and macOS only; the iOS apps exist in the repo but have no distribution path yet. Liquid Glass needs macOS 26; on 15.4 the panel uses an opaque fallback that I have not exercised on a Sequoia Mac for this redesign. Sync requires Pro and the signed two-Mac matrix is still pending, so treat sync as unverified. The screenshots on the site are captured by the app's own UI tests with synthetic clips, so no real clipboard content can appear in them; that is also why the footer in them says "Paused".

MIT licensed. Source, changelog and the release note are on GitHub; the DMG and the Homebrew cask ship the same notarized bytes.

### Reddit (r/macapps, r/opensource)

**Title:** `Gancho 0.9.0 — open-source clipboard manager for Mac, panel redesigned (local-first, encrypted, no network from your clipboard)`

**Text:**

Gancho keeps your clipboard history encrypted on your Mac and never sends what you copy anywhere. 0.9.0 redesigns the panel:

- One toolbar instead of three: boards, type filters, source app, saved filters.
- Rows show what each clip is: a link's host initial, the real colour swatch, the image thumbnail, code as code.
- The peek opens with a hero card (link host and URL parsed locally, never fetched; image with Live-Text regions; colour band; text) and closes with an action dock: Paste, Paste plain, Copy text from image, Pin, Board.
- ⌘G shows the history as a grid of cards; an optional ambient colour tints the panel with the selected clip's colour. Both remembered, both off by default.
- Everything respects Reduce Motion.
- Snippet drafts in the Library survive refreshes and save when you move on.

Limits: macOS 15.4+ only (iOS apps not distributed yet), Liquid Glass needs macOS 26, and cross-device sync is still unverified on a two-Mac matrix. Free and MIT; Pro is a one-time purchase for higher limits, on-device AI and iCloud sync.

### Platform notes

> macOS only. The iPhone and iPad apps are in the repository but have no App Store or TestFlight distribution yet. The macOS 15.4 fallback without Liquid Glass and the two-Mac sync matrix have not been exercised on the released bytes.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.9.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.8.4 — 2026-09-25

Every path that hands a clip to another app now treats JWTs, card numbers and secrets as protected, even when a clip lost its sensitivity flag.

### X / Bluesky — 279 characters

Gancho 0.8.4 (macOS): protected clips stay protected on every way out. Drag-out, the menu bar, the iOS keyboard, sharing and exports re-check a clip before handing it over; shares and iCloud changes only advance once saved; the panel keeps your selection. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.8.4
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.8.3 — 2026-09-20

Free local OCR from saved images or a screen region, read in place in the panel, and the first direct-download Pro purchase that ships without any signing key in the app.

![Text recognized from an image beside the panel preview](https://gancho.app/assets/screen-ocr-peek.png)

### X / Bluesky — 271 characters

Gancho 0.8.3 (macOS): copy text out of images or a screen region with free, local OCR, read in place in the panel. Pro on the direct download ships with no signing key in the app: Lemon Squeezy is the authority, 30 days offline grace. macOS 15.4+. https://gancho.app

### Hacker News

**Title:** `Gancho 0.8.3 – free on-device OCR for your clipboard, and a Pro licence with no signing key in the app`

**Text:**

Two things in this release of Gancho, an open-source, encrypted clipboard manager for Mac.

First, OCR. Copy text from any saved image, or select a screen region with a shortcut, and the recognized text shows beside the image in the panel's peek, one selectable region per line. It runs on Vision, locally, and saves nothing unless you ask: the recognized text is a transient review, not a new clip, and a recognized secret is never copied automatically. Automatic searchable-image indexing stays a Pro feature; the manual path is free.

Second, the licence. The direct-download build could not sell Pro before, because issuing an entitlement meant carrying a private signing key in the app, which anyone can extract. 0.8.3 makes Lemon Squeezy the entitlement authority instead: the app records the activation it issued, re-confirms it about weekly, tolerates 30 days offline, and can release a Mac's seat from Settings. A merely-valid key from someone else's Lemon Squeezy store used to pass the public License API; activation now requires the answer to name the live Gancho store and product.

Also: saved encrypted search filters, combining several text clips with a chosen separator before copying, visual Library cards, and the floor moved to macOS 15.4 (the on-device model tier still needs macOS 26). Large histories got cheaper: semantic search measured about 2× faster on a 100,000-clip test history, and applying a 400-record sync page about 2× faster.

Limits: cross-device sync acceptance on the signed build and real Sequoia testing were still pending at release, and the release note says so.

### Reddit (r/macapps, r/opensource)

**Title:** `Gancho 0.8.3 — free local OCR from images and screen regions in an open-source clipboard manager`

**Text:**

- Copy text from a saved image or a screen region; recognized locally with Vision, reviewed in the panel, saved only if you ask.
- Combine several text clips with a separator before copying; save encrypted search filters; visual Library cards.
- Pro on the direct download: buy through Lemon Squeezy, paste the key, 30 days offline grace, move the licence between Macs. No signing key ships in the app.
- Floor is now macOS 15.4; on-device AI features need macOS 26.
- ~2× faster semantic search at 100k clips.

Free and MIT. Cross-device sync was still unverified on real hardware at release.

### Platform notes

> macOS 15.4+. On-device model features (titles, Smart Paste rewrites, Translate, Ask) need macOS 26. iOS apps not distributed.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.8.3
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.8.2 — 2026-07-25

A filter that finds nothing no longer looks like an empty history, and the strings the automated check could not see are translated.

### X / Bluesky — 264 characters

Gancho 0.8.2 (macOS): a filter with no matches now says so and keeps Clear filters reachable (VoiceOver included) instead of showing the first-run message; missed Spanish strings are done; encrypted storage and input dependencies refreshed. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.8.2
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.8.1 — 2026-07-22

A lifetime Pro purchase stays unlocked through StoreKit's transient entitlement gaps, and CloudKit recovery decisions became deterministic.

### X / Bluesky — 230 characters

Gancho 0.8.1 (macOS): a lifetime Pro purchase no longer relocks when StoreKit briefly omits it from current entitlements; sync recovery and pending-work planning moved into deterministic, tested components. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.8.1
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.8.0 — 2026-07-20

Import a Maccy archive or CSV with a preview before anything is written, and give local AI clients least-privilege access to your clipboard.

![Gancho 0.8.0 on macOS](https://gancho.app/assets/v0.8.0-release.png)

### X / Bluesky — 278 characters

Gancho 0.8.0 (macOS): import your Maccy or CSV history with a dry-run preview (protected rows rejected, deduped in one transaction, exact totals). MCP clients now need an expiring, revocable grant with a board/time scope. The panel resizes and remembers. https://gancho.app

### Hacker News

**Title:** `Gancho 0.8 – switch clipboard managers with a preview, and least-privilege MCP access to your clipboard`

**Text:**

Gancho is an open-source, encrypted clipboard manager for Mac with a local MCP server so AI clients on your machine can search your clipboard. 0.8 is about two trust boundaries.

Switching from another manager: the Mac app accepts Maccy archives and CSV, previews what would be imported without writing, rejects protected or malformed rows, deduplicates in one transaction, supports cancellation and reports exact imported and skipped totals. Raycast is deliberately not a source: it does not document a portable export format, and I am not going to inspect its private data.

MCP: every client process now needs an expiring, revocable grant with an explicit board/time context and a read-only or read-write policy. Authorization is re-read on every call, filters fail closed, sensitive clips are excluded, and the access ledger stores metadata only.

Also: the Privacy Center shows content-free per-app capture and reuse totals from a bounded on-device receipt (13 rolling months, never synced), and the panel resizes from its edges, remembers its geometry and scales text.

This is also the first release built as a Developer ID, notarized DMG with a production CloudKit profile and a signed Sparkle feed. Limits: a fresh public install stays Free and its Pro-only sync transport is disabled until secure activation exists (that came in 0.8.3).

### Reddit (r/macapps)

**Title:** `Gancho 0.8.0 — import your Maccy history with a preview; local AI clients get scoped, revocable clipboard access`

**Text:**

- Import Maccy archives or CSV with a dry run first; protected rows are rejected, duplicates merged, totals reported.
- MCP clients need an expiring, revocable grant scoped to boards and time, read-only or read-write.
- Privacy Center shows per-app capture and reuse totals, content-free, never synced.
- The panel resizes from its edges and remembers.
- First notarized DMG with auto-update.

Open source (MIT), encrypted locally, no servers. Sync stays off on a fresh public install in this version.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.8.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.7.0 — 2026-07-16

Select several clips at once on the Mac and act on all of them, and find snippets from Spotlight without ever indexing a secret.

![Gancho 0.7.0 on macOS](https://gancho.app/assets/v0.7.0-release.png)

### X / Bluesky — 277 characters

Gancho 0.7.0 (macOS): shift/⌘-click to select several clips, then stack, file or delete them with one Undo; drag a file selection to Finder. Snippets and pins in Spotlight with secrets redacted first. Boards load in pages; search p95 under 30 ms at 10k. https://gancho.app

### Hacker News

**Title:** `Gancho 0.7 – multi-select for your clipboard history, and Spotlight indexing that cannot leak a secret`

**Text:**

Gancho 0.7 (open-source, encrypted clipboard manager for Mac) adds multi-selection to the history panel: Shift for a range, Command for a non-contiguous set, then one action bar to add the selection to the paste stack, file it into a board or delete it with a shared Undo. When every selected item is a file reference, dragging any row sends the de-duplicated file set to Finder.

The part I spent the most care on is Spotlight. Snippets and pinned clips are now searchable system-wide on Mac, iPhone and iPad. Only the curated Library is donated: raw history, secret and masked-credential clips and expiring clips never reach the index, and even inside an ordinary snippet, key- and card-shaped text is replaced with `[redacted]` before donation. A toggle removes everything at once; if that removal fails, a content-free entry lands in Recent issues instead of failing silently.

Same rule for the on-device model: text passes a deterministic structural redaction before it reaches any prompt, so a summary can no longer echo an API key hidden in an otherwise normal clip. The prompts live in a versioned catalog with an opt-in evaluation suite that fails if a change weakens this.

Numbers: boards now load in pages, so a board with thousands of clips opens like a small one; measuring semantic retrieval at 10k and 100k vectors showed the final sort dominating, and a bounded selection dropped the 10k search's 95th percentile to under 30 ms.

### Reddit (r/macapps)

**Title:** `Gancho 0.7.0 — multi-select and batch actions in the clipboard panel, snippets in Spotlight`

**Text:**

- Shift/⌘-click selection with one action bar: stack, board, delete, one Undo.
- Drag a selection of files straight to Finder.
- Snippets and pins in Spotlight; secrets never indexed, key-shaped text redacted first.
- Boards load in pages; semantic search faster at scale.
- The menu-bar icon always comes back if the helper dies.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.7.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.6.0 — 2026-07-14

Filter by the app a clip came from, edit titles and text, preview anything with ⌘Y, transform text on every device, and drag clips straight out of the panel.

### X / Bluesky — 277 characters

Gancho 0.6.0 (macOS + iOS): filter history by source app, edit clip titles and text, ⌘Y full read-only preview, offline text transforms (Title Case, sort lines, URL encode, SHA-256), boards with colour and emoji, drag clips out of the panel, ⌘B to file. https://gancho.app

### Hacker News

**Title:** `Gancho 0.6 – source-app filter, editable clips and offline text transforms in an open-source clipboard manager`

**Text:**

0.6 is the release where Gancho's history became something you shape rather than just search. On Mac, iPhone and iPad you can filter by the app a clip came from (a content-free filter that composes with text, kind, board and date), edit a clip's title and, for text-like clips, its content through an explicit Save/Cancel flow that only syncs after the durable local write succeeds.

A "Transform" menu applies pure, deterministic operations (Title Case, collapse spaces, sort and dedupe lines, URL encode/decode, SHA-256) and shows the result before you paste or copy; the original clip is never modified. ⌘Y opens a full read-only preview of text, code, colours, rich text, images or file references without writing temporary Quick Look files; sensitive and masked clips are refused before their payload is read.

Smaller things that add up: after a clip is reused a third time, Gancho offers once to save it as a snippet; boards get a colour and an emoji that follow them across devices; any row drags out of the panel; ⌘↑ recalls recent searches; results blend text relevance with your habits; ⌘B files the selected clip into a board without the mouse.

Under the hood the FTS index now accelerates short prefixes, and the 100k-clip performance gate measures cold startup and five warm rounds separately instead of one favourable query sequence.

### Reddit (r/macapps)

**Title:** `Gancho 0.6.0 — filter by source app, edit clips, transform text offline, drag clips out of the panel`

**Text:**

- Source-app filter on Mac, iPhone and iPad.
- Edit titles and text; changes sync only after the local write lands.
- Transform menu: Title Case, sort/dedupe lines, URL encode/decode, SHA-256, all offline.
- ⌘Y full preview; ⌘B file into a board; ⌘↑ recent searches.
- Boards with colour and emoji; drag clips out of the panel.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.6.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.5.0 — 2026-07-08

The free tier grew to one year and 10,000 items, the paste stack became visible, and the direct-download build finally saves history.

### X / Bluesky — 273 characters

Gancho 0.5.0 (macOS): the free history window grows from 30 days / 2,000 items to 1 year / 10,000. The paste stack is visible in the panel footer (⌥⌘Return to queue), clips about to expire show a countdown, and the notarized build now saves history. https://gancho.app

### Platform notes

> Before 0.5.0 the Developer ID build stored its encryption key in iCloud Keychain, which that build is not entitled to use, so history silently stayed in memory. 0.5.0 keys the store locally instead.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.5.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.4.1 — 2026-07-06

iCloud sync reacts to changes on other devices, and AI titles, OCR text and board membership travel with clips.

### X / Bluesky — 275 characters

Gancho 0.4.1 (macOS + iOS): a clip copied on one device shows up on the others without refreshing; AI titles, OCR text and board membership sync reliably; the type filter no longer stalls scrolling; content-free sync issues land in the Privacy Center. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.4.1
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.4.0 — 2026-07-06

Encrypted iCloud sync carries a clip's on-device enrichment with it, 18 offline Dev Actions, and a secret detector that knows eight more credential shapes.

### X / Bluesky — 277 characters

Gancho 0.4.0: encrypted iCloud sync (Pro) carries AI titles and OCR text across devices. 18 offline Dev Actions. The secret detector knows 8 more shapes (Slack webhooks, OpenAI keys, PGP blocks); exports skip sensitive clips and block formula injection. https://gancho.app

### Hacker News

**Title:** `Gancho 0.4 – clipboard exports that cannot run as spreadsheet formulas, and a detector for eight more credential shapes`

**Text:**

Two security changes in this release of Gancho (open-source, encrypted clipboard manager for Mac and iOS) that other clipboard tools might want to copy.

Exports: a CSV export of your clipboard history is a formula-injection vector. A clip that starts with `=`, `+`, `-` or `@` runs as a formula when the file is opened in Excel, Numbers or Sheets. 0.4.0 guards those cells. Backups and exports also leave detector-flagged sensitive clips out by default, because a plaintext export is permanent.

Detection: the secret detector now recognizes Slack webhooks, Google API keys, GCP service-account JSON, OpenAI keys, npm tokens, Azure connection strings, `Authorization: Bearer` headers and PGP private-key blocks. Detector-flagged clips refuse to be pinned, so a secret cannot be exempted from the short sensitive-items retention window by accident.

Features: encrypted iCloud sync (Pro) now carries the on-device enrichment a clip earned, so an AI title or OCR text produced on one device shows up on the others; 18 new offline, deterministic Dev Actions on text and code (slugify, epoch and ISO-8601 conversion, number bases and more); the CLI gained `boards`, `pin` and `unpin`; a manual language picker; an About screen.

### Reddit (r/macapps, r/privacy)

**Title:** `Gancho 0.4.0 — encrypted iCloud sync carries AI titles and OCR; exports guard against formula injection`

**Text:**

- Sync (Pro, end-to-end encrypted) now carries a clip's on-device titles and OCR text.
- 18 offline Dev Actions on text and code.
- Secret detector: 8 more credential shapes; flagged clips cannot be pinned.
- Exports skip sensitive clips by default and neutralize spreadsheet formulas.
- ⌘V pastes the selected clip; delete has a working Undo.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.4.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.3.2 — 2026-06-29

An Undo window for deleted clips on the Mac, a Pro screen on iPhone and iPad, and VoiceOver announcements for confirmations.

### X / Bluesky — 272 characters

Gancho 0.3.2: deleting a clip on the Mac now has an Undo window; iPhone and iPad get a Gancho Pro screen; VoiceOver announces confirmations; the sync indicator reads “Synced · N ago”; a licence that cannot reach the Keychain no longer looks active. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.3.2
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.3.1 — 2026-06-28

Gancho Pro became purchasable from the direct-download Mac app.

### X / Bluesky — 143 characters

Gancho 0.3.1 (macOS): Gancho Pro can now be purchased from the direct-download app's paywall. Local history stays free. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.3.1
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.3.0 — 2026-06-28

iPhone and iPad can back up and restore history, iPad gets hardware-keyboard shortcuts, and a content-free error log lands in the Privacy Center.

### X / Bluesky — 221 characters

Gancho 0.3.0: iPhone and iPad back up and restore your encrypted history from Settings; iPad hardware-keyboard shortcuts; a content-free “Recent issues” log in the Privacy Center on both platforms. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.3.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.2.0 — 2026-06-28

A more generous free tier, Shortcuts and Siri search, a taste of on-device AI for free users, and the release automation that every later version rides on.

### X / Bluesky — 265 characters

Gancho 0.2.0: free tier grows to 30 days / 2,000 items; the Search Clips intent takes a query for Shortcuts and Siri; the first 25 text clips get an on-device AI title for free; a ⌘/ shortcut cheat-sheet in the panel; tagged GitHub releases. https://gancho.app

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.2.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)

## v0.1.0 — 2026-06-27

The initial baseline: macOS capture, encrypted local storage, full-text search, retention, paste-back, pins, boards, snippets, and a local MCP/CLI, plus an iPhone/iPad companion.

### X / Bluesky — 279 characters

Gancho 0.1.0, first release: a privacy-first clipboard manager for Mac with encrypted local history, full-text search, retention, paste-back, pins, boards, snippets and a local MCP server + CLI. iPhone/iPad companion with share, keyboard and widgets. MIT. https://gancho.app

### Platform notes

> Pre-release baseline. The macOS ZIP of this version was unsigned; signed and notarized DMGs start with 0.8.0.

### Links

- Release: https://github.com/johnny4young/gancho/releases/tag/v0.1.0
- Site: https://gancho.app
- `brew tap johnny4young/tap && brew install --cask gancho`
- Direct download: signed, notarized DMG on the release page (macOS 15.4+)
