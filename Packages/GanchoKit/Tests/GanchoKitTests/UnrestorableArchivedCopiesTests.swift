import Foundation
import Security
import Testing

@testable import GanchoKit

@Suite("ArchivedStoreRecovery — delete only what no restore can use")
struct UnrestorableArchivedCopiesTests {
    static let restorable = ".unreadable-1700000000-aaaa"
    static let unopenable = ".unreadable-1600000000-bbbb"
    static let replaced = ".replaced-by-restore-1700000001-cccc"
    static let syncKey = String(repeating: "21", count: 32)

    func makeStore() async throws -> URL {
        let manager = FileManager.default
        let dir = manager.temporaryDirectory
            .appendingPathComponent("gancho-unrestorable-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, key) in [
            (Self.restorable, Self.syncKey), (Self.unopenable, String(repeating: "ee", count: 32))
        ] {
            let archive = dir.appendingPathComponent(name, isDirectory: true)
            try manager.createDirectory(at: archive, withIntermediateDirectories: true)
            let store = try GRDBClipboardStore(directory: archive, passphrase: key)
            _ = try await store.insert(
                ClipItem(kind: .text, preview: "kept", contentHash: name),
                content: .text("kept"))
        }
        let replaced = dir.appendingPathComponent(Self.replaced, isDirectory: true)
        try manager.createDirectory(at: replaced, withIntermediateDirectories: true)
        try Data(count: 4096).write(to: replaced.appendingPathComponent("gancho.sqlite"))
        return dir
    }

    private func names(in dir: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
    }

    @Test("Leaves an archive a reachable key opens out of the size and the delete")
    func keepsRestorableArchive() async throws {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(
                local: String(repeating: "99", count: 32), sync: Self.syncKey))

        #expect(
            ArchivedStoreRecovery.deletableArchivedCopies(in: dir, keychain: keychain).folders == 3)
        let offered = ArchivedStoreRecovery.unrestorableArchivedCopies(in: dir, keychain: keychain)
        #expect(offered.folders == 2)

        let result = try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
            in: dir, keychain: keychain)
        #expect(result.deleted.folders == 2)
        #expect(result.failedFolders == 0)
        let left = try names(in: dir)
        #expect(left.contains(Self.restorable))
        #expect(!left.contains(Self.unopenable))
        #expect(!left.contains(Self.replaced))
        #expect(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).map(\.id) == [
                Self.restorable
            ])
        #expect(
            ArchivedStoreRecovery.unrestorableArchivedCopies(in: dir, keychain: keychain) == .none)
    }

    @Test("Keeps every unreadable archive while no key can check it")
    func keepsUnreadableArchivesWithoutAKey() async throws {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let noKey = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: nil, sync: nil))

        #expect(ArchivedStoreRecovery.unrestorableArchivedCopies(in: dir, keychain: noKey) == .none)
        let result = try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
            in: dir, keychain: noKey)
        #expect(result.deleted.folders == 1)
        let left = try names(in: dir)
        #expect(left.isSuperset(of: [Self.restorable, Self.unopenable]))
        #expect(!left.contains(Self.replaced))
    }

    private static let staleKey = String(repeating: "99", count: 32)

    /// The size and the delete must agree on `offered` folders, and `kept` must survive.
    private func expectDeletes(
        in dir: URL, keychain: KeychainPassphraseStore, keeping kept: Set<String>,
        offered: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        #expect(
            ArchivedStoreRecovery.unrestorableArchivedCopies(in: dir, keychain: keychain).folders
                == offered, sourceLocation: sourceLocation)
        let result = try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
            in: dir, keychain: keychain)
        #expect(result.deleted.folders == offered, sourceLocation: sourceLocation)
        #expect(try names(in: dir).isSuperset(of: kept), sourceLocation: sourceLocation)
    }

    @Test(
        "Keeps every unreadable archive when one Keychain scope fails to answer",
        arguments: [
            (errSecInteractionNotAllowed, true), (errSecInteractionNotAllowed, false),
            (errSecNotAvailable, true), (errSecMissingEntitlement, true)
        ])
    func keepsArchivesWhenAKeychainReadFails(
        status: OSStatus, failsSynchronizable: Bool
    )
        async throws
    {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = KeychainPassphraseStore(
            operations: HalfFailingKeychain(
                key: Self.staleKey, failure: status, failsSynchronizable: failsSynchronizable))

        try expectDeletes(
            in: dir, keychain: keychain, keeping: [Self.restorable, Self.unopenable], offered: 1)
    }

    @Test(
        "Keeps an archive whose files could not be read or copied",
        arguments: ["gancho.sqlite", "gancho.sqlite-wal"])
    func keepsArchiveWhenTheProbeFailsToRead(blocked file: String) async throws {
        let manager = FileManager.default
        let dir = try await makeStore()
        defer { try? manager.removeItem(at: dir) }
        let blocked = dir.appendingPathComponent("\(Self.restorable)/\(file)")
        if file.hasSuffix("-wal") {
            // A WAL with data sends the probe through a temporary copy.
            try Data(count: 4096).write(to: blocked)
        }
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blocked.path)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: Self.staleKey, sync: Self.syncKey))

        try expectDeletes(
            in: dir, keychain: keychain, keeping: [Self.restorable], offered: 2)
    }

    @Test("Offers an archive that no stored key opens")
    func offersArchiveEveryKeyFailsToOpen() async throws {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: Self.staleKey, sync: nil))

        try expectDeletes(in: dir, keychain: keychain, keeping: [], offered: 3)
        let left = try names(in: dir)
        #expect(left.isDisjoint(with: [Self.restorable, Self.unopenable, Self.replaced]))
    }

    enum OddDatabase: CaseIterable, Sendable { case plaintext, empty, cutShort }

    @Test(
        "Keeps an archive whose database does not look like a whole encrypted file",
        arguments: OddDatabase.allCases)
    func keepsArchiveWithAnOddDatabase(_ odd: OddDatabase) async throws {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = dir.appendingPathComponent("\(Self.unopenable)/gancho.sqlite")
        var bytes = try Data(contentsOf: database)
        switch odd {
        case .plaintext: bytes.replaceSubrange(0..<16, with: Data("SQLite format 3\u{0}".utf8))
        case .empty: bytes = Data()
        case .cutShort: bytes.removeLast(100)
        }
        try bytes.write(to: database)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: Self.staleKey, sync: nil))

        try expectDeletes(in: dir, keychain: keychain, keeping: [Self.unopenable], offered: 2)
    }

    @Test(
        "Keeps a damaged archive only when a stored key opens one of its sealed files",
        arguments: [true, false])
    func sealedFileProvesTheKey(sealedByStoredKey: Bool) async throws {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = dir.appendingPathComponent(Self.unopenable, isDirectory: true)
        let database = archive.appendingPathComponent("gancho.sqlite")
        var bytes = try Data(contentsOf: database)
        bytes.replaceSubrange(0..<4096, with: Data(repeating: 0xA5, count: 4096))
        try bytes.write(to: database)
        let blobs = archive.appendingPathComponent("blobs", isDirectory: true)
        let sealingKey = sealedByStoredKey ? Self.staleKey : Self.syncKey
        try BlobStore(
            directory: blobs, encryptionKeyData: BlobStore.encryptionKeyData(for: sealingKey)
        ).write(Data("payload".utf8))
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: Self.staleKey, sync: nil))

        try expectDeletes(
            in: dir, keychain: keychain, keeping: sealedByStoredKey ? [Self.unopenable] : [],
            offered: sealedByStoredKey ? 2 : 3)
    }

    @Test("No probe starts while the app is suspended", arguments: [false, true])
    func suspendedProbeIsUndetermined(throughTemporaryCopy: Bool) async throws {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = dir.appendingPathComponent(Self.unopenable, isDirectory: true)
        if throughTemporaryCopy {
            try Data(count: 4096).write(to: archive.appendingPathComponent("gancho.sqlite-wal"))
        }
        let lifecycle = StoreOwnershipLifecycle()
        func probe() -> ArchivedStoreRecovery.KeyProbe {
            ArchivedStoreRecovery.probeKey(
                Self.staleKey, in: archive, expectedCipherMajor: 4, lifecycle: lifecycle)
        }

        #expect(probe() == .wrongKey)
        lifecycle.suspend()
        #expect(probe() == .undetermined)
        lifecycle.resume()
        #expect(probe() == .wrongKey)
    }

    #if SQLITE_HAS_CODEC
        @Test("Keeps every unreadable archive when the linked SQLCipher major differs")
        func keepsArchivesOnACipherVersionMismatch() async throws {
            let dir = try await makeStore()
            defer { try? FileManager.default.removeItem(at: dir) }
            let keychain = KeychainPassphraseStore(
                operations: RecoveryMemoryKeychain(local: Self.staleKey, sync: nil))

            #expect(
                ArchivedStoreRecovery.unrestorableArchivedCopies(
                    in: dir, keychain: keychain, expectedCipherMajor: 5
                ).folders == 1)
            try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
                in: dir, keychain: keychain, expectedCipherMajor: 5)
            #expect(try names(in: dir).isSuperset(of: [Self.restorable, Self.unopenable]))
        }

        @Test("Keeps an archive only the raw form of a stored key opens")
        func keepsArchiveOnlyTheRawKeyFormOpens() async throws {
            let dir = try await makeStore()
            defer { try? FileManager.default.removeItem(at: dir) }
            let name = ".unreadable-1700000004-beef"
            let archive = dir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
            let raw = try #require(GRDBClipboardStore.rawKeyLiteral(for: Self.staleKey))
            _ = try GRDBClipboardStore(directory: archive, passphrase: raw)
            let keychain = KeychainPassphraseStore(
                operations: RecoveryMemoryKeychain(local: Self.staleKey, sync: nil))

            try expectDeletes(in: dir, keychain: keychain, keeping: [name], offered: 3)
        }
    #endif
}

/// One scope answers with a key; the other fails with a fixed status.
private struct HalfFailingKeychain: PassphraseKeychainOperations {
    let key: String
    let failure: OSStatus
    let failsSynchronizable: Bool

    func read(_ query: [String: Any]) -> (OSStatus, Data?) {
        let isSync = (query[kSecAttrSynchronizable as String] as? Bool) == true
        return isSync == failsSynchronizable ? (failure, nil) : (errSecSuccess, Data(key.utf8))
    }

    func add(_ query: [String: Any]) -> OSStatus { errSecDuplicateItem }
    func delete(_ query: [String: Any]) -> OSStatus { errSecSuccess }
}
