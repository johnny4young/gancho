import Darwin
import Foundation
import GRDB

/// Metadata describing an archived `.unreadable-*` store directory that can be
/// opened with a key currently reachable in the Keychain. Never carries key
/// material or clipboard content.
public struct RecoverableStoreArchive: Sendable, Equatable, Identifiable {
    public enum KeySource: String, Sendable, Equatable {
        case synchronizable
        case local
    }

    public let id: String
    public let url: URL
    public let archivedAt: Date
    public let clipCount: Int
    public let keySource: KeySource

    public init(
        id: String, url: URL, archivedAt: Date, clipCount: Int, keySource: KeySource
    ) {
        self.id = id
        self.url = url
        self.archivedAt = archivedAt
        self.clipCount = clipCount
        self.keySource = keySource
    }
}

/// Discovers and restores `.unreadable-*` store generations archived during
/// earlier key mismatches. Never deletes user data: restoring uses a durable
/// two-phase journal (`.store-restore-in-progress.json`) so an interrupted swap
/// resumes cleanly without splitting SQLite/WAL/blob generations.
public enum ArchivedStoreRecovery {
    public enum Failure: Error, Sendable, Equatable {
        case invalidArchiveName
        case archiveMissing
        case archiveUnreadable
        case recoveryInProgress
    }

    static let pendingRestoreJournalName = ".pending-restore.json"
    static let inProgressJournalName = ".store-restore-in-progress.json"

    /// The replaced generation plus its sync checkpoints: they describe the old
    /// store, so the restored one starts without them and refetches.
    private static let replacedMembers =
        StoreGenerationRecovery.members + [SyncStateStore.filename, SyncStateStore.pollFilename]

    private struct PendingRestoreJournal: Codable {
        let archiveName: String
    }

    private struct InProgressRestoreJournal: Codable {
        let archiveName: String
        let backupName: String
        let currentMembers: [String]
        let archiveMembers: [String]
    }

    /// Scans `directory` for `.unreadable-*` archives that open read-only with
    /// a reachable Keychain key and contain at least one clip. Sorted newest
    /// first.
    public static func discover(
        in directory: URL,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) -> [RecoverableStoreArchive] {
        let manager = FileManager.default
        let recoveryJournal = directory.appendingPathComponent(StoreGenerationRecovery.journalName)
        guard !manager.fileExists(atPath: recoveryJournal.path),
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

        var found: [RecoverableStoreArchive] = []
        for entry in entries {
            let name = entry.lastPathComponent
            guard isSafeArchiveName(name),
                let values = try? entry.resourceValues(forKeys: [
                    .isDirectoryKey, .isSymbolicLinkKey, .creationDateKey,
                    .contentModificationDateKey
                ]),
                values.isDirectory == true,
                values.isSymbolicLink != true
            else {
                continue
            }
            guard
                let probe = probeArchive(
                    at: entry, keys: keys, expectedCipherMajor: expectedCipherMajor),
                probe.clipCount > 0
            else {
                continue
            }
            let archivedAt =
                values.creationDate ?? values.contentModificationDate ?? Date.distantPast
            found.append(
                RecoverableStoreArchive(
                    id: name,
                    url: entry,
                    archivedAt: archivedAt,
                    clipCount: probe.clipCount,
                    keySource: probe.source))
        }
        return found.sorted { $0.archivedAt > $1.archivedAt }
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
                atPath: directory.appendingPathComponent(inProgressJournalName).path)
    }

    /// A swap that started and could not finish: every open refuses the store.
    public static func hasInterruptedRestore(in directory: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(inProgressJournalName).path)
    }

    /// Executes an interrupted or pending restore journal if present. Intended
    /// to run inside `.owner` bootstrap before the active database is opened.
    @discardableResult
    public static func applyPendingRestoreIfNeeded(
        in directory: URL,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) throws -> Bool {
        let manager = FileManager.default
        let inProgressURL = directory.appendingPathComponent(inProgressJournalName)
        if manager.fileExists(atPath: inProgressURL.path) {
            let lease = try StoreGenerationLease(in: directory, exclusive: true)
            defer { withExtendedLifetime(lease) {} }
            try resumeInProgressRestore(in: directory)
            try? manager.removeItem(at: directory.appendingPathComponent(pendingRestoreJournalName))
            try? StoreGenerationRecovery.synchronizeDirectory(directory)
            return true
        }

        let journalURL = directory.appendingPathComponent(pendingRestoreJournalName)
        guard manager.fileExists(atPath: journalURL.path) else { return false }
        let archiveName: String
        do {
            let data = try Data(contentsOf: journalURL)
            archiveName = try JSONDecoder().decode(PendingRestoreJournal.self, from: data)
                .archiveName
        } catch is DecodingError {
            try? manager.removeItem(at: journalURL)
            return false
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {
            try? manager.removeItem(at: journalURL)
            return false
        }

        do {
            try restore(
                archiveNamed: archiveName, into: directory, keychain: keychain,
                expectedCipherMajor: expectedCipherMajor)
        } catch Failure.archiveUnreadable where reachableKeys(from: keychain).isEmpty {
            return false  // Keychain not ready yet: retry on the next launch.
        } catch Failure.invalidArchiveName, Failure.archiveMissing, Failure.archiveUnreadable {
            try? manager.removeItem(at: journalURL)
            return false
        }
        try? manager.removeItem(at: journalURL)
        try? StoreGenerationRecovery.synchronizeDirectory(directory)
        return true
    }

    /// Restores an archive under an exclusive generation lease; callers must not
    /// hold an open store. The replaced generation goes to `.replaced-by-restore-*`.
    static func restore(
        archiveNamed name: String,
        into directory: URL,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) throws {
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
            return
        }

        let archiveURL = try validateArchive(
            named: name, in: directory, keychain: keychain,
            expectedCipherMajor: expectedCipherMajor)

        let suffix =
            "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8).lowercased())"
        let backupName = ".replaced-by-restore-\(suffix)"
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
        try resumeInProgressRestore(in: directory)
    }

    private static func resumeInProgressRestore(in directory: URL) throws {
        let manager = FileManager.default
        let journalURL = directory.appendingPathComponent(inProgressJournalName)
        guard manager.fileExists(atPath: journalURL.path) else { return }
        let data = try Data(contentsOf: journalURL)
        let journal = try JSONDecoder().decode(InProgressRestoreJournal.self, from: data)
        guard isSafeArchiveName(journal.archiveName),
            journal.backupName.hasPrefix(".replaced-by-restore-"),
            !journal.backupName.contains("/"),
            !journal.backupName.contains(".."),
            journal.currentMembers.allSatisfy({ replacedMembers.contains($0) }),
            journal.archiveMembers.allSatisfy({ StoreGenerationRecovery.members.contains($0) })
        else {
            throw CocoaError(.fileReadCorruptFile)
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
        // Remove the archive directory only if it is now completely empty so
        // non-member files are never deleted.
        _ = Darwin.rmdir(archiveURL.path)
        try manager.removeItem(at: journalURL)
        try StoreGenerationRecovery.synchronizeDirectory(directory)
    }

    // MARK: - Helpers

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

    private static func writeJournalAtomically<T: Encodable>(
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

    private static func isSafeArchiveName(_ name: String) -> Bool {
        name.hasPrefix(".unreadable-")
            && name.count > ".unreadable-".count
            && !name.contains("/")
            && !name.contains("..")
            && !name.contains("\0")
    }

    @discardableResult
    private static func validateArchive(
        named name: String,
        in directory: URL,
        keychain: KeychainPassphraseStore,
        expectedCipherMajor: Int
    ) throws -> URL {
        guard isSafeArchiveName(name) else { throw Failure.invalidArchiveName }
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

    private static func reachableKeys(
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

    private static func probeArchive(
        at archiveDirectory: URL,
        keys: [(RecoverableStoreArchive.KeySource, String)],
        expectedCipherMajor: Int
    ) -> (source: RecoverableStoreArchive.KeySource, clipCount: Int)? {
        let dbURL = archiveDirectory.appendingPathComponent(GRDBClipboardStore.databaseFilename)
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        for (source, key) in keys {
            if let count = countClips(
                in: archiveDirectory, key: key, expectedCipherMajor: expectedCipherMajor)
            {
                return (source, count)
            }
        }
        return nil
    }

    static func canOpenStoreReadOnly(
        in directory: URL,
        key: String,
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) -> Bool {
        // The live store's WAL belongs to the running app: never copy it.
        countClips(
            in: directory, key: key, expectedCipherMajor: expectedCipherMajor,
            copyingUncheckpointedWAL: false) != nil
    }

    private static func countClips(
        in archiveDirectory: URL,
        key: String,
        expectedCipherMajor: Int,
        copyingUncheckpointedWAL: Bool = true
    ) -> Int? {
        let dbURL = archiveDirectory.appendingPathComponent(GRDBClipboardStore.databaseFilename)
        let walURL = archiveDirectory.appendingPathComponent("gancho.sqlite-wal")
        let walHasData =
            ((try? walURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0

        guard walHasData, copyingUncheckpointedWAL else {
            return queryClipCount(
                at: dbURL, key: key, readonly: true, expectedCipherMajor: expectedCipherMajor)
        }
        // When a non-empty WAL exists without a matching -shm, a read-only open
        // cannot recover uncheckpointed frames. Probe an isolated temp copy so
        // the archive on disk stays untouched.
        return queryClipCountViaTempCopy(
            from: archiveDirectory, key: key, expectedCipherMajor: expectedCipherMajor)
    }

    private static func queryClipCountViaTempCopy(
        from archiveDirectory: URL,
        key: String,
        expectedCipherMajor: Int
    ) -> Int? {
        let manager = FileManager.default
        let tempDir = manager.temporaryDirectory.appendingPathComponent(
            "gancho-probe-\(UUID().uuidString)", isDirectory: true)
        guard
            (try? manager.createDirectory(
                at: tempDir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])) != nil
        else { return nil }
        defer { try? manager.removeItem(at: tempDir) }

        for name in ["gancho.sqlite", "gancho.sqlite-wal", "gancho.sqlite-shm"] {
            let src = archiveDirectory.appendingPathComponent(name)
            guard manager.fileExists(atPath: src.path) else { continue }
            guard (try? manager.copyItem(at: src, to: tempDir.appendingPathComponent(name))) != nil
            else { return nil }
        }
        let tempDB = tempDir.appendingPathComponent(GRDBClipboardStore.databaseFilename)
        return queryClipCount(
            at: tempDB, key: key, readonly: false, expectedCipherMajor: expectedCipherMajor)
    }

    private static func queryClipCount(
        at databaseURL: URL,
        key: String,
        readonly: Bool,
        expectedCipherMajor: Int
    ) -> Int? {
        var candidates = [key]
        #if SQLITE_HAS_CODEC
            // Probe only the formats the next open will try.
            if GRDBClipboardStore.rawKeyAdoptionEnabled(),
                let raw = GRDBClipboardStore.rawKeyLiteral(for: key)
            {
                candidates.append(raw)
            }
        #endif
        for candidate in candidates {
            var configuration = Configuration()
            configuration.readonly = readonly
            #if SQLITE_HAS_CODEC
                configuration.prepareDatabase { db in
                    try SQLCipherKeying.configure(
                        db, key: candidate, expectedMajor: expectedCipherMajor)
                }
            #endif
            if let queue = try? DatabaseQueue(
                path: databaseURL.path, configuration: configuration),
                let count = try? queue.read({ db in
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip") ?? 0
                })
            {
                return count
            }
        }
        return nil
    }
}
