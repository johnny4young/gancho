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
        preview: String,
        contentHash: String,
        now: Date
    ) async throws -> ClipItem?
}

extension GRDBClipboardStore: ClipSensitivityMutating {
    @discardableResult
    public func markNotSensitive(
        id: UUID,
        kind: ClipContentKind,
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
}
