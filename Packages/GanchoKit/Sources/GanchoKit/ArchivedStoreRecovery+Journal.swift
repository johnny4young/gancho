import Darwin
import Foundation

extension ArchivedStoreRecovery {
    struct InProgressRestoreJournal: Codable {
        let archiveName: String
        let backupName: String
        let currentMembers: [String]
        let archiveMembers: [String]
        /// Set by undo: every later resume rolls the swap back instead.
        var undoing: Bool?
        /// Where undo moves anything found in a slot it must refill.
        var setAsideName: String?
    }

    static func readInProgressJournal(in directory: URL) throws -> InProgressRestoreJournal {
        let data = try Data(contentsOf: directory.appendingPathComponent(inProgressJournalName))
        let journal = try JSONDecoder().decode(InProgressRestoreJournal.self, from: data)
        guard isSafeArchiveName(journal.archiveName),
            isSafeSiblingName(journal.backupName, prefix: ".replaced-by-restore-"),
            journal.setAsideName.map({ isSafeSiblingName($0, prefix: ".set-aside-by-undo-") })
                ?? true,
            journal.currentMembers.allSatisfy({ replacedMembers.contains($0) }),
            journal.archiveMembers.allSatisfy({ StoreGenerationRecovery.members.contains($0) })
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return journal
    }

    /// Executes an interrupted or pending restore journal if present. Intended
    /// to run inside `.owner` bootstrap before the active database is opened.
    @discardableResult
    public static func applyPendingRestoreIfNeeded(
        in directory: URL,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) throws -> Bool {
        try applyPendingRestoreIfNeeded(
            in: directory, keychain: keychain, expectedCipherMajor: expectedCipherMajor,
            afterReadingJournal: {})
    }

    static func applyPendingRestoreIfNeeded(
        in directory: URL,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion,
        afterReadingJournal: () throws -> Void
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
        try afterReadingJournal()

        do {
            // A cancel can land before the lease; then nothing moves.
            guard
                try restore(
                    archiveNamed: archiveName, into: directory, keychain: keychain,
                    expectedCipherMajor: expectedCipherMajor, requiringPendingJournal: true)
            else { return false }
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

    /// Rolls a restore that could not finish back to the generation it
    /// replaced; the archive keeps its members. The journal flips to undoing
    /// first, so a crash here is finished by the next try or owner open.
    public static func undoInterruptedRestore(in directory: URL) throws {
        try undoInterruptedRestore(in: directory, afterMove: { _ in })
    }

    static func undoInterruptedRestore(
        in directory: URL, afterMove: (String) throws -> Void
    ) throws {
        let lease = try StoreGenerationLease(in: directory, exclusive: true)
        defer { withExtendedLifetime(lease) {} }
        let manager = FileManager.default
        guard
            manager.fileExists(
                atPath: directory.appendingPathComponent(inProgressJournalName).path)
        else { return }
        var journal = try readInProgressJournal(in: directory)
        if journal.undoing != true {
            journal.undoing = true
            journal.setAsideName = ".set-aside-by-undo-\(uniqueSuffix())"
            try writeJournalAtomically(journal, named: inProgressJournalName, in: directory)
        }
        // Only now: a pending journal left behind would schedule the restore again.
        let pending = directory.appendingPathComponent(pendingRestoreJournalName)
        if manager.fileExists(atPath: pending.path) {
            try manager.removeItem(at: pending)
            try StoreGenerationRecovery.synchronizeDirectory(directory)
        }
        try rollBack(journal, in: directory, afterMove: afterMove)
    }

    /// Drops a restore that is scheduled but has not started. Sessions holding
    /// the store stay open; an interrupted restore is undone instead.
    public static func cancelPendingRestore(in directory: URL) throws {
        guard !hasInterruptedRestore(in: directory) else { throw Failure.recoveryInProgress }
        let pending = directory.appendingPathComponent(pendingRestoreJournalName)
        guard FileManager.default.fileExists(atPath: pending.path) else { return }
        try FileManager.default.removeItem(at: pending)
        try StoreGenerationRecovery.synchronizeDirectory(directory)
    }

    /// Undo's two phases mirror the swap's in reverse. An archive member is
    /// taken back only while its replaced namesake is still in the backup, so
    /// a re-run never mistakes a member undo already returned for the archive's.
    static func rollBack(
        _ journal: InProgressRestoreJournal, in directory: URL,
        afterMove: (String) throws -> Void
    ) throws {
        let manager = FileManager.default
        let archiveURL = directory.appendingPathComponent(journal.archiveName, isDirectory: true)
        let backupURL = directory.appendingPathComponent(journal.backupName, isDirectory: true)
        func exists(_ url: URL, _ member: String) -> Bool {
            manager.fileExists(atPath: url.appendingPathComponent(member).path)
        }

        // Phase 1: archive members the swap already moved go back to the archive.
        for member in journal.archiveMembers
        where !exists(archiveURL, member) && exists(directory, member)
            && (!journal.currentMembers.contains(member) || exists(backupURL, member))
        {
            try createPrivateDirectoryIfMissing(archiveURL)
            try manager.moveItem(
                at: directory.appendingPathComponent(member),
                to: archiveURL.appendingPathComponent(member))
            try afterMove(member)
        }
        if manager.fileExists(atPath: archiveURL.path) {
            try StoreGenerationRecovery.synchronizeDirectory(archiveURL)
        }
        // Whatever is left that the replaced generation never had would be
        // opened with it (a foreign WAL replays into the wrong database).
        for member in replacedMembers
        where !journal.currentMembers.contains(member) && exists(directory, member) {
            try setAside(member, of: journal, in: directory)
        }

        // Phase 2: the replaced generation returns. Anything else in its slot
        // is set aside, never overwritten.
        for member in journal.currentMembers where exists(backupURL, member) {
            if exists(directory, member) {
                try setAside(member, of: journal, in: directory)
            }
            try manager.moveItem(
                at: backupURL.appendingPathComponent(member),
                to: directory.appendingPathComponent(member))
            try afterMove(member)
        }
        // Sidecars and sync checkpoints lost outside Gancho only cost a refetch
        // or uncheckpointed frames; the database itself must be back.
        guard
            !journal.currentMembers.contains(GRDBClipboardStore.databaseFilename)
                || exists(directory, GRDBClipboardStore.databaseFilename),
            !journal.currentMembers.contains(where: { exists(backupURL, $0) })
        else {
            throw CocoaError(.fileReadCorruptFile)
        }

        try StoreGenerationRecovery.synchronizeDirectory(directory)
        // Only an empty backup goes; anything unexpected in it stays.
        _ = Darwin.rmdir(backupURL.path)
        try manager.removeItem(at: directory.appendingPathComponent(inProgressJournalName))
        try StoreGenerationRecovery.synchronizeDirectory(directory)
    }

    /// A repeat intruder gets a unique name beside the first; neither is lost.
    private static func setAside(
        _ member: String, of journal: InProgressRestoreJournal, in directory: URL
    ) throws {
        guard let setAsideName = journal.setAsideName else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let setAsideURL = directory.appendingPathComponent(setAsideName, isDirectory: true)
        try createPrivateDirectoryIfMissing(setAsideURL)
        var destination = setAsideURL.appendingPathComponent(member)
        if FileManager.default.fileExists(atPath: destination.path) {
            destination = setAsideURL.appendingPathComponent("\(member).\(uniqueSuffix())")
        }
        try FileManager.default.moveItem(
            at: directory.appendingPathComponent(member), to: destination)
        try StoreGenerationRecovery.synchronizeDirectory(setAsideURL)
    }

    private static func createPrivateDirectoryIfMissing(_ url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try StoreGenerationRecovery.synchronizeDirectory(url.deletingLastPathComponent())
    }

    private static func isSafeSiblingName(_ name: String, prefix: String) -> Bool {
        name.hasPrefix(prefix) && name.count > prefix.count && !name.contains("/")
            && !name.contains("..") && !name.contains("\0")
    }
}
