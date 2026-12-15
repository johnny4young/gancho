import Foundation

/// The generation folders kept beside the store: stores a key could not open,
/// generations a restore replaced, and files an undo set aside. Sizes only.
public struct ArchivedCopies: Sendable, Equatable {
    public var folders: Int
    public var bytes: Int64

    public static let none = ArchivedCopies(folders: 0, bytes: 0)

    public init(folders: Int, bytes: Int64) {
        self.folders = folders
        self.bytes = bytes
    }
}

/// What a delete removed, and how many folders it could not.
public struct ArchivedCopiesDeletion: Sendable, Equatable {
    public var deleted = ArchivedCopies.none
    public var failedFolders = 0
}

extension ArchivedStoreRecovery {
    static let unreadablePrefix = ".unreadable-"
    static let replacedPrefix = ".replaced-by-restore-"
    static let setAsidePrefix = ".set-aside-by-undo-"
    /// A folder a delete renamed and had not finished removing.
    static let deletingPrefix = ".deleting-"
    static let archivedCopyPrefixes = [
        unreadablePrefix, replacedPrefix, setAsidePrefix, deletingPrefix
    ]

    /// Counts the archived copies without opening them.
    public static func archivedCopies(in directory: URL) -> ArchivedCopies {
        let folders = archivedCopyFolders(in: directory)
        return ArchivedCopies(
            folders: folders.count,
            bytes: folders.reduce(0) { $0 + GRDBClipboardStore.allocatedSize(of: $1) })
    }

    /// The copies to offer for deletion. None while an unreadable archive exists
    /// and no key is reachable: discovery can't yet tell whether it is restorable.
    public static func deletableArchivedCopies(
        in directory: URL, keychain: KeychainPassphraseStore = KeychainPassphraseStore()
    ) -> ArchivedCopies {
        let folders = archivedCopyFolders(in: directory)
        if folders.contains(where: { $0.lastPathComponent.hasPrefix(unreadablePrefix) }),
            reachableKeys(from: keychain).isEmpty
        {
            return .none
        }
        return ArchivedCopies(
            folders: folders.count,
            bytes: folders.reduce(0) { $0 + GRDBClipboardStore.allocatedSize(of: $1) })
    }

    /// The copies to offer where no restore runs: as ``deletableArchivedCopies(in:keychain:)``
    /// minus every archive a reachable key opens, since that one is the history itself.
    public static func unrestorableArchivedCopies(
        in directory: URL, keychain: KeychainPassphraseStore = KeychainPassphraseStore()
    ) -> ArchivedCopies {
        guard deletableArchivedCopies(in: directory, keychain: keychain).folders > 0 else {
            return .none
        }
        let kept = restorableOrUnprobedArchives(in: directory, keychain: keychain)
        let folders = archivedCopyFolders(in: directory)
            .filter { !kept.contains($0.lastPathComponent) }
        return ArchivedCopies(
            folders: folders.count,
            bytes: folders.reduce(0) { $0 + GRDBClipboardStore.allocatedSize(of: $1) })
    }

    /// Permanently deletes every archived copy except the archives a reachable
    /// key opens, and every unreadable archive while no key is reachable.
    @discardableResult
    public static func deleteUnrestorableArchivedCopies(
        in directory: URL, keychain: KeychainPassphraseStore = KeychainPassphraseStore()
    ) throws -> ArchivedCopiesDeletion {
        try deleteArchivedCopies(
            in: directory,
            keeping: { restorableOrUnprobedArchives(in: directory, keychain: keychain) },
            afterRenaming: { _ in })
    }

    /// Permanently deletes every archived copy. Refuses while a restore or an
    /// archive is scheduled or under way, since its journal names these folders.
    @discardableResult
    public static func deleteArchivedCopies(in directory: URL) throws -> ArchivedCopiesDeletion {
        try deleteArchivedCopies(in: directory, afterRenaming: { _ in })
    }

    /// Each folder is renamed out of every restorable name before its files
    /// go, so an interrupted delete never leaves a partial archive to restore.
    static func deleteArchivedCopies(
        in directory: URL,
        keeping: () -> Set<String> = { [] },
        afterRenaming: (String) throws -> Void
    ) throws -> ArchivedCopiesDeletion {
        // Restore, undo and archive hold the lease exclusively; a shared one
        // shuts them out without waiting on open stores or MCP sessions.
        let lease: StoreGenerationLease
        do {
            lease = try StoreGenerationLease(in: directory, exclusive: false)
        } catch StoreProcessOwnership.Failure.busy {
            throw Failure.recoveryInProgress
        }
        defer { lease.release() }

        try refuseWhileRecoveryPending(in: directory)
        // Probed under the lease, so no restore or archive changes the answer.
        let kept = keeping()
        let manager = FileManager.default
        var result = ArchivedCopiesDeletion()
        defer {
            if result.deleted.folders > 0 {
                try? StoreGenerationRecovery.synchronizeDirectory(directory)
            }
        }
        for folder in archivedCopyFolders(in: directory)
        where !kept.contains(folder.lastPathComponent) {
            // Scheduling a restore takes no lease: check before every folder.
            try refuseWhileRecoveryPending(in: directory)
            let bytes = GRDBClipboardStore.allocatedSize(of: folder)
            var doomed = folder
            if !folder.lastPathComponent.hasPrefix(deletingPrefix) {
                doomed = directory.appendingPathComponent(
                    deletingPrefix + uniqueSuffix(), isDirectory: true)
                do {
                    try AtomicFileReplace.renameItem(folder, to: doomed)
                } catch {
                    result.failedFolders += 1
                    continue
                }
                try StoreGenerationRecovery.synchronizeDirectory(directory)
                try afterRenaming(folder.lastPathComponent)
                // A restore scheduled between the recheck and the rename keeps
                // its archive: it goes back under its name and the delete stops.
                if scheduledRestoreNames(in: directory).contains(folder.lastPathComponent) {
                    try AtomicFileReplace.renameItem(doomed, to: folder)
                    try StoreGenerationRecovery.synchronizeDirectory(directory)
                    throw Failure.recoveryInProgress
                }
            }
            do {
                try manager.removeItem(at: doomed)
                result.deleted.folders += 1
                result.deleted.bytes += bytes
            } catch {
                result.failedFolders += 1
            }
        }
        return result
    }

    /// Archives the pending or claimed restore journal names.
    private static func scheduledRestoreNames(in directory: URL) -> Set<String> {
        var names: Set<String> = []
        for journal in [pendingRestoreJournalName, claimedRestoreJournalName] {
            if let data = try? Data(contentsOf: directory.appendingPathComponent(journal)),
                let decoded = try? JSONDecoder().decode(PendingRestoreJournal.self, from: data)
            {
                names.insert(decoded.archiveName)
            }
        }
        return names
    }

    /// Archive names a reachable key opens; with no key reachable, every
    /// unreadable archive, since none could be checked.
    private static func restorableOrUnprobedArchives(
        in directory: URL, keychain: KeychainPassphraseStore
    ) -> Set<String> {
        guard !reachableKeys(from: keychain).isEmpty else {
            return Set(
                archivedCopyFolders(in: directory).map(\.lastPathComponent)
                    .filter { $0.hasPrefix(unreadablePrefix) })
        }
        return Set(discover(in: directory, keychain: keychain).map(\.id))
    }

    private static func refuseWhileRecoveryPending(in directory: URL) throws {
        let archiving = directory.appendingPathComponent(StoreGenerationRecovery.journalName)
        if hasPendingRestore(in: directory)
            || FileManager.default.fileExists(atPath: archiving.path)
        {
            throw Failure.recoveryInProgress
        }
    }

    /// Real directories directly inside `directory`; a prefixed file or link is skipped.
    private static func archivedCopyFolders(in directory: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys), options: [])
        else { return [] }
        return entries.filter { entry in
            let name = entry.lastPathComponent
            guard archivedCopyPrefixes.contains(where: { isSafeSiblingName(name, prefix: $0) }),
                let values = try? entry.resourceValues(forKeys: keys)
            else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }
    }
}
