# Portable archive publication

`GanchoArchive.export` creates a version-2 `.ganchoarchive` directory containing
`clips.json`, `boards.json`, `memberships.json`, declared binary blobs, and a
checksummed `manifest.json` (`version: 2`, `clipCount`, `boardCount`,
`membershipCount`, and SHA-256 entries for each archive file). Clips, boards,
and clip-to-board memberships are read inside a single SQLite read transaction
so all three JSON files represent one consistent snapshot. Unnamed non-system
sync placeholder boards and memberships pointing to excluded clips or boards are
omitted from exports.

## Format compatibility

- **Version 2 (current):** writes and validates `clips.json`, `boards.json`,
  `memberships.json`, and `boardCount`/`membershipCount` in `manifest.json`.
  Restoring merges clips, reconciles boards (preserving Favorites and avoiding
  duplicate boards), and re-attaches board memberships in one transaction.
- **Version 1 (legacy):** remains readable indefinitely. Restoring a version-1
  archive requires `clips.json` only and rejects `boardCount`,
  `membershipCount`, `boards.json`, or `memberships.json`.
- **Future versions:** any manifest with `version > GanchoArchive.currentVersion`
  is rejected cleanly with `ArchiveError.unsupportedVersion`. Older v1 apps
  likewise reject version-2 archives with `unsupportedVersion(2)` instead of
  silently dropping boards.

## Restore rules

A restore is a merge. It never deletes a clip or a board.

- **Clips already here:** the archived pin and board memberships apply only when
  the archived clip has a newer `updatedAt`. Archives drop fractions of a second,
  so a tie keeps the local choice. A snippet keyword cleared here stays cleared.
- **Boards:** an archived board matches a local one by ID, then by unique name. When it
  matches none, the restore creates it and gives it back all its archived clips,
  including clips already here with newer local changes. A membership in a board
  that still exists follows the rule for clips above.
- **Deletions waiting for iCloud:** a restored clip or board whose ID has a local
  tombstone gets a new ID derived from the archived one. The tombstone stays, so
  the old iCloud record is still deleted, and a repeated restore finds the same
  row. Secrets keep their ID because they never sync.
- **Clips at risk:** `inspectRestore` counts clips that the history limit or their
  own expiry would delete, both archived clips and their copies already here. The
  protection chosen by the person applies to all of them.
- **iCloud copies:** a restored clip keeps its archived `updatedAt`, so a newer
  iCloud copy still brings its text, title and pin. The boards the restore gave the
  clip, and the pin when the person chose it as protection, are added to that copy
  and uploaded; the clip's other boards follow iCloud. The local column
  `clip_board.isRestored` tells them apart, and `clip.needsUpload` holds a mark
  above 1 (`UploadMark`) that survives edits and an iCloud account reset, and is cleared once iCloud has the
  result. After that, later changes from other devices win as usual. Changing the
  pin, taking the clip off a board, or a clip too large to sync also clears it.
- **Keep history forever:** offered only on the Mac, when sync is off and the plan
  would still show the clips. With sync on, an iPhone would still apply its own
  one-year limit and sync the deletions.
- **Known limit:** a deletion that iCloud already confirmed, but that this device
  has not fetched yet, has no local tombstone. The next fetch can still delete the
  restored row.

## Destination replacement policy

The API now defaults to `replacement: .failIfExists`. Existing source calls still
compile, and exports to fresh destinations behave as before. A call targeting an
existing archive now fails without changing it unless the caller explicitly
selects `.replaceExisting`. This is an intentional safety change from the former
implicit, per-file overwrite behavior.

Select `.replaceExisting` only after obtaining a replacement decision for a
user-owned destination, or for a temporary destination owned by the application.
It replaces the complete directory, including files not declared in its manifest;
it is not a merge into an arbitrary directory. Replacement is therefore limited to
a directory that is already a Gancho archive (its `manifest.json` decodes as a
supported Gancho manifest) or is empty apart from Finder's `.DS_Store`. Any other
existing folder — for example one named in a save panel by mistake, including one
that merely holds an unrelated `manifest.json` — is refused untouched with a
"file exists" error. The destination is checked before any export work starts,
and again at promotion time.

Current production call sites:

- macOS: `Apps/GanchoMac/GeneralSettingsTab.swift`, `backupHistory()`, passes
  `.replaceExisting` after `NSSavePanel` accepts the destination and its normal
  replacement decision
- iOS: `Apps/GanchoiOS/IOSAppModel.swift`, `makeBackupArchive()`, passes
  `.replaceExisting` for its fixed application-owned temporary archive, before
  the system file exporter presents the user's final Files destination. Anything
  left at that app-owned temporary path (an earlier export, or an interrupted
  in-place export from an older build) is removed first, so a failed export never
  leaves a stale plaintext archive there
- CLI: `Packages/GanchoKit/Sources/gancho/GanchoCLI.swift`, `runExport()`, produces
  plain JSON or CSV through `exportJSON`/`exportCSV`. It does not call
  `GanchoArchive.export` or produce a portable archive, so this directory
  replacement policy does not change its output behavior

## Ownership and failure behavior

The exporter builds the complete result in a private, uniquely named sibling
stage, writing each file in place because the whole stage is discarded on failure. It verifies the stored manifest and streams file checksum validation with
bounded memory. Cancellation is checked between export phases, per blob, while validating, and
before publication; the row stream inside GRDB's read is cancelled by GRDB itself. None of those operations modifies the selected destination.

Publication uses Darwin's exclusive rename for a fresh destination and atomic
`RENAME_SWAP` for explicitly replacing an existing directory on a filesystem that
supports it. Volumes without `renameatx_np` flag support (exFAT, FAT and some SMB
shares report `ENOTSUP` or `EINVAL`) can still receive a NEW archive: after
checking that nothing exists at the destination, the stage is moved with a plain
rename. Replacing an existing archive on such a volume fails while retaining the
previous archive; there is no remove-then-move fallback. A successful exchange leaves the
former archive at the owned stage path until best-effort cleanup completes. An
interruption can therefore leave a recoverable hidden stage.

Failure cleanup removes only the stage owned by that export. Neither application
call site deletes the selected destination on failure. Cleanup after a successful
exchange is best-effort, so an old-stage cleanup failure does not falsely report
that an already published backup failed.

## Qualification

The regression suite checks byte-for-byte preservation of an existing archive and
an unrelated sentinel, restoreability, cancellation, missing source blobs,
injected row/blob/manifest/promotion failures, explicit replacement refusal
(including a foreign folder holding an unrelated `manifest.json`),
successful complete replacement, and the real Darwin rename error path using
isolated fixture directories. No live backup or Keychain is used.

Native macOS/iOS compilation, test execution, Save Panel behavior, and target
filesystem support must still be qualified by CI or disposable native fixtures.
Source-directed POSIX models are supplementary evidence, not those native gates.
