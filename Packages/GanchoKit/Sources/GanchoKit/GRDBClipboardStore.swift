import Foundation
import GRDB

extension GRDBClipboardStore {
    /// Injectable writer for tests (`DatabaseQueue()` in-memory).
    public convenience init(writer: any DatabaseWriter, blobs: BlobStore) {
        self.init(writer: writer, blobs: blobs, generationLease: nil)
    }

    func blobOwnershipDirectory() throws -> URL {
        if let generationLease { return generationLease.directory }
        let path = writer.path
        let memoryURI =
            path.hasPrefix("file:")
            && URLComponents(string: path)?.queryItems?.contains {
                $0.name == "mode" && $0.value == "memory"
            } == true
        if path.isEmpty || path == ":memory:" || memoryURI {
            return blobs.directory.appendingPathComponent("thumbnails", isDirectory: true)
        }
        // File-backed injected facades must use the same root as production,
        // even when they borrow a production pool without its registration.
        guard !path.hasPrefix("file:") else {
            throw StoreProcessOwnership.Failure.malformedMetadata
        }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            .deletingLastPathComponent()
    }

    #if SQLITE_HAS_CODEC
        /// Re-encrypts a pre-encryption plaintext database in place.
        ///
        /// Older installs wrote `gancho.sqlite` unencrypted. On the first launch
        /// of an encrypting build we detect that file by its plaintext SQLite
        /// magic header, export it into a sibling encrypted database with
        /// `sqlcipher_export` (copying every table, index, and FTS row), and swap
        /// it in. No clip is lost. A no-op on a fresh install (no file) or an
        /// already-encrypted store (random header bytes).
        static func encryptPlaintextStoreIfNeeded(
            at path: String,
            passphrase: String,
            expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
        ) throws {
            try SQLCipherKeying.verifyLinkedCipherVersion(expectedMajor: expectedCipherMajor)
            let fileManager = FileManager.default
            let encryptedPath = path + ".encrypting"
            // An earlier swap that stopped after dropping the plaintext file
            // left the finished export behind: publish it instead of starting
            // over with an empty store.
            if !fileManager.fileExists(atPath: path), fileManager.fileExists(atPath: encryptedPath)
            {
                try? fileManager.removeItem(atPath: path + "-wal")
                try? fileManager.removeItem(atPath: path + "-shm")
                PrivateFilePermissions.tightenPrivateFileIfPresent(
                    URL(fileURLWithPath: encryptedPath))
                try fileManager.moveItem(atPath: encryptedPath, toPath: path)
                PrivateFilePermissions.tightenDatabaseFiles(at: path)
                return
            }
            guard fileManager.fileExists(atPath: path) else { return }  // fresh install

            // A plaintext database starts with the 16-byte SQLite magic header;
            // an encrypted one has random bytes there (we keep no plaintext header).
            guard let handle = FileHandle(forReadingAtPath: path) else { return }
            let header = try handle.read(upToCount: 16)
            try handle.close()
            guard header == Data("SQLite format 3\u{0}".utf8) else { return }  // already encrypted

            for suffix in ["", "-wal", "-shm", "-journal"] {
                try? fileManager.removeItem(atPath: encryptedPath + suffix)
            }
            // Pre-create owner-only with O_EXCL | O_NOFOLLOW so ATTACH never
            // follows a pre-existing symlink or leaves a 0644 export file.
            try PrivateFilePermissions.createEmptyPrivateFile(
                at: URL(fileURLWithPath: encryptedPath))
            // Scope the plaintext connection so it closes before the file swap.
            do {
                let plaintext = try DatabaseQueue(path: path)
                try plaintext.inDatabase { db in
                    // Hex key has no quotes; escape defensively all the same.
                    let quotedPath = encryptedPath.replacingOccurrences(of: "'", with: "''")
                    let quotedKey = passphrase.replacingOccurrences(of: "'", with: "''")
                    try db.execute(
                        sql: "ATTACH DATABASE '\(quotedPath)' AS encrypted KEY '\(quotedKey)'")
                    try SQLCipherKeying.configureAttachedExport(
                        db, alias: "encrypted", expectedMajor: expectedCipherMajor)
                    try db.execute(sql: "SELECT sqlcipher_export('encrypted')")
                    try db.execute(sql: "DETACH DATABASE encrypted")
                }
            } catch {
                for suffix in ["", "-wal", "-shm", "-journal"] {
                    try? fileManager.removeItem(atPath: encryptedPath + suffix)
                }
                throw error
            }

            // Drop the old database's WAL/SHM first so they can never pair
            // with the encrypted file, then swap it in with one rename: the
            // plaintext file stays in place until the export replaces it.
            try? fileManager.removeItem(atPath: path + "-wal")
            try? fileManager.removeItem(atPath: path + "-shm")
            try AtomicFileReplace.publish(
                staged: URL(fileURLWithPath: encryptedPath), as: URL(fileURLWithPath: path))
            PrivateFilePermissions.tightenDatabaseFiles(at: path)
        }
    #endif
}

// This class owns the database handle and core query/write surface. Canonical
// migrations and row mappings live in focused sibling files.
/// SQLite-backed source of truth for clip history (GRDB).
///
/// Layout decisions (see docs/ARCHITECTURE.md):
/// - Metadata + full TEXT content live in the `clip` table; binary payloads
///   live on disk via `BlobStore` (the row keeps a content-hash reference).
///   The encrypted production store also encrypts those blob files and cached
///   thumbnails. List queries page metadata only — blobs never ride along.
/// - Schema changes go through `DatabaseMigrator`, versioned from v1.
///   NEVER edit a registered migration; append a new one.
/// - The store never imports CloudKit: sync goes through the `SyncEngine`
///   boundary, fed by the same records.
public final class GRDBClipboardStore: ClipboardStore, ClipImporting {
    /// Internal (not private) so same-module engines (retention, sync feed)
    /// and the test harness can run statements without widening the API.
    let writer: any DatabaseWriter
    private let blobs: BlobStore
    /// Retained for the pool's lifetime so recovery cannot relocate a live generation.
    private let generationLease: StoreGenerationLease?

    /// Maintenance-only blob access for same-module engines (orphan sweeps).
    var blobsForMaintenance: BlobStore { blobs }

    /// Production store at a directory (database + blobs side by side).
    ///
    /// - Parameter passphrase: when non-nil and the build links SQLCipher, the
    ///   whole database — including the FTS5 index — is encrypted at rest with
    ///   this key (see ``KeychainPassphraseStore``). A pre-encryption plaintext
    ///   database is transparently re-encrypted in place before the pool opens.
    ///   When nil (or on a non-SQLCipher build) the store is plaintext — the
    ///   path used by tests and the perf harness.
    public convenience init(directory: URL, passphrase: String? = nil) throws {
        try self.init(
            directory: directory,
            passphrase: passphrase,
            expectedCipherMajor: SQLCipherKeying.expectedMajorVersion)
    }

    convenience init(
        directory: URL,
        passphrase: String?,
        expectedCipherMajor: Int
    ) throws {
        #if SQLITE_HAS_CODEC
            if passphrase != nil {
                try SQLCipherKeying.verifyLinkedCipherVersion(expectedMajor: expectedCipherMajor)
            }
        #endif
        try PrivateFilePermissions.ensurePrivateDirectory(directory)
        let generationLease = try StoreGenerationRecovery.openLease(
            in: directory, checkingPlaintextConversion: passphrase != nil)
        let dbPath = directory.appendingPathComponent("gancho.sqlite").path

        var configuration = Configuration()
        #if os(iOS)
            // iOS terminates an app with 0xDEAD10CC if it holds a SQLite lock
            // while suspended and the database lives in a shared App Group
            // container. GRDB releases locks across suspension when this flag is
            // set AND the app posts `DatabaseSuspension` notifications on the
            // background/foreground boundary. No-op on macOS (nothing suspends).
            configuration.observesSuspensionNotifications = true
        #endif
        // Interactive reads fan out — list page + thumbnail decrypts + search
        // + the sync feed — and GRDB's default reader cap (5) lets one slow
        // reader head-of-line-block the rest. 8 matches that fan-out without
        // over-provisioning (each reader is a connection + page cache). Heavy
        // scans stay off the interactive budget by their own bounds: regex
        // sweeps have an explicit candidate ceiling and exports stream through
        // a single read.
        configuration.maximumReaderCount = 8
        // The store is opened by several PROCESSES, not just several readers:
        // on iOS the app, the keyboard, the widget and the share extension all
        // open the same App Group database, and on macOS the app and the
        // Homebrew CLI do. GRDB's default is to fail a write immediately on
        // SQLITE_BUSY, which across processes means a capture or an edit is
        // simply lost when two of them write at once. Waiting briefly is what
        // the raw-key path already does; this makes it the rule rather than the
        // exception.
        configuration.busyMode = .timeout(2)
        let blobEncryptionKeyData: Data?
        #if SQLITE_HAS_CODEC
            if let passphrase {
                try Self.encryptPlaintextStoreIfNeeded(
                    at: dbPath, passphrase: passphrase,
                    expectedCipherMajor: expectedCipherMajor)
                configuration.prepareDatabase { db in
                    try SQLCipherKeying.configure(
                        db, key: passphrase, expectedMajor: expectedCipherMajor)
                }
                blobEncryptionKeyData = BlobStore.encryptionKeyData(for: passphrase)
            } else {
                configuration.prepareDatabase { db in
                    try SQLiteHygiene.configure(db)
                }
                blobEncryptionKeyData = nil
            }
        #else
            configuration.prepareDatabase { db in
                try SQLiteHygiene.configure(db)
            }
            blobEncryptionKeyData = nil
        #endif

        // Actual writer/reader/snapshot connections retain the generation.
        // Closed GRDB configuration/watchdog objects must not over-pin it.
        generationLease.prepare(&configuration)
        // Ensure the main DB file is 0600 before SQLite opens it so newly
        // created -wal/-shm sidecars inherit owner-only permissions.
        if FileManager.default.fileExists(atPath: dbPath) {
            PrivateFilePermissions.tightenDatabaseFiles(at: dbPath)
        } else {
            do {
                try PrivateFilePermissions.createEmptyPrivateFile(at: URL(fileURLWithPath: dbPath))
            } catch let error as POSIXError where error.code == .EEXIST {
                PrivateFilePermissions.tightenDatabaseFiles(at: dbPath)
            }
        }
        defer { PrivateFilePermissions.tightenStoreFiles(in: directory, dbPath: dbPath) }
        let pool = try DatabasePool(path: dbPath, configuration: configuration)
        try GanchoDatabaseMigrator.make().migrate(pool)
        let blobStore = BlobStore(
            directory: directory.appendingPathComponent("blobs"),
            encryptionKeyData: blobEncryptionKeyData)
        try blobStore.encryptPlaintextFilesIfNeeded()
        try blobStore.hardenPermissionsIfNeeded()
        try generationLease.downgrade()
        self.init(
            writer: pool,
            blobs: blobStore, generationLease: generationLease)
        // NOTE: the cosmetic legacy-preview backfill is deliberately NOT run
        // here — it scanned image rows inside a write transaction on every
        // open, taxing cold launch in the app and every extension. Apps call
        // `backfillLegacyPreviews()` after first render instead.
    }

    /// Preserve database/WAL/SHM and sealed blobs (including thumbnails) as
    /// one resumable generation, outside the live content-addressed namespace.
    static func archiveUnreadableStore(in directory: URL) throws {
        try StoreGenerationRecovery.archive(in: directory, suffix: unreadableStoreArchiveSuffix())
    }

    static func unreadableStoreArchiveSuffix(
        now: Date = Date(), uuid: UUID = UUID()
    ) -> String {
        "\(Int(now.timeIntervalSince1970))-\(uuid.uuidString)"
    }

    /// True when the launch environment opts this process into the raw-key
    /// open path (`GANCHO_RAWKEY_ADOPT=1`; every other value — or absence —
    /// keeps today's derived-key open). Parameterized on the environment so
    /// tests can pin both sides of the gate without mutating the process.
    static func rawKeyAdoptionEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment["GANCHO_RAWKEY_ADOPT"] == "1"
    }

    init(writer: any DatabaseWriter, blobs: BlobStore, generationLease: StoreGenerationLease?) {
        self.writer = writer
        self.blobs = blobs
        self.generationLease = generationLease
    }

    /// Tests call this for in-memory databases; the directory initializer
    /// migrates automatically. GRDB-shaped and NOT part of the frozen client
    /// contract — behind `@_spi(GanchoInternal)` so it leaves the app-facing and
    /// third-party public surface; opt in with `@_spi(GanchoInternal) import`.
    @_spi(GanchoInternal)
    public func migrate() throws {
        try GanchoDatabaseMigrator.make().migrate(writer)
    }

    /// Partial migration for the perf harness (e.g. populate at v1, then
    /// measure the FTS index build that v2 performs over existing rows).
    func migrate(upTo identifier: String) throws {
        try GanchoDatabaseMigrator.make().migrate(writer, upTo: identifier)
    }

    /// Bulk insert in ONE transaction — importers and synthetic fixtures.
    /// Skips dedupe on purpose: imports are presumed pre-deduplicated, and
    /// per-row lookups would turn 100k inserts into minutes.
    public func importBatch(_ entries: [(item: ClipItem, content: ClipContent?)]) async throws {
        let ownership = try await acquireBlobOwnership(adopting: entries.lazy.map { $0.content })
        defer { ownership?.release() }
        var rows: [ClipRow] = []
        rows.reserveCapacity(entries.count)
        for entry in entries {
            rows.append(try insertionRow(entry.item, content: entry.content))
        }
        let finalRows = rows
        try await writer.write { db in
            for row in finalRows {
                try row.insert(db)
            }
        }
    }

    /// Reclaims space after large deletes. Runs on GRDB's writer queue, never
    /// the main thread. Nothing schedules it: only the performance harness
    /// calls it, to measure what a vacuum would cost.
    public func vacuum() async throws {
        try await writer.writeWithoutTransaction { db in
            try db.execute(sql: "VACUUM")
        }
    }

    // MARK: - Search (FTS5)

    /// Full-text search. Exact/fuzzy run on FTS5 (sanitized MATCH, ranked by
    /// BM25); regex scans the text columns with `NSRegularExpression`.
    /// Filters (kind / source app / date) apply to every mode.
    public func search(_ query: ClipSearchQuery, limit: Int = 50) async throws -> [ClipItem] {
        // Contradictory field limits leave nothing to match, not everything.
        if query.metadataOnly, query.bodyOnly { return [] }
        if query.mode == .regex {
            return try await regexSearch(query, limit: limit)
        }
        guard let match = query.ftsMatchExpression() else {
            return try await filterOnlySearch(query, limit: limit)
        }

        return try await writer.read { db in
            var sql = """
                SELECT \(ClipRow.metadataSelectionSQL) FROM clip
                JOIN clip_fts ON clip_fts.rowid = clip.rowid
                WHERE clip_fts MATCH ? AND clip.isArchived = 0
                """
            var arguments: [any DatabaseValueConvertible] = [match]
            Self.appendFilters(for: query, to: &sql, arguments: &arguments)
            sql += " ORDER BY bm25(clip_fts) LIMIT ?"
            arguments.append(limit)
            return try ClipRow.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
                .map(\.item)
        }
    }

    /// Regex mode examines at most this many rows per search. ICU's
    /// `NSRegularExpression` backtracks with no timeout, so a pathological
    /// pattern that matches nothing must not walk the whole table on the
    /// reader queue — the scan is bounded structurally instead.
    static let regexScanCeiling = 5000

    /// Regex mode matches at most this many characters of `contentText` per
    /// row (title/preview always match in full) — a bounded haystack caps the
    /// cost of catastrophic backtracking on a single giant clip.
    static let regexHaystackLimit = 100_000

    /// Regex search is BEST-EFFORT over recent items: the filtered scan stops
    /// after ``regexScanCeiling`` rows (newest first), and each row's
    /// `contentText` is matched only up to ``regexHaystackLimit`` characters.
    /// Both bounds keep a hostile pattern (ReDoS) from wedging the reader
    /// queue; narrowing filters (kind/app/date/board) extend the reach.
    private func regexSearch(_ query: ClipSearchQuery, limit: Int) async throws -> [ClipItem] {
        guard let regex = try? ClipSearchQuery.regularExpression(query.text)
        else { throw ClipSearchError.invalidRegularExpression }

        return try await writer.read { db in
            var sql = "SELECT clip.* FROM clip WHERE clip.isArchived = 0"
            var arguments: [any DatabaseValueConvertible] = []
            Self.appendFilters(for: query, to: &sql, arguments: &arguments)
            sql += " ORDER BY createdAt DESC LIMIT ?"
            arguments.append(Self.regexScanCeiling)

            var results: [ClipItem] = []
            let cursor = try ClipRow.fetchCursor(
                db, sql: sql, arguments: StatementArguments(arguments))
            while let row = try cursor.next(), results.count < limit {
                let content =
                    query.metadataOnly
                    ? "" : String((row.contentText ?? "").prefix(Self.regexHaystackLimit))
                let haystacks =
                    query.bodyOnly ? [content] : [row.title, row.preview, content]
                let matches = haystacks.contains { text in
                    regex.firstMatch(
                        in: text, range: NSRange(text.startIndex..., in: text)) != nil
                }
                if matches {
                    results.append(row.item)
                }
            }
            return results
        }
    }

    // MARK: - ClipboardStore

    @discardableResult
    public func insert(_ item: ClipItem, content: ClipContent?) async throws -> ClipItem {
        let ownership = try await acquireBlobOwnership(adopting: [content])
        defer { ownership?.release() }
        let row = try insertionRow(item, content: content)
        return try await writer.write { db in try Self.insert(row, in: db).item }
    }

    static func insert(_ row: ClipRow, in db: Database) throws -> ClipRow {
        // Keep the original contentHash + sourceDeviceName dedupe contract,
        // including strict NULL equality and unarchiving on a genuine recopy.
        if var existing =
            try ClipRow
            .filter(Column("contentHash") == row.contentHash)
            .filter(Column("sourceDeviceName") == row.sourceDeviceName)
            .fetchOne(db)
        {
            let now = Date()
            existing.lastUsedAt = now
            existing.updatedAt = now
            existing.isArchived = false
            // A genuine recopy is a new capture (see RecopyPolicy).
            let dates = RecopyPolicy.resolve(
                existing: existing.item, incomingCreatedAt: row.createdAt,
                incomingExpiresAt: row.expiresAt, now: now)
            existing.createdAt = dates.createdAt
            existing.expiresAt = dates.expiresAt
            try existing.update(db)
            return existing
        }
        try row.insert(db)
        return row
    }

    public func items(offset: Int, limit: Int) async throws -> [ClipItem] {
        try await writer.read { db in
            try ClipRow
                .select(ClipRow.metadataColumns)
                .filter(Column("isArchived") == false)
                .filter(sql: Self.unexpiredPredicate, arguments: [Date.now])
                // Recency = the clip's last activity: lastUsedAt when it has been
                // re-copied/used, else its createdAt. A freshly captured clip has
                // a nil lastUsedAt, so ordering by lastUsedAt alone (NULLs last in
                // SQLite DESC) would sink new clips below any previously-used one
                // — COALESCE keeps the newest copy on top.
                .order(
                    Column("isPinned").desc,
                    (Column("lastUsedAt") ?? Column("createdAt")).desc
                )
                .limit(limit, offset: offset)
                .fetchAll(db)
                .map(\.item)
        }
    }

    /// Direct metadata lookup for App Entities and other identifier-based
    /// clients. Fetch order from SQLite is undefined, so restore caller order
    /// after the bounded primary-key query.
    public func items(ids: [UUID]) async throws -> [ClipItem] {
        guard !ids.isEmpty else { return [] }
        return try await writer.read { db in
            let rows =
                try ClipRow
                .select(ClipRow.metadataColumns)
                .filter(keys: Set(ids.map(\.uuidString)))
                .filter(Column("isArchived") == false)
                .filter(sql: Self.unexpiredPredicate, arguments: [Date.now])
                .fetchAll(db)
            let itemsByID = Dictionary(uniqueKeysWithValues: rows.map { ($0.item.id, $0.item) })
            return ids.compactMap { itemsByID[$0] }
        }
    }

    /// Recent items for the grouped history browse: pinned first (pins always
    /// sit at the top, even under "All clips"), then by capture time
    /// (`createdAt`) descending so the date buckets of the rest stay contiguous
    /// and the keyboard cursor matches the visual order. Non-archived; paginates
    /// like `items(offset:limit:)`.
    public func recentForBrowse(offset: Int, limit: Int) async throws -> [ClipItem] {
        try await writer.read { db in
            try ClipRow
                .select(ClipRow.metadataColumns)
                .filter(Column("isArchived") == false)
                .filter(sql: Self.unexpiredPredicate, arguments: [Date.now])
                .order(Column("isPinned").desc, Column("createdAt").desc)
                .limit(limit, offset: offset)
                .fetchAll(db)
                .map(\.item)
        }
    }

    /// Recents for "Move pasted item to top": pins keep their capture order and
    /// unpinned rows order by `ClipItem.lastPastedOrCapturedAt`. Two reads so
    /// each half walks its own index (`idx_clip_browse`, `idx_clip_recent_paste`).
    public func recentByLastUse(offset: Int, limit: Int) async throws -> [ClipItem] {
        guard limit > 0 else { return [] }
        let now = Date.now
        return try await writer.read { db in
            let pinnedCount = try Self.pinnedByCapture(now: now).fetchCount(db)
            var rows: [ClipRow] = []
            if offset < pinnedCount {
                rows = try Self.pinnedByCapture(now: now).limit(limit, offset: offset).fetchAll(db)
            }
            let remaining = limit - rows.count
            if remaining > 0 {
                rows += try Self.unpinnedByPaste(now: now)
                    .limit(remaining, offset: max(0, offset - pinnedCount))
                    .fetchAll(db)
            }
            return rows.map(\.item)
        }
    }

    static func pinnedByCapture(now: Date) -> QueryInterfaceRequest<ClipRow> {
        ClipRow
            .select(ClipRow.metadataColumns)
            .filter(Column("isArchived") == false)
            .filter(sql: Self.unexpiredPredicate, arguments: [now])
            .filter(Column("isPinned") == true)
            .order(Column("isPinned").desc, Column("createdAt").desc)
    }

    /// `ClipItem.lastPastedOrCapturedAt` in SQL; multi-argument MAX is NULL
    /// when a clip was never pasted.
    static let pasteOrCaptureSQL = "IFNULL(MAX(lastPastedAt, createdAt), createdAt)"

    static func unpinnedByPaste(now: Date) -> QueryInterfaceRequest<ClipRow> {
        ClipRow
            .select(ClipRow.metadataColumns)
            .filter(Column("isArchived") == false)
            .filter(sql: Self.unexpiredPredicate, arguments: [now])
            .filter(Column("isPinned") == false)
            .order(Column("isPinned").desc, SQL(sql: Self.pasteOrCaptureSQL).sqlExpression.desc)
    }

    /// Visible (non-archived) items — matches what lists show.
    public func count() async throws -> Int {
        try await writer.read { db in
            try ClipRow.filter(Column("isArchived") == false)
                .filter(sql: Self.unexpiredPredicate, arguments: [Date.now])
                .fetchCount(db)
        }
    }

    public func delete(id: UUID) async throws {
        try await delete(id: id, tombstoning: true)
    }

    /// Never tombstones, so the iCloud copy and other devices are untouched.
    public func deleteLocalOnly(id: UUID) async throws {
        try await delete(id: id, tombstoning: false)
    }

    private func delete(id: UUID, tombstoning: Bool) async throws {
        let blobHash = try await writer.write { db -> String? in
            let hash = try ClipRow
                .filter(key: id.uuidString)
                .fetchOne(db)?.contentBlobHash
            // A row that ever reached iCloud keeps a tombstone even with sync
            // off, so re-enabling sync cannot resurrect it from the cloud.
            if tombstoning {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO sync_tombstone (recordID, deletedAt) "
                        + "SELECT id, ? FROM clip WHERE id = ? AND syncSystemFields IS NOT NULL",
                    arguments: [Date.now, id.uuidString])
            }
            try ClipRow.deleteOne(db, key: id.uuidString)
            return hash
        }
        await removeBlobIfOrphaned(blobHash)
    }

    /// Drops a content-addressed blob once its last referencing row is gone.
    ///
    /// Deliberately NOT throwing, and deliberately fail-safe in one direction.
    ///
    /// This runs AFTER the delete transaction has committed, so a throw here
    /// would report a durable deletion as a failure. For `deleteForSync` that
    /// is worse than cosmetic: the caller skips enqueueing the CloudKit
    /// deletion for a row that is already gone locally, which is precisely the
    /// cross-device divergence `ClipDeletionWorkflow` exists to prevent. The
    /// delete's success is defined by the transaction committing; everything
    /// past that point is maintenance.
    ///
    /// When the reference check itself fails we KEEP the bytes. Blob ownership
    /// is coordinated with adoption through a cross-process lease, and an
    /// unprovable orphan must never be removed — a leftover blob is reclaimed
    /// by `removeOrphanedBlobs()` on its next sweep, while bytes deleted in
    /// error are gone.
    func removeBlobIfOrphaned(
        _ hash: String?, afterReferenceCheck: @Sendable () async -> Void = {}
    ) async {
        guard let hash, let ownership = try? await acquireBlobOwnership() else { return }
        defer { ownership.release() }
        let stillReferenced =
            (try? await writer.read { db in
                try ClipRow.filter(Column("contentBlobHash") == hash).fetchCount(db) > 0
            }) ?? true
        await afterReferenceCheck()
        guard !Task.isCancelled else { return }
        if !stillReferenced {
            blobs.delete(hash: hash)
        }
    }

    /// How many sensitive clips are currently held — the honest count behind the
    /// Privacy Center's "Secrets masked" stat (the old proxy counted clips whose
    /// preview literally rendered as the mask string, which under- and over-
    /// counted depending on the secret's shape).
    public func sensitiveCount() async throws -> Int {
        try await writer.read { db in
            // Exclude archived rows like `search` and the other dashboard
            // counters do, so "Secrets masked" agrees with the rest of them.
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM clip WHERE isSensitive = 1 AND isArchived = 0") ?? 0
        }
    }

    /// Removes every sensitive clip immediately ("Clear Sensitive" intent
    /// and panic actions). Returns how many were removed.
    @discardableResult
    public func deleteAllSensitive() async throws -> Int {
        let (removed, blobCandidates) = try await writer.write { db -> (Int, Set<String>) in
            // Capture the doomed rows' blob hashes BEFORE the delete so the
            // cleanup below is precise — O(deleted), not a directory sweep.
            let candidates = try String.fetchSet(
                db,
                sql: "SELECT DISTINCT contentBlobHash FROM clip "
                    + "WHERE isSensitive = 1 AND contentBlobHash IS NOT NULL")
            // Synced rows leave tombstones first so the panic delete also
            // removes the records from iCloud (via the pending-deletion queue)
            // instead of the secrets resurrecting on the next fetch.
            try db.execute(
                sql: "INSERT OR REPLACE INTO sync_tombstone (recordID, deletedAt) "
                    + "SELECT id, ? FROM clip "
                    + "WHERE isSensitive = 1 AND syncSystemFields IS NOT NULL",
                arguments: [Date()])
            try db.execute(sql: "DELETE FROM clip WHERE isSensitive = 1")
            return (db.changesCount, candidates)
        }
        _ = try await removeBlobsIfOrphaned(blobCandidates)
        return removed
    }

    /// Nil for an expired row that retention has not purged yet.
    public func content(for id: UUID) async throws -> ClipContent? {
        let row = try await writer.read { db in
            try ClipRow.filter(key: id.uuidString)
                .filter(sql: Self.unexpiredPredicate, arguments: [Date.now])
                .fetchOne(db)
        }
        guard let row else { return nil }
        return try content(from: row)
    }

    /// Lazy list-row thumbnail BYTES for binary clips; nil for text clips. The
    /// way app/extension readers should load thumbnails — it works for both
    /// plaintext and encrypted stores (decoding the small cached thumbnail,
    /// never the full blob once warmed).
    public func thumbnailData(for id: UUID) async throws -> Data? {
        let blobHash = try await writer.read { db in
            try ClipRow.filter(key: id.uuidString).fetchOne(db)?.contentBlobHash
        }
        guard let blobHash else { return nil }
        return try blobs.thumbnailData(for: blobHash)
    }

    /// Lazy list-row thumbnail FILE URL — for plaintext stores only; nil for
    /// text clips or encrypted stores, whose cache must stay sealed on disk.
    /// Prefer `thumbnailData(for:)` for rendering; this is the file-based path
    /// (and the seal-safety contract: a non-nil URL means the file is plaintext).
    /// Plaintext-only and NOT a client-contract facet requirement — behind
    /// `@_spi(GanchoInternal)` so it stays off the frozen public surface.
    @_spi(GanchoInternal)
    public func thumbnailURL(for id: UUID) async throws -> URL? {
        let blobHash = try await writer.read { db in
            try ClipRow.filter(key: id.uuidString).fetchOne(db)?.contentBlobHash
        }
        guard let blobHash else { return nil }
        return try blobs.thumbnailURL(for: blobHash)
    }

    // MARK: - Export (always available, every tier — no data hostage)

}

extension GRDBClipboardStore {
    /// Total clip rows in the database, including Free-tier `isArchived` rows.
    /// Matches `ArchivedStoreRecovery`'s `clipCount` (`COUNT(*)`) for Replace/Undo comparisons.
    public func totalRowCount() async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip") ?? 0
        }
    }

    /// Decodes only the payload identity captured by the caller's database read.
    /// Content-addressed blobs are never reselected through a later clip lookup.
    func content(from row: ClipRow) throws -> ClipContent? {
        if let blobHash = row.contentBlobHash {
            guard let data = try blobs.read(hash: blobHash) else { return nil }
            return .binary(
                data: data, typeIdentifier: row.contentTypeIdentifier ?? "public.data")
        }
        if row.contentTypeIdentifier == "public.file-url", let text = row.contentText {
            return .fileReferences(text.split(separator: "\n").map(String.init))
        }
        if let text = row.contentText {
            return .text(text)
        }
        return nil
    }
}
