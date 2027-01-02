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
        /// Decided when undo starts: store files that are the archive's.
        var returnToArchive: [String]?
    }

    static func readInProgressJournal(in directory: URL) throws -> InProgressRestoreJournal {
        let data = try Data(contentsOf: directory.appendingPathComponent(inProgressJournalName))
        let journal = try JSONDecoder().decode(InProgressRestoreJournal.self, from: data)
        guard isSafeRestorableName(journal.archiveName),
            isSafeSiblingName(journal.backupName, prefix: replacedPrefix)
                || isSafeSiblingName(journal.backupName, prefix: unreadablePrefix),
            journal.setAsideName.map({ isSafeSiblingName($0, prefix: setAsidePrefix) })
                ?? true,
            journal.currentMembers.allSatisfy({ replacedMembers.contains($0) }),
            journal.archiveMembers.allSatisfy({ StoreGenerationRecovery.members.contains($0) }),
            (journal.returnToArchive ?? []).allSatisfy({ journal.archiveMembers.contains($0) })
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
        afterReadingJournal: () throws -> Void,
        afterClaimingJournal: () throws -> Void = {}
    ) throws -> Bool {
        let manager = FileManager.default
        let inProgressURL = directory.appendingPathComponent(inProgressJournalName)
        if manager.fileExists(atPath: inProgressURL.path) {
            let lease = try StoreGenerationLease(in: directory, exclusive: true)
            defer { withExtendedLifetime(lease) {} }
            try resumeInProgressRestore(in: directory)
            removePendingJournals(in: directory)
            return true
        }

        // A claim left by a crash before the swap began is still the schedule.
        // Hold the exclusive lease so an active restore cannot have its claim
        // renamed back underneath it.
        let claimedURL = directory.appendingPathComponent(claimedRestoreJournalName)
        if manager.fileExists(atPath: claimedURL.path) {
            let lease = try StoreGenerationLease(in: directory, exclusive: true)
            defer { withExtendedLifetime(lease) {} }
            if manager.fileExists(atPath: inProgressURL.path) {
                try resumeInProgressRestore(in: directory)
                removePendingJournals(in: directory)
                return true
            }
            releaseClaimedJournal(in: directory)
        }
        let journalURL = directory.appendingPathComponent(pendingRestoreJournalName)
        guard manager.fileExists(atPath: journalURL.path) else { return false }
        let archiveName: String
        do {
            let data = try Data(contentsOf: journalURL)
            archiveName = try JSONDecoder().decode(PendingRestoreJournal.self, from: data)
                .archiveName
        } catch is DecodingError {
            removePendingJournals(in: directory)
            return false
        } catch let error as CocoaError where error.code == .fileReadCorruptFile {
            removePendingJournals(in: directory)
            return false
        }
        try afterReadingJournal()

        do {
            // A cancel before the claim wins; nothing moves.
            guard
                try restore(
                    archiveNamed: archiveName, into: directory, keychain: keychain,
                    expectedCipherMajor: expectedCipherMajor, requiringPendingJournal: true,
                    afterClaimingJournal: afterClaimingJournal)
            else { return false }
        } catch Failure.archiveUnreadable where reachableKeys(from: keychain).isEmpty {
            return false  // Keychain not ready yet: retry on the next launch.
        } catch Failure.invalidArchiveName, Failure.archiveMissing, Failure.archiveUnreadable {
            removePendingJournals(in: directory)
            return false
        }
        removePendingJournals(in: directory)
        return true
    }

    /// Takes the schedule with one rename, so exactly one of this and a
    /// cancel's delete succeeds. False when cancelled or naming another archive.
    static func claimPendingJournal(naming name: String, in directory: URL) -> Bool {
        let pending = directory.appendingPathComponent(pendingRestoreJournalName)
        let claimed = directory.appendingPathComponent(claimedRestoreJournalName)
        guard (try? AtomicFileReplace.renameItem(pending, to: claimed)) != nil else { return false }
        guard let data = try? Data(contentsOf: claimed),
            let journal = try? JSONDecoder().decode(PendingRestoreJournal.self, from: data),
            journal.archiveName == name
        else {
            releaseClaimedJournal(in: directory)
            return false
        }
        return true
    }

    /// Puts a claim back as the schedule unless a newer schedule exists.
    static func releaseClaimedJournal(in directory: URL) {
        let manager = FileManager.default
        let pending = directory.appendingPathComponent(pendingRestoreJournalName)
        let claimed = directory.appendingPathComponent(claimedRestoreJournalName)
        guard manager.fileExists(atPath: claimed.path) else { return }
        if manager.fileExists(atPath: pending.path) {
            try? manager.removeItem(at: claimed)
        } else {
            try? AtomicFileReplace.renameItem(claimed, to: pending)
        }
        try? StoreGenerationRecovery.synchronizeDirectory(directory)
    }

    private static func removePendingJournals(in directory: URL) {
        for name in [pendingRestoreJournalName, claimedRestoreJournalName] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        try? StoreGenerationRecovery.synchronizeDirectory(directory)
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
            journal.returnToArchive = try membersToReturn(journal, in: directory)
            journal.undoing = true
            journal.setAsideName = setAsidePrefix + uniqueSuffix()
            try writeJournalAtomically(journal, named: inProgressJournalName, in: directory)
        }
        // Only now: a pending journal left behind would schedule the restore again.
        removePendingJournals(in: directory)
        try rollBack(journal, in: directory, afterMove: afterMove)
    }

    /// Store files the swap already brought in from the archive. The swap's
    /// first phase moves replaced members in journal order, so a later member
    /// found in the backup proves an earlier one had left. Refuses, before
    /// anything moves, when that can't be told or the replaced database is gone.
    private static func membersToReturn(
        _ journal: InProgressRestoreJournal, in directory: URL
    ) throws -> [String] {
        let manager = FileManager.default
        let archiveURL = directory.appendingPathComponent(journal.archiveName, isDirectory: true)
        let backupURL = directory.appendingPathComponent(journal.backupName, isDirectory: true)
        func exists(_ url: URL, _ member: String) -> Bool {
            manager.fileExists(atPath: url.appendingPathComponent(member).path)
        }
        let current = journal.currentMembers
        var result: [String] = []
        for (index, member) in current.enumerated()
        where journal.archiveMembers.contains(member) && !exists(archiveURL, member)
            && exists(directory, member)
        {
            let left = current[index...].contains { exists(backupURL, $0) }
            if left {
                result.append(member)
            } else if index == current.count - 1 {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        let database = GRDBClipboardStore.databaseFilename
        if current.contains(database), !exists(backupURL, database),
            !exists(directory, database) || result.contains(database)
        {
            throw CocoaError(.fileReadCorruptFile)
        }
        return result
    }

    /// Drops a restore that is scheduled but has not started. Sessions holding
    /// the store stay open; an interrupted restore is undone instead.
    public static func cancelPendingRestore(in directory: URL) throws {
        guard !hasInterruptedRestore(in: directory) else { throw Failure.recoveryInProgress }
        let manager = FileManager.default
        do {
            try manager.removeItem(at: directory.appendingPathComponent(pendingRestoreJournalName))
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // A restore that claimed the schedule has started; report it.
            let started =
                manager.fileExists(
                    atPath: directory.appendingPathComponent(claimedRestoreJournalName).path)
                || hasInterruptedRestore(in: directory)
            if started { throw Failure.recoveryInProgress }
            return
        }
        try StoreGenerationRecovery.synchronizeDirectory(directory)
    }

    /// Undo's two phases mirror the swap's in reverse. Which store files are
    /// the archive's is decided once when undo starts, so a re-run never
    /// mistakes a member undo already returned for the archive's.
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
        let returning = journal.returnToArchive ?? []
        for member in journal.archiveMembers
        where !exists(archiveURL, member) && exists(directory, member)
            && (!journal.currentMembers.contains(member) || returning.contains(member))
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

    static func isSafeSiblingName(_ name: String, prefix: String) -> Bool {
        name.hasPrefix(prefix) && name.count > prefix.count && !name.contains("/")
            && !name.contains("..") && !name.contains("\0")
    }
}
