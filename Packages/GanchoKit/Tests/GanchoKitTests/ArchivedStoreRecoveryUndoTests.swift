import Foundation
import Testing

@testable import GanchoKit

extension ArchivedStoreRecoveryTests {
    static let syncStateNames = ["sync-state.plist", "sync-state.plist.poll"]

    private struct InjectedCrash: Error {}

    /// Moves the archived database into the store, as a crash during phase 2 leaves it.
    private func advanceIntoSecondPhase(_ archiveDir: URL, in dir: URL) throws {
        let database = GRDBClipboardStore.databaseFilename
        try FileManager.default.moveItem(
            at: archiveDir.appendingPathComponent(database),
            to: dir.appendingPathComponent(database))
    }

    /// The store directory is back to the replaced generation and the archive
    /// is whole again and still offered for restore.
    private func expectReplacedStoreBack(
        in dir: URL, archiveDir: URL, key: String, clips: Int
    ) async throws {
        let manager = FileManager.default
        #expect(!ArchivedStoreRecovery.hasPendingRestore(in: dir))
        #expect(!ArchivedStoreRecovery.hasInterruptedRestore(in: dir))
        let entries = try manager.contentsOfDirectory(atPath: dir.path)
        #expect(!entries.contains { $0.hasPrefix(".replaced-by-restore-") })
        for name in Self.syncStateNames {
            #expect(manager.fileExists(atPath: dir.appendingPathComponent(name).path))
        }
        #expect(
            manager.fileExists(
                atPath: archiveDir.appendingPathComponent(GRDBClipboardStore.databaseFilename).path)
        )
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        do {
            let reopened = try GRDBClipboardStore.encrypted(
                directory: dir, keychain: keychain, role: .owner, rawKeyAdoption: false)
            #expect(try await reopened.count() == clips)
        }
        let archives = ArchivedStoreRecovery.discover(in: dir, keychain: keychain)
        #expect(archives.map(\.id) == [archiveDir.lastPathComponent])
        #expect(archives.first?.clipCount == 1)
    }

    @Test("Undo after a crash in the first phase brings back the replaced store")
    func undoAfterFirstPhaseCrash() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xA1)
        let archiveDir = try await makeInterruptedRestore(
            in: dir, archiveKey: key, currentKey: key, currentClips: 2, phaseOneMoves: 1,
            syncState: true)

        try ArchivedStoreRecovery.undoInterruptedRestore(in: dir)
        try await expectReplacedStoreBack(in: dir, archiveDir: archiveDir, key: key, clips: 2)
    }

    @Test("Undo after a crash in the second phase brings back the replaced store")
    func undoAfterSecondPhaseCrash() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xA2)
        let archiveDir = try await makeInterruptedRestore(
            in: dir, archiveKey: key, currentKey: key, currentClips: 3, syncState: true)
        try advanceIntoSecondPhase(archiveDir, in: dir)

        try ArchivedStoreRecovery.undoInterruptedRestore(in: dir)
        try await expectReplacedStoreBack(in: dir, archiveDir: archiveDir, key: key, clips: 3)
    }

    @Test("An interrupted undo finishes on retry and never runs the restore forward again")
    func interruptedUndoFinishesOnRetry() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xA3)
        let archiveDir = try await makeInterruptedRestore(
            in: dir, archiveKey: key, currentKey: key, currentClips: 2, syncState: true)
        try advanceIntoSecondPhase(archiveDir, in: dir)

        #expect(throws: InjectedCrash.self) {
            try ArchivedStoreRecovery.undoInterruptedRestore(in: dir) { _ in
                throw InjectedCrash()
            }
        }
        #expect(ArchivedStoreRecovery.hasInterruptedRestore(in: dir))
        try ArchivedStoreRecovery.undoInterruptedRestore(in: dir)
        try ArchivedStoreRecovery.undoInterruptedRestore(in: dir)
        try await expectReplacedStoreBack(in: dir, archiveDir: archiveDir, key: key, clips: 2)
    }

    @Test("An undo interrupted midway is finished by the next owner open")
    func interruptedUndoFinishesOnOwnerOpen() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xA4)
        let archiveDir = try await makeInterruptedRestore(
            in: dir, archiveKey: key, currentKey: key, currentClips: 2, syncState: true)
        try advanceIntoSecondPhase(archiveDir, in: dir)

        var moves = 0
        #expect(throws: InjectedCrash.self) {
            try ArchivedStoreRecovery.undoInterruptedRestore(in: dir) { _ in
                moves += 1
                if moves == 2 { throw InjectedCrash() }
            }
        }
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        _ = try GRDBClipboardStore.encrypted(
            directory: dir, keychain: keychain, role: .owner, rawKeyAdoption: false)
        try await expectReplacedStoreBack(in: dir, archiveDir: archiveDir, key: key, clips: 2)
    }

    @Test("Undo never takes a member the swap had not moved yet for the archive's")
    func undoKeepsUnmovedMembersWhenArchiveIsGone() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xA8)
        let archiveDir = try await makeInterruptedRestore(
            in: dir, archiveKey: key, currentKey: key, currentClips: 2, phaseOneMoves: 0,
            syncState: true)
        try FileManager.default.removeItem(at: archiveDir)

        try ArchivedStoreRecovery.undoInterruptedRestore(in: dir)
        #expect(!ArchivedStoreRecovery.hasInterruptedRestore(in: dir))
        #expect(!FileManager.default.fileExists(atPath: archiveDir.path))
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        let reopened = try GRDBClipboardStore.encrypted(
            directory: dir, keychain: keychain, role: .owner, rawKeyAdoption: false)
        #expect(try await reopened.count() == 2)
    }

    @Test("Undo sets aside a file that appeared in the store instead of overwriting it")
    func undoSetsAsideIntruder() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xA5)
        let archiveDir = try await makeInterruptedRestore(
            in: dir, archiveKey: key, currentKey: key, currentClips: 2, syncState: true)
        let intruder = Data("intruder".utf8)
        try intruder.write(to: dir.appendingPathComponent(GRDBClipboardStore.databaseFilename))

        try ArchivedStoreRecovery.undoInterruptedRestore(in: dir)
        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let aside = try #require(entries.first { $0.hasPrefix(".set-aside-by-undo-") })
        let kept = try Data(
            contentsOf: dir.appendingPathComponent(aside)
                .appendingPathComponent(GRDBClipboardStore.databaseFilename))
        #expect(kept == intruder)
        try await expectReplacedStoreBack(in: dir, archiveDir: archiveDir, key: key, clips: 2)
    }

    @Test("Cancelling a scheduled restore keeps the current store on the next owner open")
    func cancelledRestoreIsNotApplied() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xA6)
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-1700000007-0abc", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: key)
            _ = try await archived.insert(
                ClipItem(kind: .text, preview: "archived", contentHash: "arc"),
                content: .text("archived"))
        }
        do {
            let current = try GRDBClipboardStore(directory: dir, passphrase: key)
            for index in 0..<2 {
                _ = try await current.insert(
                    ClipItem(kind: .text, preview: "now \(index)", contentHash: "n\(index)"),
                    content: .text("now \(index)"))
            }
        }
        for name in Self.syncStateNames {
            try Data("checkpoint".utf8).write(to: dir.appendingPathComponent(name))
        }
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first)
        try ArchivedStoreRecovery.scheduleRestore(archive, in: dir, keychain: keychain)

        try ArchivedStoreRecovery.cancelPendingRestore(in: dir)
        try await expectReplacedStoreBack(in: dir, archiveDir: archiveDir, key: key, clips: 2)
    }

    @Test("Cancel leaves an interrupted restore to undo")
    func cancelRefusesInterruptedRestore() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xA7)
        _ = try await makeInterruptedRestore(in: dir, archiveKey: key, currentKey: key)

        #expect(throws: ArchivedStoreRecovery.Failure.recoveryInProgress) {
            try ArchivedStoreRecovery.cancelPendingRestore(in: dir)
        }
        #expect(ArchivedStoreRecovery.hasInterruptedRestore(in: dir))
    }

    private func journalURL(in dir: URL) -> URL {
        dir.appendingPathComponent(ArchivedStoreRecovery.inProgressJournalName)
    }

    private func journalCurrentMembers(in dir: URL) throws -> [String] {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: journalURL(in: dir)))
        return try #require((object as? [String: Any])?["currentMembers"] as? [String])
    }

    @Test("Discovery offers nothing while a restore is in progress")
    func discoveryWaitsForInProgressRestore() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xB1)
        _ = try await makeInterruptedRestore(in: dir, archiveKey: key, currentKey: key)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        #expect(ArchivedStoreRecovery.discover(in: dir, keychain: keychain).isEmpty)
    }

    @Test("A second file in an already used set-aside slot keeps both instead of failing")
    func undoSetsAsideRepeatIntruder() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xB2)
        let archiveDir = try await makeInterruptedRestore(
            in: dir, archiveKey: key, currentKey: key, currentClips: 2, syncState: true)
        let database = GRDBClipboardStore.databaseFilename
        let aside = dir.appendingPathComponent(".set-aside-by-undo-1-test", isDirectory: true)
        try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: false)
        try Data("first".utf8).write(to: aside.appendingPathComponent(database))
        try Data("second".utf8).write(to: dir.appendingPathComponent(database))
        var journal = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: journalURL(in: dir)))
                as? [String: Any])
        journal["undoing"] = true
        journal["setAsideName"] = aside.lastPathComponent
        try JSONSerialization.data(withJSONObject: journal).write(to: journalURL(in: dir))

        try ArchivedStoreRecovery.undoInterruptedRestore(in: dir)
        let kept = try FileManager.default.contentsOfDirectory(atPath: aside.path).map {
            try Data(contentsOf: aside.appendingPathComponent($0))
        }
        #expect(Set(kept) == [Data("first".utf8), Data("second".utf8)])
        try await expectReplacedStoreBack(in: dir, archiveDir: archiveDir, key: key, clips: 2)
    }

    @Test("Undo sets aside a store file the replaced generation never had")
    func undoSetsAsideForeignSidecar() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xB3)
        let archiveDir = try await makeInterruptedRestore(
            in: dir, archiveKey: key, currentKey: key, currentClips: 2, syncState: true)
        try advanceIntoSecondPhase(archiveDir, in: dir)
        let current = try journalCurrentMembers(in: dir)
        let foreign = try #require(
            ["gancho.sqlite-wal", "gancho.sqlite-shm", "gancho.sqlite.encrypting"].first {
                !current.contains($0)
            })
        try Data("foreign".utf8).write(to: dir.appendingPathComponent(foreign))

        try ArchivedStoreRecovery.undoInterruptedRestore(in: dir)
        let manager = FileManager.default
        let entries = try manager.contentsOfDirectory(atPath: dir.path)
        let aside = try #require(entries.first { $0.hasPrefix(".set-aside-by-undo-") })
        #expect(
            manager.fileExists(
                atPath: dir.appendingPathComponent(aside).appendingPathComponent(foreign).path))
        let leftover = try? Data(contentsOf: dir.appendingPathComponent(foreign))
        #expect(leftover != Data("foreign".utf8))
        try await expectReplacedStoreBack(in: dir, archiveDir: archiveDir, key: key, clips: 2)
    }

    @Test("Undo finishes when an optional member of the replaced generation is gone")
    func undoToleratesMissingOptionalMember() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xB4)
        _ = try await makeInterruptedRestore(
            in: dir, archiveKey: key, currentKey: key, currentClips: 2, syncState: true)
        let backup = dir.appendingPathComponent(".replaced-by-restore-1-test", isDirectory: true)
        try FileManager.default.removeItem(
            at: backup.appendingPathComponent("sync-state.plist.poll"))

        try ArchivedStoreRecovery.undoInterruptedRestore(in: dir)
        #expect(!ArchivedStoreRecovery.hasInterruptedRestore(in: dir))
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        let reopened = try GRDBClipboardStore.encrypted(
            directory: dir, keychain: keychain, role: .owner, rawKeyAdoption: false)
        #expect(try await reopened.count() == 2)
    }

    @Test("Undo still refuses when the replaced database itself is gone")
    func undoRequiresReplacedDatabase() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xB5)
        _ = try await makeInterruptedRestore(
            in: dir, archiveKey: key, currentKey: key, currentClips: 2)
        let backup = dir.appendingPathComponent(".replaced-by-restore-1-test", isDirectory: true)
        try FileManager.default.removeItem(
            at: backup.appendingPathComponent(GRDBClipboardStore.databaseFilename))

        #expect(throws: (any Error).self) {
            try ArchivedStoreRecovery.undoInterruptedRestore(in: dir)
        }
        #expect(ArchivedStoreRecovery.hasInterruptedRestore(in: dir))
    }

    @Test("A cancel that lands after the journal is read stops the restore before any move")
    func cancelBetweenJournalReadAndLeaseWins() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xB6)
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-1700000008-0def", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: key)
            _ = try await archived.insert(
                ClipItem(kind: .text, preview: "archived", contentHash: "arc"),
                content: .text("archived"))
        }
        do {
            let current = try GRDBClipboardStore(directory: dir, passphrase: key)
            for index in 0..<2 {
                _ = try await current.insert(
                    ClipItem(kind: .text, preview: "now \(index)", contentHash: "n\(index)"),
                    content: .text("now \(index)"))
            }
        }
        for name in Self.syncStateNames {
            try Data("checkpoint".utf8).write(to: dir.appendingPathComponent(name))
        }
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first)
        try ArchivedStoreRecovery.scheduleRestore(archive, in: dir, keychain: keychain)

        let applied = try ArchivedStoreRecovery.applyPendingRestoreIfNeeded(
            in: dir, keychain: keychain,
            afterReadingJournal: { try ArchivedStoreRecovery.cancelPendingRestore(in: dir) })
        #expect(!applied)
        try await expectReplacedStoreBack(in: dir, archiveDir: archiveDir, key: key, clips: 2)
    }

    @Test("Undo refuses, moving nothing, when the swapped-in database's original is gone")
    func undoRefusesWhenReplacedDatabaseLeftBackup() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xB7)
        let archiveDir = try await makeInterruptedRestore(
            in: dir, archiveKey: key, currentKey: key, currentClips: 2, syncState: true)
        try advanceIntoSecondPhase(archiveDir, in: dir)
        let database = GRDBClipboardStore.databaseFilename
        let backup = dir.appendingPathComponent(".replaced-by-restore-1-test", isDirectory: true)
        try FileManager.default.removeItem(at: backup.appendingPathComponent(database))
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()

        #expect(throws: (any Error).self) {
            try ArchivedStoreRecovery.undoInterruptedRestore(in: dir)
        }
        #expect(ArchivedStoreRecovery.hasInterruptedRestore(in: dir))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(database).path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == before)
    }

    @Test("A cancel after the restore claimed its journal reports failure and the restore runs")
    func cancelAfterClaimLoses() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0xB8)
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-1700000009-0fed", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: key)
            _ = try await archived.insert(
                ClipItem(kind: .text, preview: "archived", contentHash: "arc"),
                content: .text("archived"))
        }
        do { _ = try GRDBClipboardStore(directory: dir, passphrase: key) }
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first)
        try ArchivedStoreRecovery.scheduleRestore(archive, in: dir, keychain: keychain)

        var cancelError: (any Error)?
        let applied = try ArchivedStoreRecovery.applyPendingRestoreIfNeeded(
            in: dir, keychain: keychain, afterReadingJournal: {},
            afterClaimingJournal: {
                do { try ArchivedStoreRecovery.cancelPendingRestore(in: dir) } catch {
                    cancelError = error
                }
            })
        #expect(applied)
        #expect(
            (cancelError as? ArchivedStoreRecovery.Failure)
                == ArchivedStoreRecovery.Failure.recoveryInProgress)
        #expect(!ArchivedStoreRecovery.hasPendingRestore(in: dir))
        let reopened = try GRDBClipboardStore.encrypted(
            directory: dir, keychain: keychain, role: .owner, rawKeyAdoption: false)
        #expect(try await reopened.count() == 1)
    }
}
