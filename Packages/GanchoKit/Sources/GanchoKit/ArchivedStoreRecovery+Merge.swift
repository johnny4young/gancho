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
        public var damagedBlobs: Int

        public init(
            insertedClips: Int,
            skippedDuplicates: Int,
            boardsCreated: Int,
            membershipsAdded: Int,
            skippedSensitive: Int,
            missingBlobs: Int,
            damagedBlobs: Int
        ) {
            self.insertedClips = insertedClips
            self.skippedDuplicates = skippedDuplicates
            self.boardsCreated = boardsCreated
            self.membershipsAdded = membershipsAdded
            self.skippedSensitive = skippedSensitive
            self.missingBlobs = missingBlobs
            self.damagedBlobs = damagedBlobs
        }
    }

    private struct ExtractedArchive {
        let clips: [ClipRow]
        let boards: [BoardArchiveRow]
        let memberships: [BoardMembershipRow]
        let passphrase: String
    }

    private enum BlobTransferStatus {
        case ok
        case missing
        case damaged
    }

    private struct PreparedMergePayload {
        let clips: [ClipRow]
        let skippedSensitive: Int
        let missingBlobs: Int
        let damagedBlobs: Int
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
            archiveVersion: GanchoArchive.currentVersion, into: store, policy: policy, now: now)
        return inspected.inspection
    }

    /// Transactionally merges clips, boards, memberships, and re-sealed blobs
    /// from an archived store into the live store, then retires the archive to
    /// `.merged-archive-*`. Never imports sync state, tombstones, or MCP logs.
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
            extracted.clips, policy: policy, now: now)

        let referencedHashes = Set(filteredClips.compactMap(\.contentBlobHash))
        let ownership =
            referencedHashes.isEmpty ? nil : try await store.acquireBlobOwnership()
        defer { ownership?.release() }

        let prepared = try transferBlobsAndPrepareRows(
            clips: filteredClips, skippedSensitive: skippedSensitive,
            archiveURL: archiveURL, passphrase: extracted.passphrase, into: store)

        let mergeOptions = try await resolveMergeOptions(
            protection: protection, clips: prepared.clips, boards: extracted.boards,
            memberships: extracted.memberships, into: store, policy: policy, now: now)

        try Task.checkCancellation()
        try beforeCommit()

        let merged = try await StoreSnapshotMerge.merge(
            clips: prepared.clips, boards: extracted.boards, memberships: extracted.memberships,
            into: store, options: mergeOptions, now: now)

        // Fresh suffix epoch starts the 30-day retention clock at merge time.
        let retiredURL = directory.appendingPathComponent(
            mergedArchivePrefix + uniqueSuffix(), isDirectory: true)
        try AtomicFileReplace.renameItem(archiveURL, to: retiredURL)
        try StoreGenerationRecovery.synchronizeDirectory(directory)

        return MergeSummary(
            insertedClips: merged.inserted,
            skippedDuplicates: merged.skippedDuplicates,
            boardsCreated: merged.boardsCreated,
            membershipsAdded: merged.membershipsAdded,
            skippedSensitive: prepared.skippedSensitive,
            missingBlobs: prepared.missingBlobs,
            damagedBlobs: prepared.damagedBlobs)
    }

    // MARK: - Helpers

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
            let (queue, passphrase) = try openMigratedArchive(
                at: copyPath, keys: keys, expectedCipherMajor: expectedCipherMajor,
                tryingRawForm: tryingRawForm)
            return try queue.read { db in
                let clips = try ClipRow.order(Column("createdAt").asc).fetchAll(db)
                let clipIDs = Set(clips.map(\.id))

                let boardRows = try PinboardRow.order(
                    Column("isSystem").desc, Column("sortIndex").asc,
                    Column("createdAt").asc, Column("id").asc
                ).fetchAll(db)
                let boards = boardRows.compactMap { row -> BoardArchiveRow? in
                    let trimmed = row.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !row.isSystem, trimmed.isEmpty { return nil }
                    return BoardArchiveRow(row: row)
                }
                let boardIDs = Set(boards.map(\.id))

                let membershipRows = try Row.fetchAll(
                    db,
                    sql: "SELECT clipID, boardID FROM clip_board ORDER BY clipID ASC, boardID ASC")
                let memberships = membershipRows.compactMap { row -> BoardMembershipRow? in
                    let clipID: String = row["clipID"]
                    let boardID: String = row["boardID"]
                    guard clipIDs.contains(clipID), boardIDs.contains(boardID) else { return nil }
                    return BoardMembershipRow(clipID: clipID, boardID: boardID)
                }
                return ExtractedArchive(
                    clips: clips, boards: boards, memberships: memberships, passphrase: passphrase)
            }
        }
    }

    private static func openMigratedArchive(
        at dbPath: String,
        keys: [(RecoverableStoreArchive.KeySource, String)],
        expectedCipherMajor: Int,
        tryingRawForm: Bool
    ) throws -> (queue: DatabaseQueue, passphrase: String) {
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
                return (queue, passphrase)
            }
        }
        if let cipherFailure { throw cipherFailure }
        throw Failure.archiveUnreadable
    }

    private static func filterExpiredSensitive(
        _ clips: [ClipRow], policy: RetentionPolicy, now: Date
    ) -> (surviving: [ClipRow], skippedSensitive: Int) {
        var surviving: [ClipRow] = []
        surviving.reserveCapacity(clips.count)
        var skipped = 0
        for row in clips {
            let reason = policy.purgeReason(
                kind: ClipContentKind(rawValue: row.kind),
                createdAt: row.createdAt,
                expiresAt: row.expiresAt,
                isPinned: row.isPinned,
                isSnippet: row.isSnippet,
                isSensitive: row.isSensitive,
                isInBoard: false,
                now: now)
            if reason == .sensitive {
                skipped += 1
            } else {
                surviving.append(row)
            }
        }
        return (surviving, skipped)
    }

    private static func transferBlobsAndPrepareRows(
        clips: [ClipRow],
        skippedSensitive: Int,
        archiveURL: URL,
        passphrase: String,
        into store: GRDBClipboardStore
    ) throws -> PreparedMergePayload {
        let uniqueHashes = Set(clips.compactMap(\.contentBlobHash))
        guard !uniqueHashes.isEmpty else {
            return PreparedMergePayload(
                clips: clips, skippedSensitive: skippedSensitive,
                missingBlobs: 0, damagedBlobs: 0)
        }

        // Derive the source blob key from the original passphrase (never rawKeyLiteral).
        let sourceKeyData: Data?
        #if SQLITE_HAS_CODEC
            sourceKeyData = BlobStore.encryptionKeyData(for: passphrase)
        #else
            sourceKeyData = nil
        #endif
        let sourceBlobs = BlobStore(
            directory: archiveURL.appendingPathComponent("blobs", isDirectory: true),
            encryptionKeyData: sourceKeyData)

        var statuses: [String: BlobTransferStatus] = [:]
        statuses.reserveCapacity(uniqueHashes.count)
        var missingCount = 0
        var damagedCount = 0

        for hash in uniqueHashes.sorted() {
            try Task.checkCancellation()
            guard isValidSHA256Hash(hash) else {
                statuses[hash] = .damaged
                damagedCount += 1
                continue
            }
            guard sourceBlobs.contains(hash: hash) else {
                statuses[hash] = .missing
                missingCount += 1
                continue
            }
            do {
                guard let plaintext = try sourceBlobs.read(hash: hash),
                    GanchoArchive.sha256(plaintext) == hash
                else {
                    statuses[hash] = .damaged
                    damagedCount += 1
                    continue
                }
                _ = try store.blobsForMaintenance.write(plaintext)
                statuses[hash] = .ok
            } catch {
                statuses[hash] = .damaged
                damagedCount += 1
            }
        }

        let prepared = sanitizeRows(clips, blobStatuses: statuses)
        return PreparedMergePayload(
            clips: prepared, skippedSensitive: skippedSensitive,
            missingBlobs: missingCount, damagedBlobs: damagedCount)
    }

    private static func sanitizeRows(
        _ clips: [ClipRow], blobStatuses: [String: BlobTransferStatus]
    ) -> [ClipRow] {
        var prepared: [ClipRow] = []
        prepared.reserveCapacity(clips.count)
        for var row in clips {
            if let hash = row.contentBlobHash, blobStatuses[hash] != .ok {
                if row.contentText != nil {
                    row.contentBlobHash = nil
                    prepared.append(row)
                }
                continue
            }
            prepared.append(row)
        }
        return prepared
    }

    // swiftlint:disable:next function_parameter_count
    private static func resolveMergeOptions(
        protection: GanchoArchive.RestoreProtection,
        clips: [ClipRow],
        boards: [BoardArchiveRow],
        memberships: [BoardMembershipRow],
        into store: GRDBClipboardStore,
        policy: RetentionPolicy,
        now: Date
    ) async throws -> StoreSnapshotMerge.Options {
        switch protection {
        case .none:
            return StoreSnapshotMerge.Options()
        case .putAtRiskInBoard(let name):
            let inspected = try await StoreSnapshotMerge.inspect(
                clips: clips, boards: boards, memberships: memberships,
                archiveVersion: GanchoArchive.currentVersion, into: store,
                policy: policy, now: now)
            return StoreSnapshotMerge.Options(
                protectionBoardName: name,
                atRiskClipIDs: inspected.protectableAtRiskClipIDs)
        case .pinAtRisk:
            let inspected = try await StoreSnapshotMerge.inspect(
                clips: clips, boards: boards, memberships: memberships,
                archiveVersion: GanchoArchive.currentVersion, into: store,
                policy: policy, now: now)
            return StoreSnapshotMerge.Options(
                pinAtRiskClipIDs: inspected.protectableAtRiskClipIDs,
                atRiskClipIDs: inspected.protectableAtRiskClipIDs)
        }
    }

    private static func isValidSHA256Hash(_ value: String) -> Bool {
        let bytes = value.utf8
        return bytes.count == 64
            && bytes.allSatisfy { byte in
                (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                    || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
            }
    }
}
