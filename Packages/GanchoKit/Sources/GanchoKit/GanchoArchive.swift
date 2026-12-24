import CryptoKit
import Foundation
import GRDB

/// The portable exit/recovery format: a `.ganchoarchive` directory with a
/// checksummed manifest, the clip rows, and the binary blobs. Never uploaded
/// anywhere by Gancho; it also powers importers, support, and future
/// non-Apple clients. Always available — Free included (no lock-in).
public enum GanchoArchive {
    public static let currentVersion = 2

    public enum ReplacementPolicy: Sendable, Equatable {
        case failIfExists
        /// Callers must obtain the user's replacement decision before selecting
        /// this policy for an existing user-owned archive.
        case replaceExisting
    }

    enum ExportCheckpoint: Sendable, Equatable { case rows, blobs, manifest, promotion }

    public struct Options: Sendable, Equatable {
        /// Drop sensitive clips entirely from the archive.
        public var excludeSensitive: Bool
        /// Metadata only: no content text, no blobs (pins/structure rescue).
        public var metadataOnly: Bool

        public init(excludeSensitive: Bool = true, metadataOnly: Bool = false) {
            self.excludeSensitive = excludeSensitive
            self.metadataOnly = metadataOnly
        }
    }

    public struct Manifest: Sendable, Equatable, Codable {
        public var version: Int
        public var exportedAt: Date
        public var clipCount: Int
        public var boardCount: Int?
        public var membershipCount: Int?
        /// SHA-256 per archive file (clips.json, boards.json, memberships.json, plus each blob).
        public var checksums: [String: String]

        public init(
            version: Int, exportedAt: Date, clipCount: Int,
            boardCount: Int? = nil, membershipCount: Int? = nil,
            checksums: [String: String]
        ) {
            self.version = version
            self.exportedAt = exportedAt
            self.clipCount = clipCount
            self.boardCount = boardCount
            self.membershipCount = membershipCount
            self.checksums = checksums
        }
    }

    public struct RestoreSummary: Sendable, Equatable {
        public var inserted: Int
        public var skippedDuplicates: Int
        public var boardsCreated: Int

        public init(inserted: Int, skippedDuplicates: Int, boardsCreated: Int = 0) {
            self.inserted = inserted
            self.skippedDuplicates = skippedDuplicates
            self.boardsCreated = boardsCreated
        }
    }

    /// Read-only preview of what restoring an archive will insert and which of
    /// its clips, new or already here, the retention policy would purge afterward.
    public struct RestoreInspection: Sendable, Equatable {
        public var archiveVersion: Int
        public var totalClips: Int
        public var newClips: Int
        public var duplicateClips: Int
        /// Total board records declared in the archive (0 for v1 archives).
        public var boardsInArchive: Int
        public var atRiskByWindow: Int
        public var atRiskByExplicitExpiry: Int
        public var atRiskBySensitive: Int

        /// Whether "Keep history forever" also keeps the at-risk clips in view on
        /// Free, which archives what is past its own limits.
        public var foreverKeepsVisibleOnFree: Bool

        /// "Keep history forever" is only worth offering when it would work. With
        /// sync on, another device's own limit still deletes the clips everywhere.
        public func offersKeepForever(tier: UserTier, syncEnabled: Bool) -> Bool {
            !syncEnabled && atRiskByWindow > 0
                && (tier == .pro || foreverKeepsVisibleOnFree)
        }

        public var atRiskProtectable: Int {
            atRiskByWindow + atRiskByExplicitExpiry
        }

        public init(
            archiveVersion: Int,
            totalClips: Int,
            newClips: Int,
            duplicateClips: Int,
            boardsInArchive: Int,
            atRiskByWindow: Int,
            atRiskByExplicitExpiry: Int,
            atRiskBySensitive: Int,
            foreverKeepsVisibleOnFree: Bool = true
        ) {
            self.archiveVersion = archiveVersion
            self.totalClips = totalClips
            self.newClips = newClips
            self.duplicateClips = duplicateClips
            self.boardsInArchive = boardsInArchive
            self.atRiskByWindow = atRiskByWindow
            self.atRiskByExplicitExpiry = atRiskByExplicitExpiry
            self.atRiskBySensitive = atRiskBySensitive
            self.foreverKeepsVisibleOnFree = foreverKeepsVisibleOnFree
        }
    }

    /// How restore protects the archive's clips that would otherwise expire
    /// under the active retention policy, including those already in the store.
    public enum RestoreProtection: Sendable, Equatable {
        case none
        case putAtRiskInBoard(name: String)
        case pinAtRisk
    }

    private struct StreamedSnapshot {
        let clipCount: Int
        let blobs: Set<String>
        let clipsDigest: String
        let boards: [BoardArchiveRow]
        let memberships: [BoardMembershipRow]
    }

    public enum ArchiveError: Error, Equatable {
        case unsupportedVersion(Int)
        case corruptArchive(String)
        case checksumMismatch(String)
    }

    // MARK: - Export

    @discardableResult
    public static func export(
        from store: GRDBClipboardStore, to directory: URL, options: Options = Options(),
        replacement: ReplacementPolicy = .failIfExists
    ) async throws -> Manifest {
        try await export(
            from: store, to: directory, options: options, replacement: replacement,
            checkpoint: { _ in })
    }

    static func export(
        from store: GRDBClipboardStore, to directory: URL, options: Options,
        replacement: ReplacementPolicy,
        checkpoint: @Sendable (ExportCheckpoint) throws -> Void
    ) async throws -> Manifest {
        try AtomicArchivePublication.requirePublishable(directory, replacement: replacement)
        let stage = try AtomicArchivePublication.makeStage(beside: directory)
        defer { try? FileManager.default.removeItem(at: stage) }
        try Task.checkCancellation()
        let manifest = try await exportIntoStage(
            from: store, to: stage, options: options, checkpoint: checkpoint)
        try validateExport(manifest, in: stage)
        try checkpoint(.promotion)
        try Task.checkCancellation()
        try AtomicArchivePublication.publish(stage, as: directory, replacement: replacement)
        return manifest
    }

    private static func exportIntoStage(
        from store: GRDBClipboardStore, to directory: URL, options: Options,
        checkpoint: @Sendable (ExportCheckpoint) throws -> Void
    ) async throws -> Manifest {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]

        // Streamed row by row rather than fetched, filtered and encoded as one
        // array: an export used to hold the entire history in memory twice
        // over — every row WITH its content, and then the encoded JSON of all
        // of them — which is the whole database for anyone with a long one.
        //
        // The bytes are identical to encoding the array. With `.sortedKeys`
        // and no pretty-printing a JSON array is exactly `[`, its elements
        // joined by `,`, and `]`, and `ArchiveStreamingTests` pins that against
        // `encoder.encode(rows)` so the format and its checksum cannot drift.
        //
        // `directory` is the export's private stage, so every file is written
        // in place: nothing in the selected destination changes until the
        // whole stage is promoted, and a failure discards the entire stage.
        let clipsURL = directory.appendingPathComponent("clips.json")
        guard FileManager.default.createFile(atPath: clipsURL.path, contents: nil) else {
            throw ArchiveError.corruptArchive("could not stage the export")
        }

        // Clips, boards, and memberships come from one SQLite read transaction
        // so the exported archive files always describe a single snapshot.
        let snapshot = try await streamSnapshot(
            from: store, to: clipsURL, options: options, encoder: encoder)
        try checkpoint(.rows)
        try Task.checkCancellation()

        let boardsData = try encoder.encode(snapshot.boards)
        try boardsData.write(to: directory.appendingPathComponent("boards.json"))
        let membershipsData = try encoder.encode(snapshot.memberships)
        try membershipsData.write(to: directory.appendingPathComponent("memberships.json"))

        var checksums = [
            "clips.json": snapshot.clipsDigest,
            "boards.json": sha256(boardsData),
            "memberships.json": sha256(membershipsData)
        ]

        if !options.metadataOnly {
            let blobDir = directory.appendingPathComponent("blobs", isDirectory: true)
            try FileManager.default.createDirectory(
                at: blobDir, withIntermediateDirectories: true)
            for hash in snapshot.blobs {
                try Task.checkCancellation()
                guard let data = try store.blobsForMaintenance.read(hash: hash) else {
                    throw ArchiveError.corruptArchive(
                        "source store is missing or has a corrupt referenced blob")
                }
                // One digest serves both the integrity guard and the manifest.
                let digest = sha256(data)
                guard digest == hash else {
                    throw ArchiveError.corruptArchive(
                        "source store is missing or has a corrupt referenced blob")
                }
                try data.write(to: blobDir.appendingPathComponent(hash))
                checksums["blobs/\(hash)"] = digest
            }
        }

        try checkpoint(.blobs)
        try Task.checkCancellation()
        let manifest = Manifest(
            version: currentVersion, exportedAt: .now, clipCount: snapshot.clipCount,
            boardCount: snapshot.boards.count, membershipCount: snapshot.memberships.count,
            checksums: checksums)
        let manifestEncoder = JSONEncoder()
        manifestEncoder.dateEncodingStrategy = .iso8601
        manifestEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try manifestEncoder.encode(manifest)
            .write(to: directory.appendingPathComponent("manifest.json"))
        try checkpoint(.manifest)
        return manifest
    }

    private static func validateExport(_ manifest: Manifest, in directory: URL) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let stored = try decoder.decode(Manifest.self, from: Data(contentsOf: manifestURL))
        guard stored.version == manifest.version, stored.clipCount == manifest.clipCount,
            stored.boardCount == manifest.boardCount,
            stored.membershipCount == manifest.membershipCount,
            stored.checksums == manifest.checksums
        else { throw ArchiveError.corruptArchive("staged manifest does not match the export") }
        for (path, expected) in manifest.checksums {
            guard try fileDigest(directory.appendingPathComponent(path)) == expected else {
                throw ArchiveError.checksumMismatch(path)
            }
        }
    }

    /// Each read returns an autoreleased buffer, so every chunk drains its own
    /// pool: a synchronous loop never reaches the caller's drain and would
    /// otherwise hold the whole file in memory.
    static func fileDigest(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let reachedEnd = try autoreleasepool { () throws -> Bool in
                guard let bytes = try handle.read(upToCount: 64 << 10), !bytes.isEmpty else {
                    return true
                }
                hasher.update(data: bytes)
                return false
            }
            if reachedEnd { break }
        }
        return hex(hasher.finalize())
    }

    // MARK: - Restore (merge with dedupe; transactional rollback)

    @discardableResult
    public static func restore(
        from directory: URL, into store: GRDBClipboardStore
    ) async throws -> RestoreSummary {
        try await restore(
            from: directory, into: store, protection: .none,
            policy: RetentionPolicy(), now: .now, limits: .production)
    }

    @discardableResult
    public static func restore(
        from directory: URL,
        into store: GRDBClipboardStore,
        protection: RestoreProtection,
        policy: RetentionPolicy = RetentionPolicy(),
        now: Date = .now
    ) async throws -> RestoreSummary {
        try await restore(
            from: directory, into: store, protection: protection,
            policy: policy, now: now, limits: .production)
    }

    static func sha256(_ data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    static func hex(_ digest: some Sequence<UInt8>) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Streams every exported clip row to `destination` and captures boards and
    /// memberships inside the same SQLite read transaction so every archive
    /// file reflects one consistent snapshot.
    private static func streamSnapshot(
        from store: GRDBClipboardStore, to destination: URL, options: Options,
        encoder: JSONEncoder
    ) async throws -> StreamedSnapshot {
        try await store.writer.read { db in
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            var hasher = SHA256()
            var count = 0
            var blobs = Set<String>()
            var exportedClipIDs = Set<String>()

            func emit(_ bytes: Data) throws {
                hasher.update(data: bytes)
                try handle.write(contentsOf: bytes)
            }

            try emit(Data("[".utf8))
            let cursor = try ClipRow.order(Column("createdAt").asc).fetchCursor(db)
            while var row = try cursor.next() {
                if options.excludeSensitive, row.requiresProtectedExport { continue }
                if options.metadataOnly {
                    row.contentText = nil
                    row.contentBlobHash = nil
                }
                exportedClipIDs.insert(row.id)
                if let hash = row.contentBlobHash { blobs.insert(hash) }
                if count > 0 { try emit(Data(",".utf8)) }
                try emit(try encoder.encode(row))
                count += 1
            }
            try emit(Data("]".utf8))

            // Leave out sync stubs, not blank-named boards the person made.
            let boardRows = try PinboardRow.filter(
                sql: "NOT (isSystem = 0 AND name = '' AND needsUpload = 0 "
                    + "AND syncSystemFields IS NULL)"
            ).order(
                Column("isSystem").desc, Column("sortIndex").asc,
                Column("createdAt").asc, Column("id").asc
            ).fetchAll(db)
            let boards = boardRows.map(BoardArchiveRow.init(row:))
            let exportedBoardIDs = Set(boards.map(\.id))

            let membershipRows = try Row.fetchAll(
                db,
                sql: "SELECT clipID, boardID FROM clip_board ORDER BY clipID ASC, boardID ASC")
            let memberships = membershipRows.compactMap { row -> BoardMembershipRow? in
                let clipID: String = row["clipID"]
                let boardID: String = row["boardID"]
                guard exportedClipIDs.contains(clipID), exportedBoardIDs.contains(boardID) else {
                    return nil
                }
                return BoardMembershipRow(clipID: clipID, boardID: boardID)
            }

            return StreamedSnapshot(
                clipCount: count,
                blobs: blobs,
                clipsDigest: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
                boards: boards,
                memberships: memberships)
        }
    }
}
