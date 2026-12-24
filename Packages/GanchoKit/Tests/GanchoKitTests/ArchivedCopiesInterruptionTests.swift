import Foundation
import Testing

@testable import GanchoKit

extension ArchivedCopiesDeletionTests {
    private struct InjectedCrash: Error {}

    @Test("A crash after the rename leaves nothing to restore, and the next delete sweeps it")
    func crashAfterRenameIsSweptLater() async throws {
        let manager = FileManager.default
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-copies-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: dir) }
        let key = String(repeating: "c4", count: 32)
        let archive = dir.appendingPathComponent(".unreadable-1700000000-abcd", isDirectory: true)
        try manager.createDirectory(at: archive, withIntermediateDirectories: true)
        do {
            let store = try GRDBClipboardStore(directory: archive, passphrase: key)
            _ = try await store.insert(
                ClipItem(kind: .text, preview: "alpha", contentHash: "a"),
                content: .text("alpha"))
        }
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        #expect(ArchivedStoreRecovery.discover(in: dir, keychain: keychain).count == 1)

        #expect(throws: InjectedCrash.self) {
            try ArchivedStoreRecovery.deleteArchivedCopies(
                in: dir, afterRenaming: { _ in throw InjectedCrash() })
        }

        #expect(ArchivedStoreRecovery.discover(in: dir, keychain: keychain).isEmpty)
        #expect(!manager.fileExists(atPath: archive.path))
        #expect(ArchivedStoreRecovery.archivedCopies(in: dir).folders == 1)
        let swept = try ArchivedStoreRecovery.deleteArchivedCopies(in: dir)
        #expect(swept.deleted.folders == 1)
        #expect(swept.failedFolders == 0)
        #expect(ArchivedStoreRecovery.archivedCopies(in: dir) == .none)
    }

    @Test("A folder that fails to delete is reported beside the ones that went")
    func partialFailureReportsWhatWasDeleted() throws {
        let manager = FileManager.default
        let dir = try makeStore()
        defer {
            try? manager.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: dir.appendingPathComponent(Self.copyNames[0]).path)
            try? manager.removeItem(at: dir)
        }
        // A read-only parent keeps its children: removal fails, the rename does not.
        let stuck = dir.appendingPathComponent(Self.copyNames[0], isDirectory: true)
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: stuck.path)

        let result = try ArchivedStoreRecovery.deleteArchivedCopies(in: dir)

        #expect(result.deleted.folders == 2)
        #expect(result.failedFolders == 1)
        #expect(ArchivedStoreRecovery.archivedCopies(in: dir).folders == 1)
    }

    @Test("Stops before the next folder once a restore is scheduled mid-delete")
    func stopsWhenRestoreIsScheduledMidDelete() throws {
        let dir = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        var renamed = 0

        #expect(throws: ArchivedStoreRecovery.Failure.recoveryInProgress) {
            try ArchivedStoreRecovery.deleteArchivedCopies(
                in: dir,
                afterRenaming: { _ in
                    renamed += 1
                    try Data("{}".utf8).write(
                        to: dir.appendingPathComponent(
                            ArchivedStoreRecovery.pendingRestoreJournalName))
                })
        }
        #expect(renamed == 1)
        // The renamed folder can no longer be restored, so it goes; the rest stay.
        #expect(ArchivedStoreRecovery.archivedCopies(in: dir).folders == 2)
    }

    @Test("Offers nothing to delete while an unreadable archive can't be checked for a key")
    func withholdsUnreadableArchivesWithoutAKey() throws {
        let dir = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let noKey = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: nil, sync: nil))
        let withKey = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: String(repeating: "c5", count: 32), sync: nil)
        )

        #expect(ArchivedStoreRecovery.deletableArchivedCopies(in: dir, keychain: noKey) == .none)
        let deletable = ArchivedStoreRecovery.deletableArchivedCopies(in: dir, keychain: withKey)
        let all = ArchivedStoreRecovery.archivedCopies(in: dir)
        #expect(deletable.folders == all.folders)
        #expect(deletable.bytes == all.bytes)

        try FileManager.default.removeItem(at: dir.appendingPathComponent(Self.copyNames[0]))
        #expect(
            ArchivedStoreRecovery.deletableArchivedCopies(in: dir, keychain: noKey).folders == 2)
    }

    @Test("Renames an archive back and stops when a restore scheduled mid-delete names it")
    func renamesBackAnArchiveARestoreNames() throws {
        let manager = FileManager.default
        let dir = try makeStore()
        defer { try? manager.removeItem(at: dir) }
        let archive = Self.copyNames[0]

        #expect(throws: ArchivedStoreRecovery.Failure.recoveryInProgress) {
            try ArchivedStoreRecovery.deleteArchivedCopies(
                in: dir,
                afterRenaming: { original in
                    guard original == archive else { return }
                    try ArchivedStoreRecovery.writeJournalAtomically(
                        ArchivedStoreRecovery.PendingRestoreJournal(archiveName: archive),
                        named: ArchivedStoreRecovery.pendingRestoreJournalName, in: dir)
                })
        }
        let database = dir.appendingPathComponent(archive).appendingPathComponent("gancho.sqlite")
        #expect(manager.fileExists(atPath: database.path))
        #expect(
            manager.fileExists(
                atPath: dir.appendingPathComponent(archive).appendingPathComponent("blobs/sealed")
                    .path))
        #expect(ArchivedStoreRecovery.hasPendingRestore(in: dir))
        #expect(
            try !manager.contentsOfDirectory(atPath: dir.path).contains {
                $0.hasPrefix(ArchivedStoreRecovery.deletingPrefix)
            })
    }
}
