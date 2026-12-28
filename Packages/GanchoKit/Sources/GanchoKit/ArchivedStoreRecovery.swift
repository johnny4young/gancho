import Darwin
import Foundation

/// Metadata describing an archived store directory (`.unreadable-*` or
/// `.replaced-by-restore-*`) that opens with a key reachable in the Keychain.
/// Never carries key material or clipboard content.
public struct RecoverableStoreArchive: Sendable, Equatable, Identifiable {
    public enum KeySource: String, Sendable, Equatable {
        case synchronizable
        case local
    }

    public enum Kind: String, Sendable, Equatable {
        case unreadable
        case replacedByRestore
    }

    public let id: String
    public let url: URL
    public let archivedAt: Date
    public let clipCount: Int
    public let keySource: KeySource
    public let kind: Kind
    public let expiresAt: Date?

    public init(
        id: String, url: URL, archivedAt: Date, clipCount: Int, keySource: KeySource,
        kind: Kind = .unreadable, expiresAt: Date? = nil
    ) {
        self.id = id
        self.url = url
        self.archivedAt = archivedAt
        self.clipCount = clipCount
        self.keySource = keySource
        self.kind = kind
        self.expiresAt = expiresAt
    }
}

/// Discovers and restores `.unreadable-*` store generations archived during
/// earlier key mismatches. Only an explicit `deleteArchivedCopies` deletes
/// them: restoring uses a durable two-phase journal
/// (`.store-restore-in-progress.json`) so an interrupted swap resumes cleanly
/// without splitting SQLite/WAL/blob generations.
public enum ArchivedStoreRecovery {
    public enum Failure: Error, Sendable, Equatable {
        case invalidArchiveName
        case archiveMissing
        case archiveUnreadable
        case recoveryInProgress
    }

    /// Retention window for superseded archived copies before automatic pruning.
    public static let archivedCopyRetentionInterval: TimeInterval = 30 * 86_400

    static let pendingRestoreJournalName = ".pending-restore.json"
    static let inProgressJournalName = ".store-restore-in-progress.json"
    static let claimedRestoreJournalName = ".pending-restore.claimed.json"

    /// The replaced generation plus its sync checkpoints: they describe the old
    /// store, so the restored one starts without them and refetches.
    static let replacedMembers =
        StoreGenerationRecovery.members + [SyncStateStore.filename, SyncStateStore.pollFilename]

    struct PendingRestoreJournal: Codable {
        let archiveName: String
    }

    /// Scans `directory` for `.unreadable-*` and `.replaced-by-restore-*`
    /// archives that open read-only with a reachable Keychain key. Unreadable
    /// archives require at least one clip; replaced backups are returned even
    /// when empty so Undo stays available. Sorted newest first.
    public static func discover(
        in directory: URL,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion,
        expiryFloor: Date? = nil
    ) -> [RecoverableStoreArchive] {
        let manager = FileManager.default
        let recoveryJournal = directory.appendingPathComponent(StoreGenerationRecovery.journalName)
        // Probing an archive mid-swap could create sidecars a move then trips on.
        guard !manager.fileExists(atPath: recoveryJournal.path),
            !hasInterruptedRestore(in: directory),
            let entries = try? manager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [
                    .isDirectoryKey, .isSymbolicLinkKey, .creationDateKey,
                    .contentModificationDateKey
                ],
                options: [])
        else {
            return []
        }

        let keys = reachableKeys(from: keychain)
        guard !keys.isEmpty else { return [] }

        let lostHistory =
            entries.contains { $0.lastPathComponent.hasPrefix(replacedPrefix) }
            ? lastLostHistoryDate(
                among: entries, keys: keys, expectedCipherMajor: expectedCipherMajor) : nil
        let wait = ArchivedCopyExpiryWait(in: directory)
        let found = entries.compactMap { entry in
            discoverEntry(
                entry, keys: keys, expectedCipherMajor: expectedCipherMajor,
                expiryFloor: expiryFloor, lostHistory: lostHistory, wait: wait)
        }
        return found.sorted { $0.archivedAt > $1.archivedAt }
    }

    private static func discoverEntry(
        _ entry: URL,
        keys: [(RecoverableStoreArchive.KeySource, String)],
        expectedCipherMajor: Int,
        expiryFloor: Date?,
        lostHistory: Date?,
        wait: ArchivedCopyExpiryWait
    ) -> RecoverableStoreArchive? {
        let name = entry.lastPathComponent
        let kind: RecoverableStoreArchive.Kind
        if isSafeSiblingName(name, prefix: unreadablePrefix) {
            kind = .unreadable
        } else if isSafeSiblingName(name, prefix: replacedPrefix) {
            kind = .replacedByRestore
        } else {
            return nil
        }
        guard
            let values = try? entry.resourceValues(forKeys: [
                .isDirectoryKey, .isSymbolicLinkKey, .creationDateKey,
                .contentModificationDateKey
            ]),
            values.isDirectory == true,
            values.isSymbolicLink != true,
            let probe = probeArchive(
                at: entry, keys: keys, expectedCipherMajor: expectedCipherMajor),
            kind == .replacedByRestore || probe.clipCount > 0
        else {
            return nil
        }
        let archivedAt =
            values.creationDate ?? values.contentModificationDate ?? Date.distantPast
        let expiresAt =
            kind == .replacedByRestore
            ? archivedCopyExpiryDate(
                forName: name, expiryFloor: expiryFloor, lostHistory: lostHistory
            ).map { wait.removalDate(of: name, expiry: $0) }
            : nil
        return RecoverableStoreArchive(
            id: name,
            url: entry,
            archivedAt: archivedAt,
            clipCount: probe.clipCount,
            keySource: probe.source,
            kind: kind,
            expiresAt: expiresAt)
    }

    /// Schedules an archive to be restored on the next `.owner` store open,
    /// before any `DatabasePool` acquires a shared generation lease.
    public static func scheduleRestore(
        _ archive: RecoverableStoreArchive,
        in directory: URL,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) throws {
        try validateArchive(
            named: archive.id, in: directory, keychain: keychain,
            expectedCipherMajor: expectedCipherMajor)
        try writeJournalAtomically(
            PendingRestoreJournal(archiveName: archive.id),
            named: pendingRestoreJournalName,
            in: directory)
    }

    public static func hasPendingRestore(in directory: URL) -> Bool {
        let manager = FileManager.default
        return manager.fileExists(
            atPath: directory.appendingPathComponent(pendingRestoreJournalName).path)
            || manager.fileExists(
                atPath: directory.appendingPathComponent(claimedRestoreJournalName).path)
            || manager.fileExists(
                atPath: directory.appendingPathComponent(inProgressJournalName).path)
    }

    /// A swap that started and could not finish: every open refuses the store.
    public static func hasInterruptedRestore(in directory: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(inProgressJournalName).path)
    }

    /// Restores an archive under an exclusive generation lease; callers must not
    /// hold an open store. The replaced generation goes to `.replaced-by-restore-*`,
    /// or to `.unreadable-*` when no reachable key opens it.
    /// With `requiringPendingJournal`, returns false without moving anything
    /// unless the pending journal still names this archive once the lease is held.
    @discardableResult
    static func restore(
        archiveNamed name: String,
        into directory: URL,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion,
        requiringPendingJournal: Bool = false,
        afterClaimingJournal: () throws -> Void = {}
    ) throws -> Bool {
        let lease = try StoreGenerationLease(in: directory, exclusive: true)
        defer { withExtendedLifetime(lease) {} }

        let manager = FileManager.default
        if manager.fileExists(
            atPath: directory.appendingPathComponent(StoreGenerationRecovery.journalName).path)
        {
            throw Failure.recoveryInProgress
        }
        if manager.fileExists(atPath: directory.appendingPathComponent(inProgressJournalName).path)
        {
            try resumeInProgressRestore(in: directory)
            return true
        }
        // Until the in-progress journal exists nothing has moved: a failure
        // hands the claim back so the restore stays scheduled.
        var claimed = false
        defer { if claimed { releaseClaimedJournal(in: directory) } }
        if requiringPendingJournal {
            guard claimPendingJournal(naming: name, in: directory) else { return false }
            claimed = true
            try afterClaimingJournal()
        }

        let archiveURL = try validateArchive(
            named: name, in: directory, keychain: keychain,
            expectedCipherMajor: expectedCipherMajor)

        // Only a store that opens can be offered for Undo and expire. One that
        // does not, or that an undo displaced, stays as an archive to merge.
        let isUndo = isSafeSiblingName(name, prefix: replacedPrefix)
        let canUndo =
            !isUndo
            && probeArchive(
                at: directory, keys: reachableKeys(from: keychain),
                expectedCipherMajor: expectedCipherMajor) != nil
        let backupName = (canUndo ? replacedPrefix : unreadablePrefix) + uniqueSuffix()
        let currentMembers = replacedMembers.filter {
            manager.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
        let archiveMembers = StoreGenerationRecovery.members.filter {
            manager.fileExists(atPath: archiveURL.appendingPathComponent($0).path)
        }
        guard archiveMembers.contains(GRDBClipboardStore.databaseFilename) else {
            throw Failure.archiveMissing
        }

        if !currentMembers.isEmpty {
            let backupURL = directory.appendingPathComponent(backupName, isDirectory: true)
            try manager.createDirectory(
                at: backupURL, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }

        // Persist the restore journal durably before moving a single member so
        // a crash mid-swap resumes cleanly on next launch without split WALs.
        let journal = InProgressRestoreJournal(
            archiveName: name,
            backupName: backupName,
            currentMembers: currentMembers,
            archiveMembers: archiveMembers)
        try writeJournalAtomically(journal, named: inProgressJournalName, in: directory)
        if claimed {
            claimed = false
            try? manager.removeItem(
                at: directory.appendingPathComponent(claimedRestoreJournalName))
        }
        try resumeInProgressRestore(in: directory)
        return true
    }

    static func resumeInProgressRestore(in directory: URL) throws {
        let manager = FileManager.default
        let journalURL = directory.appendingPathComponent(inProgressJournalName)
        guard manager.fileExists(atPath: journalURL.path) else { return }
        let journal = try readInProgressJournal(in: directory)
        if journal.undoing == true {
            try rollBack(journal, in: directory, afterMove: { _ in })
            return
        }

        let archiveURL = directory.appendingPathComponent(journal.archiveName, isDirectory: true)
        let backupURL = directory.appendingPathComponent(journal.backupName, isDirectory: true)

        // Phase 1: finish moving any remaining original members into backup.
        for member in journal.currentMembers {
            try moveJournaledMember(
                from: directory.appendingPathComponent(member),
                to: backupURL.appendingPathComponent(member), sourceMayReappear: true)
        }
        if !journal.currentMembers.isEmpty, manager.fileExists(atPath: backupURL.path) {
            try StoreGenerationRecovery.synchronizeDirectory(backupURL)
        }

        // Phase 2: move every archived member into the active store directory.
        for member in journal.archiveMembers {
            try moveJournaledMember(
                from: archiveURL.appendingPathComponent(member),
                to: directory.appendingPathComponent(member), sourceMayReappear: false)
        }

        try StoreGenerationRecovery.synchronizeDirectory(directory)
        // Leftover sync checkpoints belong to an older generation and would
        // block rmdir from cleaning up the retired folder on Undo or re-Replace.
        for syncFile in [SyncStateStore.filename, SyncStateStore.pollFilename] {
            try? manager.removeItem(at: archiveURL.appendingPathComponent(syncFile))
        }
        // Remove the archive directory only if it is now completely empty so
        // non-member files are never deleted.
        _ = Darwin.rmdir(archiveURL.path)
        try manager.removeItem(at: journalURL)
        try StoreGenerationRecovery.synchronizeDirectory(directory)
    }

    // MARK: - Helpers

    static func uniqueSuffix() -> String {
        "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8).lowercased())"
    }

    /// A member is done once its destination exists. Phase 2 refills the store
    /// directory, so only phase 1 may find its source back; anything else on
    /// both or neither side means something wrote into the swap.
    private static func moveJournaledMember(
        from source: URL, to destination: URL, sourceMayReappear: Bool
    ) throws {
        let manager = FileManager.default
        let pending = manager.fileExists(atPath: source.path)
        let done = manager.fileExists(atPath: destination.path)
        if done, !pending || sourceMayReappear { return }
        guard pending, !done else { throw CocoaError(.fileReadCorruptFile) }
        try manager.moveItem(at: source, to: destination)
    }

    static func writeJournalAtomically<T: Encodable>(
        _ payload: T, named name: String, in directory: URL
    ) throws {
        let staged = directory.appendingPathComponent("\(name).\(UUID().uuidString).staged")
        let target = directory.appendingPathComponent(name)
        try JSONEncoder().encode(payload).write(to: staged)
        let handle = try FileHandle(forWritingTo: staged)
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        try AtomicFileReplace.publish(staged: staged, as: target)
        try StoreGenerationRecovery.synchronizeDirectory(directory)
    }

    static func isSafeRestorableName(_ name: String) -> Bool {
        isSafeSiblingName(name, prefix: unreadablePrefix)
            || isSafeSiblingName(name, prefix: replacedPrefix)
    }

    @discardableResult
    private static func validateArchive(
        named name: String,
        in directory: URL,
        keychain: KeychainPassphraseStore,
        expectedCipherMajor: Int
    ) throws -> URL {
        guard isSafeRestorableName(name) else { throw Failure.invalidArchiveName }
        let archiveURL = directory.appendingPathComponent(name, isDirectory: true)
        guard
            let values = try? archiveURL.resourceValues(forKeys: [
                .isDirectoryKey, .isSymbolicLinkKey
            ]),
            values.isDirectory == true,
            values.isSymbolicLink != true
        else {
            throw Failure.archiveMissing
        }
        let keys = reachableKeys(from: keychain)
        guard
            probeArchive(at: archiveURL, keys: keys, expectedCipherMajor: expectedCipherMajor)
                != nil
        else {
            throw Failure.archiveUnreadable
        }
        return archiveURL
    }

    static func reachableKeys(
        from keychain: KeychainPassphraseStore
    ) -> [(RecoverableStoreArchive.KeySource, String)] {
        var result: [(RecoverableStoreArchive.KeySource, String)] = []
        var seen: Set<String> = []
        if let syncKey = try? keychain.readSynchronizableKey(failOnUnavailable: false),
            seen.insert(syncKey).inserted
        {
            result.append((.synchronizable, syncKey))
        }
        if let localKey = try? keychain.readLocalKey(), seen.insert(localKey).inserted {
            result.append((.local, localKey))
        }
        return result
    }

    static func probeArchive(
        at archiveDirectory: URL,
        keys: [(RecoverableStoreArchive.KeySource, String)],
        expectedCipherMajor: Int
    ) -> (source: RecoverableStoreArchive.KeySource, clipCount: Int)? {
        let dbURL = archiveDirectory.appendingPathComponent(GRDBClipboardStore.databaseFilename)
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        for (source, key) in keys {
            if case .opens(let count) = probeKey(
                key, in: archiveDirectory, expectedCipherMajor: expectedCipherMajor)
            {
                return (source, count)
            }
        }
        return nil
    }
}
