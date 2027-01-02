import Foundation
import GRDB

/// What the CloudKit adapter needs from the local store, expressed WITHOUT
/// importing CloudKit — so the boundary holds and the engine room stays
/// network-free. The adapter (in `GanchoSync`) is the only thing that turns
/// these into CKRecords.
///
/// Record identity = the clip's UUID string (one CKRecord per clip), so
/// remote upserts/deletions address rows by id, never by content hash.
/// One decoded remote clip change, ready to apply.
public struct RemoteClipChange: Sendable {
    public let item: ClipItem
    public let content: ClipContent?
    public let systemFields: Data
    public let boardIDs: Set<UUID>

    public init(item: ClipItem, content: ClipContent?, systemFields: Data, boardIDs: Set<UUID>) {
        self.item = item
        self.content = content
        self.systemFields = systemFields
        self.boardIDs = boardIDs
    }
}

/// One decoded remote board change.
public struct RemoteBoardChange: Sendable {
    public let board: Pinboard
    public let systemFields: Data

    public init(board: Pinboard, systemFields: Data) {
        self.board = board
        self.systemFields = systemFields
    }
}

/// What one page of remote changes did. Counts only — never content.
public struct RemoteApplySummary: Sendable, Equatable {
    /// Remote changes that won and were written.
    public var applied = 0
    /// Remote changes a newer local row, a pending local deletion or the
    /// local-only rule for secrets beat. Normal, not a failure.
    public var skippedAsStale = 0
    /// Changes whose write threw and was rolled back on its own.
    public var failed = 0

    public init(applied: Int = 0, skippedAsStale: Int = 0, failed: Int = 0) {
        self.applied = applied
        self.skippedAsStale = skippedAsStale
        self.failed = failed
    }
}

public protocol SyncLocalStore: Sendable {
    /// Clips that still need uploading: never synced (no system fields) or
    /// edited since last upload. Sensitive clips never sync.
    func pendingUploads() async throws -> [(item: ClipItem, content: ClipContent?)]
    /// How many clips still need uploading — a bare COUNT, so status
    /// refreshes never hydrate (and decrypt) content just to show a number.
    func pendingUploadCount() async throws -> Int
    /// The ids of clips still needing upload, oldest first — content-free,
    /// for callers that only register record ids with the engine.
    func pendingUploadIDs() async throws -> [UUID]
    /// One clip still needing upload, with its content — nil when the clip
    /// is gone or already synced. Lets the batch provider hydrate exactly
    /// the records a send batch references instead of the whole backlog.
    func pendingUpload(id: UUID) async throws -> (item: ClipItem, content: ClipContent?)?
    /// Record IDs of deletions waiting to propagate (tombstones).
    func pendingDeletionRecordIDs() async throws -> [String]

    /// Store the successful upload's system fields. Clear the dirty flag only
    /// when the current revision matches the sent revision; nil is an explicit
    /// unconditional acknowledgement for local setup/legacy callers.
    func markUploaded(id: UUID, systemFields: Data, uploadedAt: Date?) async throws
    /// Archived CKRecord system fields for a clip (nil = never synced).
    func systemFields(for id: UUID) async throws -> Data?
    /// Flags a locally-edited clip for re-upload.
    func markNeedsUpload(id: UUID) async throws
    /// Keeps a clip that is too large to sync on this device. Does nothing when
    /// the clip was edited after `editedAt`; a later edit makes it pending again.
    func markSyncSkipped(id: UUID, editedAt: Date) async throws

    /// Applies a remote change, last-writer-wins by `updatedAt`: a remote
    /// older than the local row is ignored (but its system fields are still
    /// stored so we don't fight it). Never flips `needsUpload`. Returns
    /// whether the remote won — when it did not, the caller must not apply
    /// any follow-up state from the record (e.g. board membership) either.
    @discardableResult
    func applyRemoteUpsert(
        _ item: ClipItem, content: ClipContent?, systemFields: Data
    ) async throws -> Bool
    /// Applies a whole fetched page in ONE transaction.
    ///
    /// The apply path used to open two transactions per record — the upsert,
    /// then the board membership that rides it — so a page of several hundred
    /// records paid several hundred WAL commits for one page of changes.
    ///
    /// Each change still gets its own savepoint inside that transaction, so a
    /// record that throws rolls back alone and the rest of the page still
    /// commits. That is deliberate rather than incidental: a page that failed as
    /// a unit would hold every change in it behind one record until the poll's
    /// bounded retries give up on that page. One bad record must not take the
    /// page down with it.
    func applyRemoteChanges(
        clips: [RemoteClipChange], boards: [RemoteBoardChange],
        clipDeletions: [String], boardDeletions: [String]
    ) async throws -> RemoteApplySummary

    /// Applies a remote deletion by record id.
    func applyRemoteDeletion(recordID: String) async throws
    /// Forgets a tombstone once its deletion has propagated.
    func clearTombstone(recordID: String) async throws

    /// Drops every clip's saved CloudKit identity and re-flags all rows for
    /// upload. Called when the server zone is reset/deleted or the iCloud
    /// account changes: the old record identities are gone, so the next sync
    /// must re-upload from scratch. Local clips are kept — only the sync
    /// linkage is forgotten.
    func forgetAllSyncFields() async throws

    /// The board ids a clip belongs to — read when building the clip's sync
    /// record so membership rides the clip (the boards extension implements it).
    func boardIDs(forClip clipID: UUID) async throws -> Set<UUID>
    /// Rebuilds a clip's board membership from a synced record, seeding a
    /// placeholder board for any id whose metadata hasn't synced yet. Ids of
    /// boards with a pending local deletion are dropped, and dropping one
    /// flags the clip for re-upload.
    func setBoardMembership(clipID: UUID, boardIDs: Set<UUID>) async throws

    /// Synced clips whose payload this store's key cannot open. Re-applying the
    /// server copy rewrites the blob under the current key.
    func unrecoverableSyncedClipIDs() async throws -> [UUID]
    /// Synced clips whose `contentHash` an older app version blanked, because it
    /// could not read the encrypted field. The server copy still has it.
    func syncedClipIDsMissingHash() async throws -> [UUID]
    /// Fills in a blanked hash and device name and leaves everything else alone.
    func restoreBlankedHash(id: UUID, contentHash: String, sourceDeviceName: String?) async throws

    // Board metadata sync — the board table's mirror of the clip methods above,
    // so a board's name/glyph propagate. Membership rides the clip record.
    func pendingBoardUploads() async throws -> [Pinboard]
    func markBoardNeedsUpload(id: UUID) async throws
    func markBoardUploaded(id: UUID, systemFields: Data, uploaded: Pinboard?) async throws
    func boardSystemFields(for id: UUID) async throws -> Data?
    func applyRemoteBoardUpsert(_ board: Pinboard, systemFields: Data) async throws
    func forgetAllBoardSyncFields() async throws

    // Board deletion sync — the board zone's tombstones, mirroring the clip
    // deletion methods so a deleted board disappears on the user's other devices.
    func pendingBoardDeletionRecordIDs() async throws -> [String]
    func applyRemoteBoardDeletion(recordID: String) async throws
    func clearBoardTombstone(recordID: String) async throws
}

extension SyncLocalStore {
    /// Stores without sealed blobs have nothing to restore.
    public func unrecoverableSyncedClipIDs() async throws -> [UUID] { [] }
    public func markSyncSkipped(id: UUID, editedAt: Date) async throws {}
    public func syncedClipIDsMissingHash() async throws -> [UUID] { [] }
    public func restoreBlankedHash(
        id: UUID, contentHash: String, sourceDeviceName: String?
    ) async throws {}

    /// Falls back to the per-record path.
    ///
    /// The batching is an optimization of HOW a page is written, not of what it
    /// means, so a conformer that has no transaction to share — every test
    /// double, and any future non-GRDB store — gets the same result by
    /// composing the single-record requirements. `GRDBClipboardStore` overrides
    /// it with the one-transaction version.
    public func applyRemoteChanges(
        clips: [RemoteClipChange], boards: [RemoteBoardChange],
        clipDeletions: [String], boardDeletions: [String]
    ) async throws -> RemoteApplySummary {
        var summary = RemoteApplySummary()
        // Boards BEFORE clips — see `applyRemoteChanges` on the GRDB store for
        // why the order is load-bearing rather than cosmetic.
        for board in boards {
            do {
                try await applyRemoteBoardUpsert(board.board, systemFields: board.systemFields)
                summary.applied += 1
            } catch {
                summary.failed += 1
            }
        }
        for change in clips {
            do {
                let applied = try await applyRemoteUpsert(
                    change.item, content: change.content, systemFields: change.systemFields)
                if applied {
                    try await setBoardMembership(
                        clipID: change.item.id, boardIDs: change.boardIDs)
                }
                summary.applied += applied ? 1 : 0
                summary.skippedAsStale += applied ? 0 : 1
            } catch {
                summary.failed += 1
            }
        }
        for recordID in clipDeletions {
            do {
                try await applyRemoteDeletion(recordID: recordID)
                summary.applied += 1
            } catch {
                summary.failed += 1
            }
        }
        for recordID in boardDeletions {
            do {
                try await applyRemoteBoardDeletion(recordID: recordID)
                summary.applied += 1
            } catch {
                summary.failed += 1
            }
        }
        return summary
    }
}

/// Values of `clip.needsUpload` above a plain edit. A restored clip takes a
/// newer iCloud copy like any other, but keeps what its restore must protect.
enum UploadMark {
    static let none = 0
    static let pending = 1
    /// The boards in `clip_board.isRestored`, not the clip's other ones.
    static let restoredBoards = 2
    /// Those boards, if any, and the pin.
    static let restoredPin = 3
    /// SQL that queues a clip without lowering its mark. A protected clip
    /// never syncs, so it takes no mark.
    static let queued = """
        CASE WHEN \(ClipSafePresentation.isUnprotectedSQL())
            THEN MAX(needsUpload, \(pending)) ELSE \(none) END
        """

    /// SQL that queues a clip a person unpinned or took off a board: the mark
    /// drops only what they gave up. Runs after the `clip_board` change.
    static func queuedKeepingRest(keepsPin: Bool) -> String {
        """
        CASE
            WHEN \(ClipSafePresentation.isProtectedSQL()) THEN \(none)
            WHEN \(keepsPin) AND needsUpload = \(restoredPin) THEN \(restoredPin)
            WHEN needsUpload >= \(restoredBoards) AND EXISTS (
                SELECT 1 FROM clip_board WHERE clipID = clip.id AND isRestored = 1)
            THEN \(restoredBoards)
            ELSE \(pending)
        END
        """
    }
}

extension GRDBClipboardStore: SyncLocalStore {
    /// A clip the cloud has not seen, or has seen an older version of.
    /// Sensitive and masked-kind clips never leave the device, and a clip too
    /// large to sync (`needsUpload = -1`) waits for its next edit.
    static var pendingUploadPredicate: String {
        "\(ClipSafePresentation.isUnprotectedSQL()) AND ((syncSystemFields IS NULL AND needsUpload != -1) OR needsUpload > 0)"
    }

    public func pendingUploads() async throws -> [(item: ClipItem, content: ClipContent?)] {
        let rows = try await writer.read { db in
            try ClipRow.fetchAll(
                db,
                sql: """
                    SELECT * FROM clip
                    WHERE \(Self.pendingUploadPredicate)
                    ORDER BY createdAt ASC
                    """)
        }
        var result: [(ClipItem, ClipContent?)] = []
        for row in rows {
            result.append((row.item, try content(from: row)))
        }
        return result
    }

    public func pendingUploadCount() async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM clip
                    WHERE \(Self.pendingUploadPredicate)
                    """) ?? 0
        }
    }

    public func pendingUploadIDs() async throws -> [UUID] {
        let names = try await writer.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT id FROM clip
                    WHERE \(Self.pendingUploadPredicate)
                    ORDER BY createdAt ASC
                    """)
        }
        return names.compactMap { UUID(uuidString: $0) }
    }

    public func pendingUpload(id: UUID) async throws -> (item: ClipItem, content: ClipContent?)? {
        let row = try await writer.read { db in
            try ClipRow.fetchOne(
                db,
                sql: """
                    SELECT * FROM clip
                    WHERE id = ? AND \(Self.pendingUploadPredicate)
                    """,
                arguments: [id.uuidString])
        }
        guard let row else { return nil }
        // Decode the payload selected with this metadata, not a second lookup by id.
        // A concurrent edit or deletion must not mix two upload generations.
        return (row.item, try content(from: row))
    }

    public func pendingDeletionRecordIDs() async throws -> [String] {
        try await writer.read { db in
            try String.fetchAll(db, sql: "SELECT recordID FROM sync_tombstone")
        }
    }

    public func markUploaded(id: UUID, systemFields: Data, uploadedAt: Date? = nil) async throws {
        try await writer.write { db in
            var unchanged = true
            if let uploadedAt,
                let current = try Date.fetchOne(
                    db, sql: "SELECT updatedAt FROM clip WHERE id = ?", arguments: [id.uuidString])
            {
                unchanged = Self.isSameRevision(current, uploadedAt)
            }
            try db.execute(
                sql: """
                    UPDATE clip
                    SET syncSystemFields = ?,
                        needsUpload = CASE WHEN ? THEN 0 ELSE \(UploadMark.queued) END
                    WHERE id = ? AND \(ClipSafePresentation.isUnprotectedSQL())
                    """,
                arguments: [systemFields, unchanged, id.uuidString])
            guard db.changesCount == 0 else { return }
            // The upload landed after the clip became protected: retract it.
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO sync_tombstone (recordID, deletedAt)
                    SELECT id, ? FROM clip WHERE id = ? AND \(ClipSafePresentation.isProtectedSQL())
                    """,
                arguments: [Date.now, id.uuidString])
        }
    }

    /// Stored dates keep millisecond text and CloudKit returns a float, so a
    /// round trip can differ below a millisecond; distinct revisions do not.
    static func isSameRevision(_ lhs: Date, _ rhs: Date) -> Bool {
        abs(lhs.timeIntervalSince(rhs)) < 0.0005
    }

    public func systemFields(for id: UUID) async throws -> Data? {
        try await writer.read { db in
            try Data.fetchOne(
                db, sql: "SELECT syncSystemFields FROM clip WHERE id = ?",
                arguments: [id.uuidString])
        }
    }

    public func markNeedsUpload(id: UUID) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET needsUpload = \(UploadMark.queued) WHERE id = ?",
                arguments: [id.uuidString])
        }
    }

    public func markSyncSkipped(id: UUID, editedAt: Date) async throws {
        try await writer.write { db in
            guard
                let current = try Date.fetchOne(
                    db, sql: "SELECT updatedAt FROM clip WHERE id = ?", arguments: [id.uuidString]),
                Self.isSameRevision(current, editedAt)
            else { return }
            try db.execute(
                sql: "UPDATE clip SET needsUpload = -1 WHERE id = ?",
                arguments: [id.uuidString])
        }
    }

    /// Applies one remote change in its own transaction.
    ///
    /// The single-record entry point; `applyRemoteChanges` is the one the sync
    /// adapter uses for a whole page.
    @discardableResult
    public func applyRemoteUpsert(
        _ item: ClipItem, content: ClipContent?, systemFields: Data
    ) async throws -> Bool {
        if ClipSafePresentation.requiresMasking(item) {
            try await writer.write { db in try Self.retractRemoteSecret(item.id, in: db) }
            return false
        }
        let ownership = try await acquireBlobOwnership(adopting: [content])
        defer { ownership?.release() }
        let finalRow = try preparedRow(for: item, content: content)
        var candidates = Set([finalRow.contentBlobHash].compactMap { $0 })
        let (applied, previous) = try await writer.write { db in
            let previous = try Self.blobHashes(ofClips: [item.id.uuidString], in: db)
            let applied = try applyPreparedUpsert(
                finalRow, item: item, content: content, systemFields: systemFields, in: db)
            return (applied, previous)
        }
        candidates.formUnion(previous)
        await removeBlobsIfOrphanedAfterCommit(candidates, holding: ownership)
        return applied
    }

    /// Blob hashes the given clip rows reference right now, read inside the
    /// transaction that is about to replace or delete them.
    static func blobHashes(ofClips ids: [String], in db: Database) throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        var hashes = Set<String>()
        for chunk in ids.chunked(into: orphanLookupChunkSize) {
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            hashes.formUnion(
                try String.fetchSet(
                    db,
                    sql: "SELECT contentBlobHash FROM clip "
                        + "WHERE contentBlobHash IS NOT NULL AND id IN (\(placeholders))",
                    arguments: StatementArguments(chunk)))
        }
        return hashes
    }

    /// Post-commit cleanup never waits for a logical owner or fails the write
    /// it follows. A binary apply reuses the lease it already holds; otherwise
    /// try once: contention or an unprovable orphan leaves bytes for the
    /// maintenance sweep, which rechecks references under ownership.
    func removeBlobsIfOrphanedAfterCommit(
        _ candidates: Set<String>, holding held: BlobOwnershipLease? = nil,
        tryOwnership: @Sendable (URL) throws -> BlobOwnershipLease? = {
            try BlobOwnershipLease.tryAcquire(for: $0)
        }
    ) async {
        guard !candidates.isEmpty else { return }
        if let held {
            _ = try? await removeBlobsIfOrphaned(candidates, owning: held)
            return
        }
        guard let ownership = try? tryOwnership(blobOwnershipDirectory()) else { return }
        defer { ownership.release() }
        _ = try? await removeBlobsIfOrphaned(candidates, owning: ownership)
    }

    /// Builds the row a remote change will write, doing its blob I/O here so
    /// the transaction that follows holds no file handles.
    func preparedRow(for item: ClipItem, content: ClipContent?) throws -> ClipRow {
        try insertionRow(item, content: content)
    }

    // swiftlint:disable function_body_length
    /// The upsert itself, against an open transaction.
    ///
    /// Split from the async entry point so a page of remote changes can run
    /// through one transaction instead of one per record, without the two
    /// paths drifting apart on last-writer-wins or on which columns travel.
    /// Blob writes stay OUTSIDE, in the caller: file I/O has no business
    /// inside a write transaction, and a blob written for a change that then
    /// rolls back is inert content-addressed bytes the orphan sweep reclaims.
    func applyPreparedUpsert(
        _ finalRow: ClipRow, item: ClipItem, content: ClipContent?, systemFields: Data,
        in db: Database
    ) throws -> Bool {
        // swiftlint:enable function_body_length
        // Protected clips stay on the device that captured them: a sensitive
        // or masked-kind record from an older client never lands, and a local
        // protected row never changes.
        if ClipSafePresentation.requiresMasking(item) {
            try Self.retractRemoteSecret(item.id, in: db)
            return false
        }
        if try Self.isLocalSecret(item.id.uuidString, in: db) { return false }
        if let localUpdatedAt = try Date.fetchOne(
            db, sql: "SELECT updatedAt FROM clip WHERE id = ?",
            arguments: [item.id.uuidString])
        {
            let localContentText = try String.fetchOne(
                db, sql: "SELECT contentText FROM clip WHERE id = ?",
                arguments: [item.id.uuidString])
            // Only a synced edit still waiting to upload makes the local copy
            // newer: local-only edits (snippet, keyword) also bump updatedAt.
            let hasPendingSyncedEdit =
                try Bool.fetchOne(
                    db,
                    sql:
                        "SELECT needsUpload != 0 OR syncSystemFields IS NULL FROM clip WHERE id = ?",
                    arguments: [item.id.uuidString]) ?? false
            // Last-writer-wins: keep the newer local copy and record the
            // remote's system fields so the retry uploads with a current
            // change tag, preserving sync-skipped (-1) rows.
            if localUpdatedAt > item.updatedAt, hasPendingSyncedEdit {
                try db.execute(
                    sql: """
                        UPDATE clip
                        SET syncSystemFields = ?,
                            needsUpload = CASE WHEN needsUpload = -1 THEN -1 ELSE \(UploadMark.queued) END
                        WHERE id = ?
                        """,
                    arguments: [systemFields, item.id.uuidString])
                return false
            }
            // The remote won over an existing row: update ONLY the columns
            // the record actually syncs. Local-only curation — isSnippet,
            // isArchived, keyword, uses, sortIndex — never travels, so a
            // whole-row upsert would silently reset it (demoting a
            // snippet, which retention would then purge).
            // `parts` (a merged clip's pieces) takes the remote's value when
            // it sends one. When it sends none, the local parts survive only
            // if the text is unchanged: parts describing other text would
            // split the clip at the wrong places.
            try db.execute(
                sql: """
                    UPDATE clip SET
                        createdAt = ?, updatedAt = ?,
                        lastUsedAt = COALESCE(MAX(lastUsedAt, ?), lastUsedAt, ?), kind = ?,
                        title = ?, preview = ?, contentHash = ?,
                        sourceAppBundleID = ?, sourceDeviceName = ?,
                        isPinned = CASE WHEN needsUpload = \(UploadMark.restoredPin) THEN 1 ELSE ? END,
                        isSensitive = ?, expiresAt = ?, tags = ?,
                        parts = CASE WHEN ? IS NOT NULL THEN ? WHEN contentText IS ? THEN parts
                            ELSE NULL END,
                        syncSystemFields = ?,
                        needsUpload = CASE WHEN needsUpload >= \(UploadMark.restoredBoards)
                            THEN needsUpload ELSE 0 END
                    WHERE id = ?
                    """,
                arguments: [
                    // A local-only edit's later stamp keeps the snippet order.
                    finalRow.createdAt, max(localUpdatedAt, finalRow.updatedAt),
                    // Local-only uses never upload: keep the later of the two.
                    finalRow.lastUsedAt, finalRow.lastUsedAt,
                    finalRow.kind, finalRow.title, finalRow.preview,
                    finalRow.contentHash, finalRow.sourceAppBundleID,
                    finalRow.sourceDeviceName, finalRow.isPinned,
                    finalRow.isSensitive, finalRow.expiresAt, finalRow.tags,
                    finalRow.parts, finalRow.parts, finalRow.contentText, systemFields,
                    item.id.uuidString
                ])
            // Content columns move only when the remote carries content —
            // nil (an asset over the size cap, or an undecodable payload)
            // must not blank local content. A binary payload keeps
            // contentText: for image clips it holds locally attached OCR
            // text, which the record never syncs.
            switch content {
            case .text, .fileReferences:
                try db.execute(
                    sql: """
                        UPDATE clip SET contentText = ?, contentBlobHash = NULL,
                            contentTypeIdentifier = ?
                        WHERE id = ?
                        """,
                    arguments: [
                        finalRow.contentText, finalRow.contentTypeIdentifier,
                        item.id.uuidString
                    ])
                if case .text = content, localContentText != finalRow.contentText {
                    try db.execute(
                        sql: "DELETE FROM clip_embedding WHERE clipID = ?",
                        arguments: [item.id.uuidString])
                }
            case .binary:
                try db.execute(
                    sql: """
                        UPDATE clip SET contentBlobHash = ?, contentTypeIdentifier = ?,
                            imageWidth = ?, imageHeight = ?
                        WHERE id = ?
                        """,
                    arguments: [
                        finalRow.contentBlobHash, finalRow.contentTypeIdentifier,
                        finalRow.imageWidth, finalRow.imageHeight, item.id.uuidString
                    ])
            case nil:
                break
            }
            return true
        }
        // A new row — unless we deleted this record locally and its
        // tombstone is still waiting to propagate: inserting would
        // resurrect the deletion (the pending CK delete wins instead).
        let tombstoned =
            try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS (SELECT 1 FROM sync_tombstone WHERE recordID = ?)",
                arguments: [item.id.uuidString]) ?? false
        if tombstoned { return false }
        try finalRow.insert(db)
        try db.execute(
            sql: "UPDATE clip SET syncSystemFields = ?, needsUpload = 0 WHERE id = ?",
            arguments: [systemFields, item.id.uuidString])
        return true
    }

    public func applyRemoteChanges(
        clips: [RemoteClipChange], boards: [RemoteBoardChange],
        clipDeletions: [String], boardDeletions: [String]
    ) async throws -> RemoteApplySummary {
        let ownership = try await acquireBlobOwnership(adopting: clips.lazy.map { $0.content })
        defer { ownership?.release() }
        // Blobs first, outside the transaction: file I/O has no business
        // holding a write lock, and a blob written for a change that then rolls
        // back is inert content-addressed bytes the orphan sweep reclaims.
        var prepared: [(change: RemoteClipChange, row: ClipRow)] = []
        prepared.reserveCapacity(clips.count)
        var summary = RemoteApplySummary()
        let secrets = clips.filter { ClipSafePresentation.requiresMasking($0.item) }.map(\.item.id)
        for change in clips where !ClipSafePresentation.requiresMasking(change.item) {
            do {
                prepared.append(
                    (change, try preparedRow(for: change.item, content: change.content)))
            } catch {
                summary.failed += 1
            }
        }

        let staged = prepared
        summary.skippedAsStale += secrets.count
        let counted = summary
        var candidates = Set(staged.compactMap(\.row.contentBlobHash))
        let (result, previous) = try await writer.write { db in
            var summary = counted
            let previous = try Self.blobHashes(
                ofClips: staged.map(\.change.item.id.uuidString) + clipDeletions, in: db)
            // Boards FIRST. A clip's membership creates a placeholder board for
            // any id it does not find locally, stamped `createdAt = now` and
            // `isSystem = 0`. The board upsert that follows deliberately leaves
            // both columns alone — `isSystem` so a device's own Favorites stays
            // a system board — so a board arriving in the SAME page as a clip
            // that references it would keep the placeholder's values forever.
            // Both are load-bearing: `pinboards()` orders by
            // `isSystem DESC, sortIndex ASC, createdAt ASC`, and
            // `applyRemoteBoardDeletion` refuses to delete a system board, so a
            // system board demoted to a placeholder also loses that protection.
            // Applying boards first makes the membership INSERT OR IGNORE a
            // no-op for them, and placeholders stay what they are for: boards
            // this page genuinely does not carry.
            applyRemoteBoards(boards, into: &summary, in: db)
            for id in secrets { try Self.retractRemoteSecret(id, in: db) }
            applyStagedClips(staged, into: &summary, in: db)
            applyRemoteDeletions(
                clips: clipDeletions, boards: boardDeletions, into: &summary, in: db)
            return (summary, previous)
        }
        candidates.formUnion(previous)
        await removeBlobsIfOrphanedAfterCommit(candidates, holding: ownership)
        return result
    }

    /// The clip half of a page. Each change gets its own savepoint.
    private func applyStagedClips(
        _ staged: [(change: RemoteClipChange, row: ClipRow)],
        into summary: inout RemoteApplySummary, in db: Database
    ) {
        for (change, row) in staged {
            // A savepoint per change: one that throws rolls back alone and the
            // page still commits around it.
            var applied = false
            do {
                try db.inSavepoint {
                    applied = try applyPreparedUpsert(
                        row, item: change.item, content: change.content,
                        systemFields: change.systemFields, in: db)
                    return .commit
                }
                summary.applied += applied ? 1 : 0
                summary.skippedAsStale += applied ? 0 : 1
            } catch {
                summary.failed += 1
                continue
            }
            // Membership rides the clip record, so it follows the same
            // last-writer-wins verdict — but in its OWN savepoint. Rolling the
            // clip back because its membership failed would lose a clip that
            // applied cleanly, where the previous per-record code kept it and
            // only lost the membership. This keeps that outcome and stops it
            // being silent: the old `try?` swallowed it whole.
            guard applied else { continue }
            do {
                try db.inSavepoint {
                    let restored = try restoredBoards(missingFrom: change, in: db)
                    try setBoardMembership(
                        clipID: change.item.id, boardIDs: change.boardIDs.union(restored), in: db)
                    // The rebuild dropped the flags; the copy may arrive again.
                    for boardID in restored {
                        try db.execute(
                            sql: """
                                UPDATE clip_board SET isRestored = 1
                                WHERE clipID = ? AND boardID = ?
                                """,
                            arguments: [change.item.id.uuidString, boardID.uuidString])
                    }
                    return .commit
                }
            } catch {
                summary.failed += 1
            }
        }
    }

    /// The boards a restore put this clip in. Clears the mark when the remote
    /// already has everything the restore wanted to keep.
    private func restoredBoards(
        missingFrom change: RemoteClipChange, in db: Database
    ) throws -> Set<UUID> {
        let id = change.item.id.uuidString
        let mark =
            try Int.fetchOne(db, sql: "SELECT needsUpload FROM clip WHERE id = ?", arguments: [id])
            ?? UploadMark.none
        guard mark >= UploadMark.restoredBoards else { return [] }
        let restored = Set(
            try String.fetchAll(
                db, sql: "SELECT boardID FROM clip_board WHERE clipID = ? AND isRestored = 1",
                arguments: [id]
            ).compactMap(UUID.init(uuidString:)))
        let hasPin = mark != UploadMark.restoredPin || change.item.isPinned
        if hasPin, restored.isSubset(of: change.boardIDs) {
            try db.execute(
                sql: "UPDATE clip SET needsUpload = ? WHERE id = ?",
                arguments: [UploadMark.none, id])
        }
        return restored
    }

    private func applyRemoteBoards(
        _ boards: [RemoteBoardChange], into summary: inout RemoteApplySummary, in db: Database
    ) {
        for board in boards {
            do {
                try db.inSavepoint {
                    let applied = try applyRemoteBoardUpsert(
                        board.board, systemFields: board.systemFields, in: db)
                    summary.applied += applied ? 1 : 0
                    summary.skippedAsStale += applied ? 0 : 1
                    return .commit
                }
            } catch {
                summary.failed += 1
            }
        }
    }

    private func applyRemoteDeletions(
        clips: [String], boards: [String], into summary: inout RemoteApplySummary, in db: Database
    ) {
        for recordID in clips {
            do {
                try db.execute(sql: Self.remoteClipDeletion, arguments: [recordID])
                summary.applied += 1
            } catch {
                summary.failed += 1
            }
        }
        for recordID in boards {
            // A savepoint because this one is TWO statements: memberships, then
            // the board. Without it a throw on the second commits the first,
            // leaving the board present with its memberships already gone —
            // a partial change, which is exactly what the per-change savepoint
            // contract in this function exists to prevent.
            do {
                try db.inSavepoint {
                    try applyRemoteBoardDeletion(recordID: recordID, in: db)
                    return .commit
                }
                summary.applied += 1
            } catch {
                summary.failed += 1
            }
        }
    }

    public func applyRemoteDeletion(recordID: String) async throws {
        let previous = try await writer.write { db in
            let previous = try Self.blobHashes(ofClips: [recordID], in: db)
            try db.execute(sql: Self.remoteClipDeletion, arguments: [recordID])
            return previous
        }
        await removeBlobsIfOrphanedAfterCommit(previous)
    }

    /// A remote deletion never removes a local protected clip; retention owns it.
    static var remoteClipDeletion: String {
        "DELETE FROM clip WHERE id = ? AND \(ClipSafePresentation.isUnprotectedSQL())"
    }

    /// A protected clip uploaded by an older client never lands here, and its
    /// record is queued for deletion so it leaves iCloud. An unprotected local
    /// row keeps its record.
    static func retractRemoteSecret(_ id: UUID, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO sync_tombstone (recordID, deletedAt)
                SELECT ?, ? WHERE NOT EXISTS (
                    SELECT 1 FROM clip WHERE id = ? AND \(ClipSafePresentation.isUnprotectedSQL()))
                """,
            arguments: [id.uuidString, Date(), id.uuidString])
    }

    static func isLocalSecret(_ id: String, in db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql:
                "SELECT EXISTS (SELECT 1 FROM clip WHERE id = ? AND \(ClipSafePresentation.isProtectedSQL()))",
            arguments: [id]) ?? false
    }

    public func clearTombstone(recordID: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "DELETE FROM sync_tombstone WHERE recordID = ?", arguments: [recordID])
        }
    }

    public func forgetAllSyncFields() async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE clip
                    SET syncSystemFields = NULL, needsUpload = \(UploadMark.queued)
                    """)
        }
    }

    // MARK: Board metadata sync

    public func pendingBoardUploads() async throws -> [Pinboard] {
        try await writer.read { db in
            try PinboardRow.filter(sql: "needsUpload = 1").fetchAll(db).map(\.board)
        }
    }

    public func markBoardNeedsUpload(id: UUID) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE pinboard SET needsUpload = 1 WHERE id = ?", arguments: [id.uuidString])
        }
    }

    public func markBoardUploaded(
        id: UUID, systemFields: Data, uploaded: Pinboard? = nil
    ) async throws {
        try await writer.write { db in
            let current = try PinboardRow.fetchOne(db, key: id.uuidString)?.board
            // Only fields a local edit can change decide; createdAt is fixed.
            let unchanged =
                uploaded.map { uploaded in
                    current.map {
                        $0.name == uploaded.name && $0.sfSymbol == uploaded.sfSymbol
                            && $0.sortIndex == uploaded.sortIndex
                            && $0.colorHex == uploaded.colorHex && $0.emoji == uploaded.emoji
                    } ?? true
                } ?? true
            try db.execute(
                sql: "UPDATE pinboard SET syncSystemFields = ?, needsUpload = ? WHERE id = ?",
                arguments: [systemFields, unchanged ? 0 : 1, id.uuidString])
        }
    }

    public func boardSystemFields(for id: UUID) async throws -> Data? {
        try await writer.read { db in
            try Data.fetchOne(
                db, sql: "SELECT syncSystemFields FROM pinboard WHERE id = ?",
                arguments: [id.uuidString])
        }
    }

    public func applyRemoteBoardUpsert(_ board: Pinboard, systemFields: Data) async throws {
        _ = try await writer.write { db in
            try applyRemoteBoardUpsert(board, systemFields: systemFields, in: db)
        }
    }

    /// Board upsert against an open transaction, so a page shares one.
    func applyRemoteBoardUpsert(
        _ board: Pinboard, systemFields: Data, in db: Database
    ) throws -> Bool {
        // A pending local deletion wins over an in-flight fetched record or
        // conflict reply, just as it does for clips.
        guard try !Self.isBoardTombstoned(board.id, in: db) else { return false }
        // Upsert metadata WITHOUT flipping needsUpload (remote-driven). isSystem
        // is left untouched so a device's local Favorites stays a system board.
        try db.execute(
            sql: """
                INSERT INTO pinboard
                    (id, name, sfSymbol, sortIndex, createdAt, isSystem, colorHex, emoji,
                     syncSystemFields, needsUpload)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name, sfSymbol = excluded.sfSymbol,
                    sortIndex = excluded.sortIndex,
                    colorHex = excluded.colorHex, emoji = excluded.emoji,
                    syncSystemFields = excluded.syncSystemFields, needsUpload = 0
                """,
            arguments: [
                board.id.uuidString, board.name, board.sfSymbol, board.sortIndex,
                board.createdAt, board.isSystem, board.colorHex, board.emoji, systemFields
            ])
        return true
    }

    public func forgetAllBoardSyncFields() async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE pinboard SET syncSystemFields = NULL, needsUpload = 1")
        }
    }

    /// Records a deletion as a tombstone AND removes the row — call this
    /// instead of `delete(id:)` when sync is active so the deletion can
    /// propagate before the row is forgotten.
    public func deleteForSync(id: UUID, now: Date = .now) async throws {
        _ = try await deleteForSync(id: id, now: now, cutoff: nil)
    }

    public func deleteForSync(
        id: UUID, now: Date, unlessSavedAfter cutoff: Date
    ) async throws -> Bool {
        try await deleteForSync(id: id, now: now, cutoff: cutoff)
    }

    private func deleteForSync(id: UUID, now: Date, cutoff: Date?) async throws -> Bool {
        let (deleted, blobHash) = try await writer.write { db -> (Bool, String?) in
            let row = try ClipRow.filter(key: id.uuidString).fetchOne(db)
            if RecopyPolicy.isSavedAgain(row?.item, after: cutoff) { return (false, nil) }
            try db.execute(
                sql:
                    "INSERT OR REPLACE INTO sync_tombstone (recordID, deletedAt) VALUES (?, ?)",
                arguments: [id.uuidString, now])
            try db.execute(sql: "DELETE FROM clip WHERE id = ?", arguments: [id.uuidString])
            return (true, row?.contentBlobHash)
        }
        // Post-commit maintenance, and non-throwing on purpose: see
        // `removeBlobIfOrphaned`. The tombstone and the row removal are already
        // durable by this point, so a failure here must not be reported as a
        // failed deletion — the caller would then skip propagating a removal
        // that already happened locally.
        await removeBlobIfOrphaned(blobHash)
        return deleted
    }

    /// How many clips have been uploaded to iCloud (carry stored system
    /// fields). Drives the Privacy Center "Items synchronized" count.
    public func syncedCount() async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM clip WHERE syncSystemFields IS NOT NULL") ?? 0
        }
    }
}
