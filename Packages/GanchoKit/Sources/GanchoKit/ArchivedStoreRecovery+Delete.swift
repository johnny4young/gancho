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

/// The copies to offer, and the unreadable archives left out only because no key
/// could be checked against them. Folder names stay in memory: never log or show them.
public struct ArchivedCopiesCheck: Sendable, Equatable {
    /// Allocated bytes by folder name.
    public var offered: [String: Int64]
    public var unchecked: Set<String>

    public init(offered: [String: Int64], unchecked: Set<String> = []) {
        self.offered = offered
        self.unchecked = unchecked
    }

    /// What to show after this check: its offer, plus each folder already in
    /// `shown` that it could not check.
    public func offer(after shown: [String: Int64]) -> [String: Int64] {
        offered.merging(shown.filter { unchecked.contains($0.key) }) { current, _ in current }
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
        let sizes = archivedCopySizes(in: directory)
        return ArchivedCopies(folders: sizes.count, bytes: sizes.values.reduce(0, +))
    }

    /// Allocated bytes of every archived copy by folder name, without opening them.
    public static func archivedCopySizes(in directory: URL) -> [String: Int64] {
        sizes(of: archivedCopyFolders(in: directory))
    }

    private static func sizes(of folders: [URL]) -> [String: Int64] {
        Dictionary(
            uniqueKeysWithValues: folders.map {
                ($0.lastPathComponent, GRDBClipboardStore.allocatedSize(of: $0))
            })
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

    /// The copies to offer where no restore runs: every archived copy except the
    /// unreadable archives a stored key opens or could not be checked against.
    public static func unrestorableArchivedCopies(
        in directory: URL, keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) -> ArchivedCopiesCheck {
        let found = archivedCopyFolders(in: directory)
        let kept = archivesAKeyMayOpen(
            among: found, in: directory, keychain: keychain,
            expectedCipherMajor: expectedCipherMajor)
        return ArchivedCopiesCheck(
            offered: sizes(of: found.filter { !kept.folders.contains($0.lastPathComponent) }),
            unchecked: kept.unchecked)
    }

    /// Permanently deletes the archived copies named in `offered`, except the
    /// unreadable archives a stored key opens or could not be checked against.
    @discardableResult
    public static func deleteUnrestorableArchivedCopies(
        in directory: URL, offered: Set<String>,
        keychain: KeychainPassphraseStore = KeychainPassphraseStore(),
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) throws -> ArchivedCopiesDeletion {
        try deleteArchivedCopies(
            in: directory,
            keeping: { folders in
                var kept = archivesAKeyMayOpen(
                    among: folders.filter { offered.contains($0.lastPathComponent) },
                    in: directory, keychain: keychain, expectedCipherMajor: expectedCipherMajor)
                kept.folders.formUnion(Set(folders.map(\.lastPathComponent)).subtracting(offered))
                return kept
            },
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
        keeping: ([URL]) -> KeptArchives = { _ in KeptArchives() },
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
        // Probed under the lease, so no restore or archive changes the answer, and
        // from the same listing the loop walks, so no folder skips the check.
        let folders = archivedCopyFolders(in: directory)
        let kept = keeping(folders)
        let manager = FileManager.default
        var result = ArchivedCopiesDeletion()
        defer {
            sweepAbandonedProbeCopies()
            if result.deleted.folders > 0 {
                try? StoreGenerationRecovery.synchronizeDirectory(directory)
            }
        }
        for folder in folders where !kept.folders.contains(folder.lastPathComponent) {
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

    struct KeptArchives {
        var folders: Set<String> = []
        /// The kept folders no key was proven right or wrong for.
        var unchecked: Set<String> = []
    }

    /// The unreadable archives to keep: all but those where both Keychain scopes
    /// answered and every key is wrong.
    private static func archivesAKeyMayOpen(
        among folders: [URL], in directory: URL, keychain: KeychainPassphraseStore,
        expectedCipherMajor: Int
    ) -> KeptArchives {
        let archives = folders.filter { $0.lastPathComponent.hasPrefix(unreadablePrefix) }
        // Probing an archive mid-swap could create sidecars a move then trips on.
        guard !archives.isEmpty, !isRecoveryPending(in: directory),
            let keys = try? storedKeys(in: keychain), !keys.isEmpty
        else {
            let names = Set(archives.map(\.lastPathComponent))
            return KeptArchives(folders: names, unchecked: names)
        }
        var kept = KeptArchives()
        for archive in archives {
            let probes = keys.map { key in
                probeKey(
                    key, in: archive, expectedCipherMajor: expectedCipherMajor, tryingRawForm: true)
            }
            // Opening the store, page 1 or a sealed blob proves a key right.
            let decrypts = probes.contains { $0 != .wrongKey && $0 != .undetermined }
            let blobs = decrypts ? [] : keys.map { try? opensSealedBlob(in: archive, key: $0) }
            let proven = decrypts || blobs.contains(true)
            if probes.allSatisfy({ $0 == .wrongKey }), blobs.allSatisfy({ $0 == false }) {
                continue
            }
            kept.folders.insert(archive.lastPathComponent)
            if !proven { kept.unchecked.insert(archive.lastPathComponent) }
        }
        return kept
    }

    /// A sealed blob the key opens proves the key right and the database damaged.
    private static func opensSealedBlob(in archive: URL, key: String) throws -> Bool {
        try BlobStore(
            directory: archive.appendingPathComponent("blobs", isDirectory: true),
            encryptionKeyData: BlobStore.encryptionKeyData(for: key)
        ).currentKeyOpensASealedBlob()
    }

    /// Unlike ``reachableKeys(from:)``, throws unless each scope answered with
    /// a key or a definite item-not-found.
    private static func storedKeys(in keychain: KeychainPassphraseStore) throws -> Set<String> {
        let local = try keychain.readLocalKey()
        let synchronizable = try keychain.readSynchronizableKey(failOnUnavailable: true)
        return Set([local, synchronizable].compactMap(\.self))
    }

    private static func isRecoveryPending(in directory: URL) -> Bool {
        let archiving = directory.appendingPathComponent(StoreGenerationRecovery.journalName)
        return hasPendingRestore(in: directory)
            || FileManager.default.fileExists(atPath: archiving.path)
    }

    private static func refuseWhileRecoveryPending(in directory: URL) throws {
        if isRecoveryPending(in: directory) { throw Failure.recoveryInProgress }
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
