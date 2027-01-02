import Darwin
import Foundation
import GRDB

extension ArchivedStoreRecovery {
    /// Result of merging an archived store into the live store. Counts only —
    /// never carries clipboard content or filesystem paths.
    public struct MergeSummary: Sendable, Equatable {
        public var insertedClips: Int
        public var skippedDuplicates: Int
        public var boardsCreated: Int
        public var membershipsAdded: Int
        public var skippedSensitive: Int
        public var missingBlobs: Int
        /// Blobs that no reachable key opened, or that could not be read. They keep
        /// the archive from being retired.
        public var damagedBlobs: Int
        /// Clips with a text, title, keyword, snippet status, pin or board that stayed
        /// only in the archive. They keep it from being retired too.
        public var clipsLeft: Int
        public var savedFiltersAdded: Int
        public var recipesAdded: Int
        /// False when the current history already had all it could take.
        public var addedAnything: Bool

        public var outcome: MergeOutcome {
            if !addedAnything { return .nothingNew }
            if boardsCreated > 0, isComplete {
                return .addedClipsAndBoards(clips: insertedClips, boards: boardsCreated)
            }
            return insertedClips == 0 ? .updatedHistory : .addedClips(insertedClips)
        }

        /// False when the archive had something that did not come across.
        public var isComplete: Bool { missingBlobs + damagedBlobs + clipsLeft == 0 }
    }

    /// What to tell the person the merge did.
    public enum MergeOutcome: Sendable, Equatable {
        case nothingNew
        /// No new clip: only pins, boards, titles, images, filters or recipes.
        case updatedHistory
        case addedClips(Int)
        case addedClipsAndBoards(clips: Int, boards: Int)
    }

    private struct ExtractedArchive {
        let clips: [ClipRow]
        let boards: [BoardArchiveRow]
        let memberships: [BoardMembershipRow]
        let definitions: StoreSnapshotMerge.SavedDefinitions
    }

    private enum BlobTransferStatus {
        case ok
        /// The archive does not have it.
        case missing
        /// The archive has it, but it can't be read with the keys in reach.
        case unrecovered
    }

    private struct PreparedClips {
        let clips: [ClipRow]
        var blobs: [BlobTransferStatus] = []
        /// Hashes whose file came from the archive, because none here opened.
        var copiedBlobs: [String] = []

        func count(_ status: BlobTransferStatus) -> Int { blobs.count { $0 == status } }
    }

    // swiftlint:disable function_parameter_count
    /// Read-only preview of merging `archive` into `store`, predicting duplicates
    /// and which newly inserted clips `RetentionEngine.runPurge` would delete.
    public static func inspectMerge(
        archive: RecoverableStoreArchive,
        in directory: URL,
        into store: GRDBClipboardStore,
        policy: RetentionPolicy,
        now: Date = .now,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) async throws -> GanchoArchive.RestoreInspection {
        try await inspectMerge(
            archive: archive, in: directory, into: store, policy: policy, now: now,
            keychain: keychain, expectedCipherMajor: expectedCipherMajor,
            tryingRawForm: GRDBClipboardStore.rawKeyAdoptionEnabled())
    }

    static func inspectMerge(
        archive: RecoverableStoreArchive,
        in directory: URL,
        into store: GRDBClipboardStore,
        policy: RetentionPolicy,
        now: Date,
        keychain: KeychainPassphraseStore,
        expectedCipherMajor: Int,
        tryingRawForm: Bool
    ) async throws -> GanchoArchive.RestoreInspection {
        let lease = try acquireSharedMergeLease(in: directory)
        defer { lease.release() }
        let archiveURL = try validateMergeTarget(archive, in: directory)
        let extracted = try extractArchive(
            at: archiveURL, keychain: keychain, expectedCipherMajor: expectedCipherMajor,
            tryingRawForm: tryingRawForm)
        let inspected = try await StoreSnapshotMerge.inspect(
            clips: extracted.clips, boards: extracted.boards, memberships: extracted.memberships,
            archiveVersion: GanchoArchive.currentVersion, into: store, policy: policy, now: now,
            carryingAllCuration: true)
        return inspected.inspection
    }

    /// Transactionally merges clips, boards, memberships, and re-sealed blobs
    /// from an archived store into the live store, then retires the archive to
    /// `.merged-archive-*`. Saved filters and recipes come too; sync state,
    /// tombstones, search history, usage counts, and MCP logs do not.
    @discardableResult
    public static func merge(
        archive: RecoverableStoreArchive,
        in directory: URL,
        into store: GRDBClipboardStore,
        protection: GanchoArchive.RestoreProtection = .none,
        policy: RetentionPolicy,
        now: Date = .now,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) async throws -> MergeSummary {
        try await merge(
            archive: archive, in: directory, into: store, protection: protection,
            policy: policy, now: now, keychain: keychain,
            expectedCipherMajor: expectedCipherMajor,
            tryingRawForm: GRDBClipboardStore.rawKeyAdoptionEnabled(),
            beforeCommit: {})
    }

    @discardableResult
    static func merge(
        archive: RecoverableStoreArchive,
        in directory: URL,
        into store: GRDBClipboardStore,
        protection: GanchoArchive.RestoreProtection = .none,
        policy: RetentionPolicy,
        now: Date = .now,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion,
        tryingRawForm: Bool = GRDBClipboardStore.rawKeyAdoptionEnabled(),
        beforeCommit: @Sendable () throws -> Void = {}
    ) async throws -> MergeSummary {
        // swiftlint:enable function_parameter_count
        let lease = try acquireSharedMergeLease(in: directory)
        defer { lease.release() }
        let archiveURL = try validateMergeTarget(archive, in: directory)
        let extracted = try extractArchive(
            at: archiveURL, keychain: keychain, expectedCipherMajor: expectedCipherMajor,
            tryingRawForm: tryingRawForm)

        let (filteredClips, skippedSensitive) = filterExpiredSensitive(
            extracted, policy: policy, now: now)

        let referencedHashes = Set(filteredClips.compactMap(\.contentBlobHash))
        let ownership =
            referencedHashes.isEmpty ? nil : try await store.acquireBlobOwnership()
        defer { ownership?.release() }

        let prepared = try transferBlobs(
            for: filteredClips, from: archiveURL, keys: reachableKeys(from: keychain).map(\.1),
            into: store)

        let mergeOptions = try await StoreSnapshotMerge.options(
            for: protection, clips: prepared.clips, boards: extracted.boards,
            memberships: extracted.memberships, into: store, policy: policy, now: now,
            carryingAllCuration: true)

        try Task.checkCancellation()
        try beforeCommit()

        let merged = try await StoreSnapshotMerge.merge(
            clips: prepared.clips, boards: extracted.boards, memberships: extracted.memberships,
            definitions: extracted.definitions, into: store, options: mergeOptions, now: now)

        // Retiring starts the countdown to deletion, so an archive that still
        // holds something waits for the person to merge again or delete it.
        if prepared.count(.unrecovered) == 0, merged.clipsLeft == 0 {
            await retire(archiveURL, in: directory, mergedInto: store)
        }
        let repairedFile = await isAnyInUse(prepared.copiedBlobs, in: store)
        return MergeSummary(
            insertedClips: merged.inserted,
            skippedDuplicates: merged.skippedDuplicates,
            boardsCreated: merged.boardsCreated,
            membershipsAdded: merged.membershipsAdded,
            skippedSensitive: skippedSensitive,
            missingBlobs: prepared.count(.missing),
            damagedBlobs: prepared.count(.unrecovered),
            clipsLeft: merged.clipsLeft,
            savedFiltersAdded: merged.savedFiltersAdded,
            recipesAdded: merged.recipesAdded,
            addedAnything: merged.changedStore || repairedFile)
    }

    // MARK: - Helpers

    /// Putting back a file for a clip already here changes no row. The merge is
    /// committed by now, so a failed read must not report it as failed.
    private static func isAnyInUse(_ hashes: [String], in store: GRDBClipboardStore) async -> Bool {
        guard !hashes.isEmpty else { return false }
        let isInUse = try? await store.writer.read { db in
            try hashes.contains {
                try ClipRow.filter(Column("contentBlobHash") == $0).fetchCount(db) > 0
            }
        }
        return isInUse ?? true
    }

    /// Starts the archive's 30 days, once the merge would survive a power loss:
    /// a WAL commit alone may not. If any step fails the archive keeps its name,
    /// and merging it again finds every clip already here.
    private static func retire(
        _ archiveURL: URL, in directory: URL, mergedInto store: GRDBClipboardStore
    ) async {
        do {
            _ = try await store.writer.writeWithoutTransaction { db in
                try db.checkpoint(.full)
            }
            try AtomicFileReplace.renameItem(
                archiveURL,
                to: directory.appendingPathComponent(
                    mergedArchivePrefix + uniqueSuffix(), isDirectory: true))
            try StoreGenerationRecovery.synchronizeDirectory(directory)
        } catch {}
    }

    private static func acquireSharedMergeLease(in directory: URL) throws -> StoreGenerationLease {
        do {
            return try StoreGenerationLease(in: directory, exclusive: false)
        } catch StoreProcessOwnership.Failure.busy {
            throw Failure.recoveryInProgress
        }
    }

    private static func validateMergeTarget(
        _ archive: RecoverableStoreArchive, in directory: URL
    ) throws -> URL {
        try refuseWhileRecoveryPending(in: directory)
        guard isSafeRestorableName(archive.id) else { throw Failure.invalidArchiveName }
        guard !scheduledRestoreNames(in: directory).contains(archive.id) else {
            throw Failure.recoveryInProgress
        }
        let archiveURL = directory.appendingPathComponent(archive.id, isDirectory: true)
        guard
            let values = try? archiveURL.resourceValues(forKeys: [
                .isDirectoryKey, .isSymbolicLinkKey
            ]),
            values.isDirectory == true,
            values.isSymbolicLink != true,
            FileManager.default.fileExists(
                atPath: archiveURL.appendingPathComponent(GRDBClipboardStore.databaseFilename).path)
        else {
            throw Failure.archiveMissing
        }
        return archiveURL
    }

    private static func extractArchive(
        at archiveURL: URL,
        keychain: KeychainPassphraseStore,
        expectedCipherMajor: Int,
        tryingRawForm: Bool
    ) throws -> ExtractedArchive {
        let keys = reachableKeys(from: keychain)
        guard !keys.isEmpty else { throw Failure.archiveUnreadable }
        sweepAbandonedProbeCopies()

        // Always copy into an isolated locked temp folder so WAL frames replay
        // and older schemas migrate cleanly without mutating the archive on disk.
        return try withProbeFolder { folder in
            let manager = FileManager.default
            for name in ["gancho.sqlite", "gancho.sqlite-wal", "gancho.sqlite-shm"] {
                let src = archiveURL.appendingPathComponent(name)
                guard manager.fileExists(atPath: src.path) else { continue }
                try manager.copyItem(at: src, to: folder.appendingPathComponent(name))
            }
            let copyPath = folder.appendingPathComponent(GRDBClipboardStore.databaseFilename).path
            let queue = try openMigratedArchive(
                at: copyPath, keys: keys, expectedCipherMajor: expectedCipherMajor,
                tryingRawForm: tryingRawForm)
            return try queue.read { db in
                let clips = try ClipRow.order(Column("createdAt").asc).fetchAll(db)
                let boards = try BoardArchiveRow.fetchAll(db)
                let memberships = try BoardMembershipRow.fetchAll(
                    db, clipIDs: Set(clips.map(\.id)), boardIDs: Set(boards.map(\.id)))
                return ExtractedArchive(
                    clips: clips, boards: boards, memberships: memberships,
                    definitions: try StoreSnapshotMerge.SavedDefinitions(in: db))
            }
        }
    }

    private static func openMigratedArchive(
        at dbPath: String,
        keys: [(RecoverableStoreArchive.KeySource, String)],
        expectedCipherMajor: Int,
        tryingRawForm: Bool
    ) throws -> DatabaseQueue {
        var cipherFailure: (any Error)?
        for (_, passphrase) in keys {
            var candidates = [passphrase]
            #if SQLITE_HAS_CODEC
                if tryingRawForm, let raw = GRDBClipboardStore.rawKeyLiteral(for: passphrase) {
                    candidates.append(raw)
                }
            #endif
            for candidate in candidates {
                var configuration = Configuration()
                configuration.readonly = false
                #if SQLITE_HAS_CODEC
                    configuration.prepareDatabase { db in
                        try SQLCipherKeying.configure(
                            db, key: candidate, expectedMajor: expectedCipherMajor)
                    }
                #endif
                let queue: DatabaseQueue
                do {
                    queue = try DatabaseQueue(path: dbPath, configuration: configuration)
                    _ = try queue.read { db in
                        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master")
                    }
                } catch let error as SQLCipherKeying.Failure {
                    cipherFailure = error
                    continue
                } catch {
                    if !GRDBClipboardStore.isDecryptionFailure(error) {
                        throw error
                    }
                    continue
                }
                try GanchoDatabaseMigrator.make().migrate(queue)
                return queue
            }
        }
        if let cipherFailure { throw cipherFailure }
        throw Failure.archiveUnreadable
    }

    private static func filterExpiredSensitive(
        _ archive: ExtractedArchive, policy: RetentionPolicy, now: Date
    ) -> (surviving: [ClipRow], skippedSensitive: Int) {
        let canonicalID = StoreSnapshotMerge.canonicalID
        let boardIDs = Set(archive.boards.map { canonicalID($0.id) })
        let inBoard = Set(
            archive.memberships.filter { boardIDs.contains(canonicalID($0.boardID)) }
                .map { canonicalID($0.clipID) })
        var surviving: [ClipRow] = []
        surviving.reserveCapacity(archive.clips.count)
        var skipped = 0
        for row in archive.clips {
            let reason = policy.purgeReason(
                kind: ClipContentKind(rawValue: row.kind),
                createdAt: row.createdAt,
                expiresAt: row.expiresAt,
                isPinned: row.isPinned,
                isSnippet: row.isSnippet,
                isSensitive: row.isSensitive,
                isInBoard: inBoard.contains(canonicalID(row.id)),
                now: now)
            if row.isSensitive && reason != nil {
                skipped += 1
            } else {
                surviving.append(row)
            }
        }
        return (surviving, skipped)
    }

    /// Copies the archive's blobs into the store, sealed under its key, and leaves
    /// out the clips whose blob did not come: beside a blob, `contentText` is only
    /// recognized text, never another form of the clip. A failed write stops the
    /// merge, since skipping it would lose a clip the archive still has.
    private static func transferBlobs(
        for clips: [ClipRow], from archiveURL: URL, keys: [String], into store: GRDBClipboardStore
    ) throws -> PreparedClips {
        let hashes = Set(clips.compactMap(\.contentBlobHash))
        guard !hashes.isEmpty else { return PreparedClips(clips: clips) }

        let folder = archiveURL.appendingPathComponent("blobs", isDirectory: true)
        #if SQLITE_HAS_CODEC
            // Every key: a reset can leave blobs sealed under an earlier one. The
            // passphrase, never its raw-key literal, derives the blob key.
            let sources = keys.map {
                BlobStore(
                    directory: folder, encryptionKeyData: BlobStore.encryptionKeyData(for: $0))
            }
        #else
            let sources = [BlobStore(directory: folder)]
        #endif
        let target = store.blobsForMaintenance

        var statuses: [String: BlobTransferStatus] = [:]
        var copied: [String] = []
        for hash in hashes.sorted() {
            try Task.checkCancellation()
            try autoreleasepool {
                // The store comes first: a picture it already has needs no archive.
                var (status, plaintext) = readBlob(hash, in: folder, from: [target])
                let cameFromArchive = plaintext == nil
                if cameFromArchive {
                    (status, plaintext) = readBlob(hash, in: folder, from: sources)
                    if plaintext != nil { copied.append(hash) }
                }
                statuses[hash] = status
                guard cameFromArchive, let plaintext else { return }
                try target.write(plaintext)
                let written = try FileHandle(
                    forWritingTo: target.directory.appendingPathComponent(hash))
                defer { try? written.close() }
                try written.synchronize()
            }
        }
        // Even with nothing copied: an interrupted merge can leave a blob unsynced here.
        if statuses.values.contains(.ok) {
            try StoreGenerationRecovery.synchronizeDirectory(target.directory)
        }

        return PreparedClips(
            clips: clips.filter { $0.contentBlobHash.map { statuses[$0] == .ok } ?? true },
            blobs: Array(statuses.values), copiedBlobs: copied)
    }

    /// The verified plaintext, only when the status is `.ok`.
    private static func readBlob(
        _ hash: String, in folder: URL, from sources: [BlobStore]
    ) -> (BlobTransferStatus, Data?) {
        // Not a hash, so it names no file.
        guard GanchoArchive.isLowercaseSHA256(hash) else { return (.missing, nil) }
        for source in sources {
            if let plaintext = try? source.read(hash: hash),
                GanchoArchive.sha256(plaintext) == hash
            {
                return (.ok, plaintext)
            }
        }
        var info = stat()
        let isAbsent =
            lstat(folder.appendingPathComponent(hash).path, &info) != 0 && errno == ENOENT
        return (isAbsent ? .missing : .unrecovered, nil)
    }
}
