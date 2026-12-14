import Foundation
import Testing

@testable import GanchoKit

@Suite("ArchivedStoreRecovery — discover and restore preserved .unreadable-* stores")
struct ArchivedStoreRecoveryTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sampleKey(fill: UInt8) -> String {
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
    }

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
        try ArchivedStoreRecovery.restore(archive, into: dir, keychain: keychain)
        #expect(FileManager.default.fileExists(atPath: extraFile.path))
    }
}

private final class RecoveryMemoryKeychain: PassphraseKeychainOperations, @unchecked Sendable {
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
