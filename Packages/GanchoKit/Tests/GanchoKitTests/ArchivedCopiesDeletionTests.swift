import Foundation
import Testing

@testable import GanchoKit

@Suite("ArchivedStoreRecovery — delete archived copies")
struct ArchivedCopiesDeletionTests {
    static let copyNames = [
        ".unreadable-1700000000-abcd", ".replaced-by-restore-1700000001-ef01",
        ".set-aside-by-undo-1700000002-2345"
    ]
    static let liveNames = [
        "gancho.sqlite", "gancho.sqlite-wal", "gancho.sqlite-shm", "sync-state.plist"
    ]

    func makeStore() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-copies-\(UUID().uuidString)", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in Self.liveNames {
            try Data("live".utf8).write(to: dir.appendingPathComponent(name))
        }
        try manager.createDirectory(
            at: dir.appendingPathComponent("blobs/ab", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("blob".utf8).write(to: dir.appendingPathComponent("blobs/ab/sealed"))
        for name in Self.copyNames {
            let folder = dir.appendingPathComponent(name, isDirectory: true)
            try manager.createDirectory(
                at: folder.appendingPathComponent("blobs", isDirectory: true),
                withIntermediateDirectories: true)
            try Data(repeating: 7, count: 8192).write(
                to: folder.appendingPathComponent("gancho.sqlite"))
            try Data("blob".utf8).write(to: folder.appendingPathComponent("blobs/sealed"))
        }
        return dir
    }

    private func entries(in dir: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
    }

    @Test("Deletes every archived copy and keeps the live store and unrelated entries")
    func deletesOnlyArchivedCopies() throws {
        let manager = FileManager.default
        let dir = try makeStore()
        defer { try? manager.removeItem(at: dir) }
        let outside = manager.temporaryDirectory
            .appendingPathComponent("gancho-outside-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: outside) }
        try Data("keep".utf8).write(to: outside.appendingPathComponent("keep"))

        let unrelated = [".unreadable-", "unreadable-1700000000", ".restore-notes", "exports"]
        for name in unrelated {
            try manager.createDirectory(
                at: dir.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: true)
        }
        // A prefixed file or link is not a generation folder.
        try Data("file".utf8).write(to: dir.appendingPathComponent(".unreadable-file"))
        try manager.createSymbolicLink(
            at: dir.appendingPathComponent(".replaced-by-restore-link"),
            withDestinationURL: outside)

        #expect(ArchivedStoreRecovery.archivedCopies(in: dir).folders == 3)
        let deleted = try ArchivedStoreRecovery.deleteArchivedCopies(in: dir)

        #expect(deleted.deleted.folders == 3)
        #expect(deleted.deleted.bytes >= 3 * 8192)
        #expect(deleted.failedFolders == 0)
        let left = try entries(in: dir)
        #expect(left.isDisjoint(with: Self.copyNames))
        #expect(left.isSuperset(of: Self.liveNames + ["blobs"] + unrelated))
        #expect(left.isSuperset(of: [".unreadable-file", ".replaced-by-restore-link"]))
        #expect(manager.fileExists(atPath: dir.appendingPathComponent("blobs/ab/sealed").path))
        #expect(manager.fileExists(atPath: outside.appendingPathComponent("keep").path))
        #expect(ArchivedStoreRecovery.archivedCopies(in: dir) == .none)
    }

    @Test(
        "Refuses while a restore or an archive is scheduled or under way",
        arguments: [
            ArchivedStoreRecovery.pendingRestoreJournalName,
            ArchivedStoreRecovery.claimedRestoreJournalName,
            ArchivedStoreRecovery.inProgressJournalName,
            StoreGenerationRecovery.journalName
        ])
    func refusesWithJournal(_ journal: String) throws {
        let dir = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("{}".utf8).write(to: dir.appendingPathComponent(journal))

        #expect(throws: ArchivedStoreRecovery.Failure.recoveryInProgress) {
            try ArchivedStoreRecovery.deleteArchivedCopies(in: dir)
        }
        #expect(try entries(in: dir).isSuperset(of: Self.copyNames))
    }

    @Test("Refuses instead of waiting while recovery holds the store exclusively")
    func refusesWhileRecoveryHoldsTheStore() throws {
        let dir = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recovery = try StoreGenerationLease(in: dir, exclusive: true)

        #expect(throws: ArchivedStoreRecovery.Failure.recoveryInProgress) {
            try ArchivedStoreRecovery.deleteArchivedCopies(in: dir)
        }
        #expect(try entries(in: dir).isSuperset(of: Self.copyNames))
        recovery.release()
    }

    @Test("Deletes beside an open store's shared lease")
    func deletesBesideSharedLease() throws {
        let dir = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try StoreGenerationLease(in: dir, exclusive: false)
        defer { session.release() }

        #expect(try ArchivedStoreRecovery.deleteArchivedCopies(in: dir).deleted.folders == 3)
    }

    @Test("Deleting with nothing archived is a no-op, and so is a repeat")
    func idempotentOnEmpty() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-copies-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(try ArchivedStoreRecovery.deleteArchivedCopies(in: dir).deleted == .none)
        #expect(try ArchivedStoreRecovery.deleteArchivedCopies(in: dir).deleted == .none)
        #expect(ArchivedStoreRecovery.archivedCopies(in: dir) == .none)
    }
}
