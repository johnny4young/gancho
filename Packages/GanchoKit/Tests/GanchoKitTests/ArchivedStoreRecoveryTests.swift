import Foundation
import Testing

@testable import GanchoKit

@Suite("ArchivedStoreRecovery — discover and restore preserved .unreadable-* stores")
struct ArchivedStoreRecoveryTests {
    func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func sampleKey(fill: UInt8) -> String {
        String(repeating: String(format: "%02x", fill), count: 32)
    }

    @Test("Discovers archived store readable with synchronizable key and reports clip count")
    func discoversReadableArchive() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let syncKey = sampleKey(fill: 0x21)
        let localKey = sampleKey(fill: 0x99)
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-1700000000-abcd", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: syncKey)
            _ = try await archived.insert(
                ClipItem(kind: .text, preview: "alpha", contentHash: "a"),
                content: .text("alpha"))
            _ = try await archived.insert(
                ClipItem(kind: .text, preview: "beta", contentHash: "b"),
                content: .text("beta"))
        }

        // Also seed an undecryptable archive that must be ignored.
        let wrongArchive = dir.appendingPathComponent(
            ".unreadable-1600000000-xxxx", isDirectory: true)
        try FileManager.default.createDirectory(at: wrongArchive, withIntermediateDirectories: true)
        do {
            let other = try GRDBClipboardStore(
                directory: wrongArchive, passphrase: sampleKey(fill: 0xEE))
            _ = try await other.insert(
                ClipItem(kind: .text, preview: "other", contentHash: "o"),
                content: .text("other"))
        }

        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: localKey, sync: syncKey))
        let discovered = ArchivedStoreRecovery.discover(in: dir, keychain: keychain)
        #expect(discovered.count == 1)
        #expect(discovered.first?.id == ".unreadable-1700000000-abcd")
        #expect(discovered.first?.clipCount == 2)
        #expect(discovered.first?.keySource == .synchronizable)
    }

    @Test("Scheduled restore applies on next owner open and preserves replaced store")
    func scheduledRestoreAppliesOnOwnerOpen() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let syncKey = sampleKey(fill: 0x31)
        let localKey = sampleKey(fill: 0x41)
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-1700000001-cafe", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: syncKey)
            _ = try await archived.insert(
                ClipItem(kind: .text, preview: "recovered clip", contentHash: "rec"),
                content: .text("recovered clip"))
        }
        // Match real `.unreadable-*` archives created by StoreGenerationRecovery.archive,
        // which move only database/blob members (never `.store-ownership.sqlite*`).
        for ownershipFile in [
            ".store-ownership.sqlite", ".store-ownership.sqlite-wal", ".store-ownership.sqlite-shm"
        ] {
            try? FileManager.default.removeItem(
                at: archiveDir.appendingPathComponent(ownershipFile))
        }

        // Create an empty active DB encrypted with the local key (simulating post-bug state).
        do {
            _ = try GRDBClipboardStore(directory: dir, passphrase: localKey)
        }
        let syncStateNames = ["sync-state.plist", "sync-state.plist.poll"]
        for name in syncStateNames {
            try Data("checkpoint".utf8).write(to: dir.appendingPathComponent(name))
        }

        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: localKey, sync: syncKey))
        let archives = ArchivedStoreRecovery.discover(in: dir, keychain: keychain)
        let target = try #require(archives.first)

        try ArchivedStoreRecovery.scheduleRestore(target, in: dir, keychain: keychain)
        #expect(ArchivedStoreRecovery.hasPendingRestore(in: dir))

        // Next `.owner` open applies the restore before opening, falls back from
        // localKey to syncKey, and surfaces the recovered clip.
        let reopened = try GRDBClipboardStore.encrypted(
            directory: dir, keychain: keychain, role: .owner, rawKeyAdoption: false)
        #expect(!ArchivedStoreRecovery.hasPendingRestore(in: dir))
        #expect(try await reopened.count() == 1)

        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(entries.contains { $0.hasPrefix(".replaced-by-restore-") })
        #expect(!entries.contains(".unreadable-1700000001-cafe"))
        // Sync checkpoints follow the replaced generation, so the next sync refetches.
        let backup = try #require(entries.first { $0.hasPrefix(".replaced-by-restore-") })
        for name in syncStateNames {
            #expect(!entries.contains(name))
            #expect(
                FileManager.default.fileExists(
                    atPath: dir.appendingPathComponent(backup).appendingPathComponent(name).path))
        }
    }

    /// Leaves `dir` as a crash after phase 1 would: the replaced generation in
    /// its backup, the archive untouched, and the in-progress journal on disk.
    /// `phaseOneMoves` stops phase 1 after that many members instead.
    func makeInterruptedRestore(
        in dir: URL, archiveKey: String, currentKey: String, currentClips: Int = 0,
        phaseOneMoves: Int? = nil, syncState: Bool = false
    ) async throws -> URL {
        let manager = FileManager.default
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-1700000003-dead", isDirectory: true)
        try manager.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: archiveKey)
            _ = try await archived.insert(
                ClipItem(kind: .text, preview: "kept", contentHash: "kept"), content: .text("kept"))
        }
        do {
            let current = try GRDBClipboardStore(directory: dir, passphrase: currentKey)
            for index in 0..<currentClips {
                _ = try await current.insert(
                    ClipItem(kind: .text, preview: "original \(index)", contentHash: "o\(index)"),
                    content: .text("original \(index)"))
            }
        }
        if syncState {
            for name in Self.syncStateNames {
                try Data("checkpoint".utf8).write(to: dir.appendingPathComponent(name))
            }
        }
        let members = StoreGenerationRecovery.members
        let archiveMembers = members.filter {
            manager.fileExists(atPath: archiveDir.appendingPathComponent($0).path)
        }
        let currentMembers = (members + Self.syncStateNames).filter {
            manager.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
        let backup = dir.appendingPathComponent(".replaced-by-restore-1-test", isDirectory: true)
        try manager.createDirectory(at: backup, withIntermediateDirectories: false)
        for member in currentMembers.prefix(phaseOneMoves ?? currentMembers.count) {
            try manager.moveItem(
                at: dir.appendingPathComponent(member), to: backup.appendingPathComponent(member))
        }
        let journal: [String: Any] = [
            "archiveName": archiveDir.lastPathComponent, "backupName": backup.lastPathComponent,
            "currentMembers": currentMembers, "archiveMembers": archiveMembers
        ]
        try JSONSerialization.data(withJSONObject: journal).write(
            to: dir.appendingPathComponent(ArchivedStoreRecovery.inProgressJournalName))
        return archiveDir
    }

    @Test("A restore that cannot finish keeps every open away from the half-swapped store")
    func unfinishedRestoreBlocksOpens() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0x51)
        _ = try await makeInterruptedRestore(in: dir, archiveKey: key, currentKey: key)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: nil, sync: key))
        // An empty file is a valid empty database: opening it would hide the archive.
        try Data().write(to: dir.appendingPathComponent(GRDBClipboardStore.databaseFilename))

        #expect(throws: (any Error).self) {
            _ = try GRDBClipboardStore.encrypted(
                directory: dir, keychain: keychain, role: .owner, rawKeyAdoption: false)
        }
        #expect(throws: (any Error).self) {
            _ = try GRDBClipboardStore.encrypted(
                directory: dir, keychain: keychain, role: .auxiliary, rawKeyAdoption: false,
                brokerKeyProvider: { nil })
        }
        #expect(ArchivedStoreRecovery.hasInterruptedRestore(in: dir))
    }

    @Test("A restore interrupted during the second phase finishes on the next owner open")
    func interruptedSecondPhaseFinishes() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0x55)
        let archiveDir = try await makeInterruptedRestore(in: dir, archiveKey: key, currentKey: key)
        let database = GRDBClipboardStore.databaseFilename
        try FileManager.default.moveItem(
            at: archiveDir.appendingPathComponent(database),
            to: dir.appendingPathComponent(database))
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: nil, sync: key))

        let reopened = try GRDBClipboardStore.encrypted(
            directory: dir, keychain: keychain, role: .owner, rawKeyAdoption: false)
        #expect(try await reopened.count() == 1)
        #expect(!ArchivedStoreRecovery.hasPendingRestore(in: dir))
    }

    @Test("A scheduled restore survives a launch where no key is reachable")
    func pendingRestoreKeptWhileKeysUnreachable() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0x65)
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-1700000005-f00d", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: key)
            _ = try await archived.insert(
                ClipItem(kind: .text, preview: "later", contentHash: "later"),
                content: .text("later"))
        }
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: nil, sync: key))
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first)
        try ArchivedStoreRecovery.scheduleRestore(archive, in: dir, keychain: keychain)

        let locked = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: nil, sync: nil))
        #expect(try !ArchivedStoreRecovery.applyPendingRestoreIfNeeded(in: dir, keychain: locked))
        #expect(ArchivedStoreRecovery.hasPendingRestore(in: dir))
        #expect(!ArchivedStoreRecovery.hasInterruptedRestore(in: dir))
    }

    @Test("Resume refuses a member that appeared at its destination")
    func resumeRejectsOccupiedDestination() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = sampleKey(fill: 0x61)
        let archiveDir = try await makeInterruptedRestore(in: dir, archiveKey: key, currentKey: key)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: nil, sync: key))
        let database = dir.appendingPathComponent(GRDBClipboardStore.databaseFilename)
        try Data().write(to: database)

        #expect(throws: (any Error).self) {
            try ArchivedStoreRecovery.applyPendingRestoreIfNeeded(in: dir, keychain: keychain)
        }
        #expect(ArchivedStoreRecovery.hasPendingRestore(in: dir))
        #expect(
            FileManager.default.fileExists(
                atPath: archiveDir.appendingPathComponent(GRDBClipboardStore.databaseFilename).path)
        )
    }

    #if SQLITE_HAS_CODEC
        @Test("Discovery skips an archive only a raw-key open could read")
        func discoverySkipsRawKeyArchiveWithoutAdoption() async throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let key = sampleKey(fill: 0x71)
            let raw = try #require(GRDBClipboardStore.rawKeyLiteral(for: key))
            let archiveDir = dir.appendingPathComponent(
                ".unreadable-1700000004-beef", isDirectory: true)
            try FileManager.default.createDirectory(
                at: archiveDir, withIntermediateDirectories: true)
            do {
                let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: raw)
                _ = try await archived.insert(
                    ClipItem(kind: .text, preview: "raw", contentHash: "raw"),
                    content: .text("raw"))
            }
            let keychain = KeychainPassphraseStore(
                operations: RecoveryMemoryKeychain(local: nil, sync: key))
            #expect(!GRDBClipboardStore.rawKeyAdoptionEnabled())
            #expect(ArchivedStoreRecovery.discover(in: dir, keychain: keychain).isEmpty)
        }

        @Test("The broker picks the key that opens the live store while its WAL is busy")
        func brokerMatchesLiveStoreKey() async throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let syncKey = sampleKey(fill: 0x81)
            let staleLocal = sampleKey(fill: 0x91)
            let live = try GRDBClipboardStore(directory: dir, passphrase: syncKey)
            _ = try await live.insert(
                ClipItem(kind: .text, preview: "live", contentHash: "live"), content: .text("live"))
            let wal = dir.appendingPathComponent("gancho.sqlite-wal")
            #expect(((try? wal.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0)

            let keychain = KeychainPassphraseStore(
                operations: RecoveryMemoryKeychain(local: staleLocal, sync: syncKey))
            #expect(keychain.loadReachableKeyForBroker(matching: dir) == syncKey)
            #expect(try await live.count() == 1)
        }
    #endif

    @Test("Rejects traversal or non-archive names")
    func rejectsUnsafeArchiveNames() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: sampleKey(fill: 0x11), sync: nil))

        let bad = RecoverableStoreArchive(
            id: "../outside",
            url: dir.appendingPathComponent("../outside"),
            archivedAt: Date(),
            clipCount: 1,
            keySource: .local)
        #expect(throws: ArchivedStoreRecovery.Failure.invalidArchiveName) {
            try ArchivedStoreRecovery.scheduleRestore(bad, in: dir, keychain: keychain)
        }
        let emptySuffix = RecoverableStoreArchive(
            id: ".unreadable-",
            url: dir.appendingPathComponent(".unreadable-"),
            archivedAt: Date(),
            clipCount: 1,
            keySource: .local)
        #expect(throws: ArchivedStoreRecovery.Failure.invalidArchiveName) {
            try ArchivedStoreRecovery.scheduleRestore(emptySuffix, in: dir, keychain: keychain)
        }
    }

    @Test("Restore keeps non-member files inside the archive directory instead of deleting them")
    func restorePreservesNonMemberFiles() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = sampleKey(fill: 0x77)
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-1700000009-keep", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: key)
            _ = try await archived.insert(
                ClipItem(kind: .text, preview: "kept", contentHash: "k"),
                content: .text("kept"))
        }
        let extraFile = archiveDir.appendingPathComponent("notes.txt")
        try Data("keep-me".utf8).write(to: extraFile)

        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first)
        try ArchivedStoreRecovery.restore(archiveNamed: archive.id, into: dir, keychain: keychain)
        #expect(FileManager.default.fileExists(atPath: extraFile.path))
    }

    @Test(
        "applyPendingRestoreIfNeeded does not release a claimed journal while an exclusive lease is held"
    )
    func releaseClaimedJournalRequiresExclusiveLease() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = sampleKey(fill: 0x55)
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-1700000010-claim", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: key)
            _ = try await archived.insert(
                ClipItem(kind: .text, preview: "claimed", contentHash: "c"),
                content: .text("claimed"))
        }
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first)
        try ArchivedStoreRecovery.scheduleRestore(archive, in: dir, keychain: keychain)

        let claimedURL = dir.appendingPathComponent(ArchivedStoreRecovery.claimedRestoreJournalName)
        let pendingURL = dir.appendingPathComponent(ArchivedStoreRecovery.pendingRestoreJournalName)

        // Simulate an active restore holding the exclusive lease after claiming the journal.
        do {
            let activeLease = try StoreGenerationLease(in: dir, exclusive: true)
            defer { activeLease.release() }
            #expect(ArchivedStoreRecovery.claimPendingJournal(naming: archive.id, in: dir))
            #expect(FileManager.default.fileExists(atPath: claimedURL.path))
            #expect(!FileManager.default.fileExists(atPath: pendingURL.path))

            #expect(throws: StoreProcessOwnership.Failure.busy) {
                try ArchivedStoreRecovery.applyPendingRestoreIfNeeded(in: dir, keychain: keychain)
            }
            // The active restore's claimed journal must remain untouched.
            #expect(FileManager.default.fileExists(atPath: claimedURL.path))
            #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
        }

        // Once the lease is gone (e.g. crashed restore), reclaiming succeeds and restores.
        #expect(try ArchivedStoreRecovery.applyPendingRestoreIfNeeded(in: dir, keychain: keychain))
        #expect(!FileManager.default.fileExists(atPath: claimedURL.path))
        #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
    }
}

final class RecoveryMemoryKeychain: PassphraseKeychainOperations, @unchecked Sendable {
    private let local: Data?
    private let sync: Data?

    init(local: String?, sync: String?) {
        self.local = local.map { Data($0.utf8) }
        self.sync = sync.map { Data($0.utf8) }
    }

    func read(_ query: [String: Any]) -> (OSStatus, Data?) {
        let isSync = (query[kSecAttrSynchronizable as String] as? Bool) == true
        if let value = isSync ? sync : local {
            return (errSecSuccess, value)
        }
        return (errSecItemNotFound, nil)
    }

    func add(_ query: [String: Any]) -> OSStatus { errSecDuplicateItem }
    func delete(_ query: [String: Any]) -> OSStatus { errSecSuccess }
}
