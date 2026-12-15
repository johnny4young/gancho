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

extension ArchivedStoreRecovery {
    static let unreadablePrefix = ".unreadable-"
    static let replacedPrefix = ".replaced-by-restore-"
    static let setAsidePrefix = ".set-aside-by-undo-"
    static let archivedCopyPrefixes = [unreadablePrefix, replacedPrefix, setAsidePrefix]

    /// Counts the archived copies without opening them.
    public static func archivedCopies(in directory: URL) -> ArchivedCopies {
        let folders = archivedCopyFolders(in: directory)
        return ArchivedCopies(
            folders: folders.count,
            bytes: folders.reduce(0) { $0 + GRDBClipboardStore.allocatedSize(of: $1) })
    }

    /// Permanently deletes every archived copy. Refuses while a restore or an
    /// archive is scheduled or under way, since its journal names these folders.
    @discardableResult
    public static func deleteArchivedCopies(in directory: URL) throws -> ArchivedCopies {
        // Restore, undo and archive hold the lease exclusively; a shared one
        // shuts them out without waiting on open stores or MCP sessions.
        let lease: StoreGenerationLease
        do {
            lease = try StoreGenerationLease(in: directory, exclusive: false)
        } catch StoreProcessOwnership.Failure.busy {
            throw Failure.recoveryInProgress
        }
        defer { lease.release() }

        let manager = FileManager.default
        let archiving = directory.appendingPathComponent(StoreGenerationRecovery.journalName)
        if hasPendingRestore(in: directory) || manager.fileExists(atPath: archiving.path) {
            throw Failure.recoveryInProgress
        }
        var deleted = ArchivedCopies.none
        for folder in archivedCopyFolders(in: directory) {
            let bytes = GRDBClipboardStore.allocatedSize(of: folder)
            try manager.removeItem(at: folder)
            deleted.folders += 1
            deleted.bytes += bytes
        }
        if deleted.folders > 0 {
            try StoreGenerationRecovery.synchronizeDirectory(directory)
        }
        return deleted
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
