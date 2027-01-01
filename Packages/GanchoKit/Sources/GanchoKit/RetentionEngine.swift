import Foundation
import GRDB

/// Applies the retention policy to the store. Every statement runs on
/// GRDB's writer queue — never the main thread — so purges can run from a
/// timer or on launch without touching UI latency.
///
/// Order of evaluation (most specific first): per-item `expiresAt` →
/// sensitive lifetime → per-kind window → global window. Pinned rows and
/// board members are exempt from every clause EXCEPT the sensitive
/// lifetime: a detected secret always follows the shorter sensitive limit
/// — favoriting or filing it must not make it permanent (the CHANGELOG
/// promise). Snippets are exempt from everything, including the sensitive
/// clause: promotion is explicit, permanent curation.
public struct RetentionEngine: Sendable {
    private let store: GRDBClipboardStore

    public init(store: GRDBClipboardStore) {
        self.store = store
    }

    /// One purge pass. Returns and LOGS the summary (purge_log table) so the
    /// Privacy Center can show counters without content.
    @discardableResult
    public func runPurge(policy: RetentionPolicy, now: Date = .now) async throws -> PurgeSummary {
        let (purged, blobCandidates) = try await store.writer.write {
            db -> (PurgeSummary, Set<String>) in
            var partial = PurgeSummary()
            var candidates: Set<String> = []

            // Every clause tombstones its synced victims BEFORE deleting them,
            // so the deletion propagates to iCloud instead of the record
            // resurrecting on the next fetch (an expired secret must not live
            // on in the cloud forever). Same predicate for both statements so
            // they cover exactly the same rows; unsynced rows (no system
            // fields) have no cloud record, so they need no tombstone. The
            // victims' blob hashes are captured BEFORE the delete so orphan
            // cleanup after the transaction is O(deleted), not a full sweep.
            func purge(where predicate: String, arguments: StatementArguments) throws -> Int {
                try candidates.formUnion(
                    String.fetchSet(
                        db,
                        sql: "SELECT DISTINCT contentBlobHash FROM clip "
                            + "WHERE contentBlobHash IS NOT NULL AND " + predicate,
                        arguments: arguments))
                try db.execute(
                    sql: "INSERT OR REPLACE INTO sync_tombstone (recordID, deletedAt) "
                        + "SELECT id, ? FROM clip "
                        + "WHERE syncSystemFields IS NOT NULL AND " + predicate,
                    arguments: StatementArguments([now]) + arguments)
                try db.execute(
                    sql: "DELETE FROM clip WHERE " + predicate, arguments: arguments)
                return db.changesCount
            }

            // 1. Per-item explicit expiry.
            partial.expiredByOwnDate = try purge(
                where:
                    // swiftlint:disable:next line_length
                    "isPinned = 0 AND isSnippet = 0 AND id NOT IN (SELECT clipID FROM clip_board) AND expiresAt IS NOT NULL AND expiresAt <= ?",
                arguments: [now])

            // 2. Sensitive lifetime. Deliberately IGNORES `isPinned` and
            // board membership (unlike every other clause): a detected
            // secret must not become permanent by being favorited or filed
            // onto a board. Snippets are the one exemption — promoting is an
            // explicit, deliberate act of permanent curation.
            partial.sensitiveExpired = try purge(
                where: "isSnippet = 0 AND isSensitive = 1 AND createdAt <= ?",
                arguments: [now.addingTimeInterval(-policy.sensitiveLifetime)])

            // 3. Per-kind windows (override the global for their kind).
            for (kind, window) in policy.perKind.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                guard let lifetime = window.lifetime else { continue }
                partial.byKindWindow += try purge(
                    where:
                        "isPinned = 0 AND isSnippet = 0 AND id NOT IN (SELECT clipID FROM clip_board) AND kind = ? AND createdAt <= ? AND \(BareJWTLifetime.isNotRunningSQL)",
                    arguments: [kind.rawValue, now.addingTimeInterval(-lifetime), now])
            }

            // 4. Global window for every kind WITHOUT an override.
            if let lifetime = policy.global.lifetime {
                let overridden = policy.perKind.keys.map(\.rawValue)
                var predicate =
                    "isPinned = 0 AND isSnippet = 0 AND id NOT IN (SELECT clipID FROM clip_board) AND createdAt <= ?"
                    + " AND " + BareJWTLifetime.isNotRunningSQL
                var arguments: [any DatabaseValueConvertible] = [
                    now.addingTimeInterval(-lifetime), now
                ]
                if !overridden.isEmpty {
                    let placeholders = Array(repeating: "?", count: overridden.count)
                        .joined(separator: ",")
                    predicate += " AND kind NOT IN (\(placeholders))"
                    arguments.append(contentsOf: overridden.sorted())
                }
                partial.byGlobalWindow = try purge(
                    where: predicate, arguments: StatementArguments(arguments))
            }

            return (partial, candidates)
        }

        // Blobs are files, not rows — they are cleaned OUTSIDE the write
        // transaction, precisely (only the deleted rows' hashes, each
        // ref-checked), mirroring the per-row `delete(id:)` path.
        var summary = purged
        summary.orphanedBlobsRemoved = try await store.removeBlobsIfOrphaned(blobCandidates)
        try await store.logPurge(summary, at: now)
        return summary
    }
}

extension GRDBClipboardStore {
    /// How many blob hashes one orphan lookup binds at a time. Far below every
    /// SQLite build's ceiling (999 on the oldest, 32766 since 3.32) with room
    /// for the statement's other bindings — the candidate set is unbounded, so
    /// this cannot be "however many there are".
    static let orphanLookupChunkSize = 500

    /// Deletes the given candidate blob hashes — the hashes of rows a mass
    /// delete just removed — when no surviving row still references them.
    /// Content-addressed blobs are shared, so each candidate is ref-checked
    /// before its file goes; a blob still referenced is never deleted. The
    /// precise counterpart to the full-sweep ``removeOrphanedBlobs()``:
    /// O(deleted) instead of O(table + files).
    ///
    /// `chunkSize` is injectable so a test can exercise the multi-chunk path
    /// without seeding tens of thousands of rows; production always takes the
    /// default.
    func removeBlobsIfOrphaned(
        _ candidates: Set<String>, chunkSize: Int = GRDBClipboardStore.orphanLookupChunkSize,
        afterReferenceCheck: @Sendable () async -> Void = {}
    ) async throws -> Int {
        guard !candidates.isEmpty else { return 0 }
        // Callers run this after their delete has committed. Contention (or a
        // suspended/unreadable ledger) must not report that durable delete as
        // failed: keep the bytes for the maintenance sweep instead.
        let ownership: BlobOwnershipLease
        do {
            ownership = try await acquireBlobOwnership()
        } catch let error as CancellationError {
            throw error
        } catch {
            return 0
        }
        defer { ownership.release() }
        return try await removeBlobsIfOrphaned(
            candidates, owning: ownership, chunkSize: chunkSize,
            afterReferenceCheck: afterReferenceCheck)
    }

    /// The caller retains ownership across the reference read and deletion.
    /// Both required maintenance and opportunistic post-commit cleanup share
    /// this implementation; neither may delete bytes without a live token.
    func removeBlobsIfOrphaned(
        _ candidates: Set<String>, owning ownership: BlobOwnershipLease,
        chunkSize: Int = GRDBClipboardStore.orphanLookupChunkSize,
        afterReferenceCheck: @Sendable () async -> Void = {}
    ) async throws -> Int {
        defer { withExtendedLifetime(ownership) {} }
        // One query per CHUNK, not one per candidate: a purge of a few hundred
        // image clips issued a few hundred COUNT(*) round trips to learn which
        // of their blobs nobody else references.
        //
        // Chunked because the candidate set is unbounded — a retention sweep or
        // "Clear Sensitive" over a long history can hand this thousands of
        // distinct hashes, and one bind variable each would blow SQLite's
        // limit. That failure would land at the worst possible moment: the rows
        // are ALREADY deleted by the time this runs, so a throw here strands
        // the blobs on disk and takes the purge log down with it.
        //
        // 500 is far below every SQLite build's ceiling (999 on the oldest,
        // 32766 since 3.32) with room for the statement's other bindings, and
        // still turns thousands of round trips into a handful.
        let orphaned = try await writer.read { db -> Set<String> in
            var stillReferenced = Set<String>()
            for chunk in Array(candidates).chunked(into: chunkSize) {
                let placeholders = Array(repeating: "?", count: chunk.count)
                    .joined(separator: ",")
                stillReferenced.formUnion(
                    try String.fetchSet(
                        db,
                        sql: "SELECT DISTINCT contentBlobHash FROM clip "
                            + "WHERE contentBlobHash IN (\(placeholders))",
                        arguments: StatementArguments(chunk)))
            }
            return candidates.subtracting(stillReferenced)
        }
        await afterReferenceCheck()
        try Task.checkCancellation()
        for hash in orphaned {
            blobsForMaintenance.delete(hash: hash)
        }
        return orphaned.count
    }

    /// Full-sweep fallback: deletes every blob file no row references. The
    /// steady-state mass-delete paths (retention purge, panic delete) use
    /// the precise ``removeBlobsIfOrphaned(_:)`` instead; keep this as the
    /// explicit garbage-collection entry point for repair/maintenance.
    ///
    /// `olderThan` is an optional retention preference. Safety comes from the
    /// lease shared with every row-adoption path, including old-file re-adoption.
    @discardableResult
    public func removeOrphanedBlobs(olderThan cutoff: Date? = nil) async throws -> Int {
        try await removeOrphanedBlobs(olderThan: cutoff, afterReferenceCheck: {})
    }

    func removeOrphanedBlobs(
        olderThan cutoff: Date?, afterReferenceCheck: @Sendable () async -> Void
    ) async throws -> Int {
        let ownership = try await acquireBlobOwnership()
        defer { ownership.release() }
        let referenced = try await writer.read { db in
            try String.fetchSet(
                db,
                sql: "SELECT DISTINCT contentBlobHash FROM clip WHERE contentBlobHash IS NOT NULL"
            )
        }
        await afterReferenceCheck()
        try Task.checkCancellation()
        return blobsForMaintenance.removeAll(except: referenced, olderThan: cutoff)
    }

    /// Appends one purge run to the log (Privacy Center counters).
    func logPurge(_ summary: PurgeSummary, at date: Date) async throws {
        let encoded = try JSONEncoder().encode(summary)
        guard let payload = String(bytes: encoded, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try await writer.write { db in
            try db.execute(
                sql: "INSERT INTO purge_log (runAt, totalRowsPurged, summary) VALUES (?, ?, ?)",
                arguments: [date, summary.totalRowsPurged, payload])
        }
    }

    /// Total purged items since a date — the Privacy Center counter.
    public func purgedItemCount(since date: Date) async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(SUM(totalRowsPurged), 0) FROM purge_log WHERE runAt >= ?",
                arguments: [date]) ?? 0
        }
    }
}

/// Splits a collection into fixed-size slices. Used to keep a bound-variable
/// list inside SQLite's limit; `size` is clamped so a nonsensical value cannot
/// produce an empty stride and spin forever.
extension Array {
    func chunked(into size: Int) -> [[Element]] {
        let step = Swift.max(1, size)
        return stride(from: 0, to: count, by: step).map {
            Array(self[$0..<Swift.min($0 + step, count)])
        }
    }
}
