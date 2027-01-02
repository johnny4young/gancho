import Foundation
import GRDB

extension GRDBClipboardStore {
    public func delete(id: UUID) async throws {
        _ = try await delete(id: id, tombstoning: true, unlessSavedAfter: nil)
    }

    public func delete(id: UUID, unlessSavedAfter cutoff: Date) async throws -> Bool {
        try await delete(id: id, tombstoning: true, unlessSavedAfter: cutoff)
    }

    /// Never tombstones, so the iCloud copy and other devices are untouched.
    public func deleteLocalOnly(id: UUID) async throws {
        _ = try await delete(id: id, tombstoning: false, unlessSavedAfter: nil)
    }

    private func delete(
        id: UUID, tombstoning: Bool, unlessSavedAfter cutoff: Date?
    ) async throws -> Bool {
        let (deleted, blobHash) = try await writer.write { db -> (Bool, String?) in
            let row = try ClipRow.filter(key: id.uuidString).fetchOne(db)
            if RecopyPolicy.isSavedAgain(row?.item, after: cutoff) { return (false, nil) }
            // A row that ever reached iCloud keeps a tombstone even with sync
            // off, so re-enabling sync cannot resurrect it from the cloud.
            if tombstoning {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO sync_tombstone (recordID, deletedAt) "
                        + "SELECT id, ? FROM clip WHERE id = ? AND syncSystemFields IS NOT NULL",
                    arguments: [Date.now, id.uuidString])
            }
            try ClipRow.deleteOne(db, key: id.uuidString)
            return (true, row?.contentBlobHash)
        }
        await removeBlobIfOrphaned(blobHash)
        return deleted
    }
}
