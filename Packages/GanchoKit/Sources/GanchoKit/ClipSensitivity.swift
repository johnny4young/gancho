import Foundation
import GRDB

/// Store-side support for demoting a false-positive sensitive clip back into
/// normal, syncable history ("Not a secret").
public protocol ClipSensitivityMutating: Sendable {
    /// Clears `isSensitive` and `expiresAt` on an existing, unexpired sensitive
    /// row, replaces its `kind`, `preview`, and `contentHash` with the
    /// reclassified values, bumps `updatedAt`, sets `needsUpload = 1` so sync
    /// uploads the clip, and drops any pending deletion tombstone for it. Returns nil when the row is missing, expired, or
    /// no longer sensitive.
    @discardableResult
    func markNotSensitive(
        id: UUID,
        kind: ClipContentKind,
        contentText: String?,
        preview: String,
        contentHash: String,
        now: Date
    ) async throws -> ClipItem?

    /// Makes a demoted clip a secret again ("Mark as secret"): sets
    /// `isSensitive`, `expiresAt`, `kind`, and the masked `preview`, drops its
    /// embedding, and stops syncing it. When iCloud may already hold it, a
    /// deletion tombstone is queued and `retracted` is true. Returns nil when
    /// the row is missing or already sensitive.
    func markSensitive(
        id: UUID,
        kind: ClipContentKind,
        preview: String,
        expiresAt: Date,
        now: Date
    ) async throws -> (item: ClipItem, retracted: Bool)?
}

extension GRDBClipboardStore: ClipSensitivityMutating {
    @discardableResult
    public func markNotSensitive(
        id: UUID,
        kind: ClipContentKind,
        contentText: String? = nil,
        preview: String,
        contentHash: String,
        now: Date = .now
    ) async throws -> ClipItem? {
        let effectiveKind: ClipContentKind = kind.prefersMaskedPreview ? .text : kind
        return try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE clip
                    SET isSensitive = 0,
                        expiresAt = NULL,
                        kind = ?,
                        contentText = COALESCE(?, contentText),
                        preview = ?,
                        contentHash = ?,
                        updatedAt = ?,
                        needsUpload = 1
                    WHERE id = ?
                      AND isSensitive = 1
                      AND (expiresAt IS NULL OR expiresAt > ?)
                    """,
                arguments: [
                    effectiveKind.rawValue,
                    contentText,
                    preview,
                    contentHash,
                    now,
                    id.uuidString,
                    now
                ])
            guard db.changesCount == 1 else { return nil }
            // A pending retraction would delete the record this upload restores.
            try db.execute(
                sql: "DELETE FROM sync_tombstone WHERE recordID = ?", arguments: [id.uuidString])
            try db.execute(
                sql: "DELETE FROM clip_embedding WHERE clipID = ?",
                arguments: [id.uuidString])
            return try ClipRow
                .select(ClipRow.metadataColumns)
                .filter(key: id.uuidString)
                .fetchOne(db)?
                .item
        }
    }

    public func markSensitive(
        id: UUID,
        kind: ClipContentKind,
        preview: String,
        expiresAt: Date,
        now: Date = .now
    ) async throws -> (item: ClipItem, retracted: Bool)? {
        try await writer.write { db in
            // Same rule as the local-secrets migration: anything uploaded or
            // queued for upload may be in iCloud and must leave it.
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO sync_tombstone (recordID, deletedAt)
                    SELECT id, ? FROM clip
                    WHERE id = ? AND isSensitive = 0
                      AND (syncSystemFields IS NOT NULL OR needsUpload = 1)
                    """,
                arguments: [now, id.uuidString])
            let retracted = db.changesCount == 1
            // Captured secrets get no generated title, and their lifetime runs
            // from createdAt; restart it so retention honors the countdown.
            try db.execute(
                sql: """
                    UPDATE clip
                    SET isSensitive = 1,
                        expiresAt = ?,
                        kind = ?,
                        title = '',
                        preview = ?,
                        createdAt = ?,
                        updatedAt = ?,
                        needsUpload = 0,
                        syncSystemFields = NULL
                    WHERE id = ? AND isSensitive = 0
                    """,
                arguments: [expiresAt, kind.rawValue, preview, now, now, id.uuidString])
            guard db.changesCount == 1 else { return nil }
            try db.execute(
                sql: "DELETE FROM clip_embedding WHERE clipID = ?",
                arguments: [id.uuidString])
            guard
                let item = try ClipRow
                    .select(ClipRow.metadataColumns)
                    .filter(key: id.uuidString)
                    .fetchOne(db)?
                    .item
            else { return nil }
            return (item, retracted)
        }
    }
}
