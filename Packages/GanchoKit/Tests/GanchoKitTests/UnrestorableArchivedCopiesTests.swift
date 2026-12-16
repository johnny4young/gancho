import Foundation
import GRDB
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
        #expect(Set(offered.offered.keys) == [Self.unopenable, Self.replaced])
        #expect(offered.unchecked.isEmpty)

        let result = try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
            in: dir, offered: names(in: dir), keychain: keychain)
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
            ArchivedStoreRecovery.unrestorableArchivedCopies(in: dir, keychain: keychain)
                == ArchivedCopiesCheck(offered: [:]))
    }

    @Test("Keeps every unreadable archive while no key can check it")
    func keepsUnreadableArchivesWithoutAKey() async throws {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let noKey = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: nil, sync: nil))

        let check = ArchivedStoreRecovery.unrestorableArchivedCopies(in: dir, keychain: noKey)
        #expect(Set(check.offered.keys) == [Self.replaced])
        #expect(check.unchecked == [Self.restorable, Self.unopenable])
        let result = try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
            in: dir, offered: names(in: dir), keychain: noKey)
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
            ArchivedStoreRecovery.unrestorableArchivedCopies(in: dir, keychain: keychain)
                .offered.count == offered, sourceLocation: sourceLocation)
        let result = try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
            in: dir, offered: names(in: dir), keychain: keychain)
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

    private func keychain(local: String?, sync: String?) -> KeychainPassphraseStore {
        KeychainPassphraseStore(operations: RecoveryMemoryKeychain(local: local, sync: sync))
    }

    @Test("A check that could not read a key never hides the copies already shown")
    func uncheckedFoldersStayShown() async throws {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.removeItem(at: dir.appendingPathComponent(Self.replaced))
        let readable = keychain(local: Self.staleKey, sync: nil)
        let locked = KeychainPassphraseStore(
            operations: HalfFailingKeychain(
                key: Self.staleKey, failure: errSecInteractionNotAllowed, failsSynchronizable: true)
        )
        func check(_ keychain: KeychainPassphraseStore) -> ArchivedCopiesCheck {
            ArchivedStoreRecovery.unrestorableArchivedCopies(in: dir, keychain: keychain)
        }

        let shown = check(readable).offer(after: [:])
        #expect(Set(shown.keys) == [Self.restorable, Self.unopenable])
        let kept = try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
            in: dir, offered: Set(shown.keys), keychain: locked)
        #expect(kept == ArchivedCopiesDeletion())
        #expect(check(locked).offer(after: shown) == shown)
        // Nothing was offered yet, so an unchecked archive does not appear by itself.
        #expect(check(locked).offer(after: [:]).isEmpty)

        try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
            in: dir, offered: Set(shown.keys), keychain: readable)
        #expect(check(locked).offer(after: shown).isEmpty)
    }

    /// Adds an archive no key can be checked against: its database is empty.
    private func addUncheckableArchive(to dir: URL) throws -> String {
        let name = ".unreadable-1500000000-dddd"
        let archive = dir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        try Data().write(to: archive.appendingPathComponent("gancho.sqlite"))
        return name
    }

    @Test("An offered archive a new key opens leaves the offer beside an uncheckable one")
    func readableArchiveLeavesTheOffer() async throws {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let uncheckable = try addUncheckableArchive(to: dir)
        let shown = ArchivedStoreRecovery.unrestorableArchivedCopies(
            in: dir, keychain: keychain(local: Self.staleKey, sync: nil)
        ).offer(after: [:])
        #expect(Set(shown.keys) == [Self.restorable, Self.unopenable, Self.replaced])

        let synced = keychain(local: Self.staleKey, sync: Self.syncKey)
        let check = ArchivedStoreRecovery.unrestorableArchivedCopies(in: dir, keychain: synced)
        #expect(check.unchecked == [uncheckable])
        #expect(Set(check.offer(after: shown).keys) == [Self.unopenable, Self.replaced])

        let result = try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
            in: dir, offered: Set(shown.keys), keychain: synced)
        #expect(result.deleted.folders == 2)
        #expect(try names(in: dir).isSuperset(of: [Self.restorable, uncheckable]))
    }

    @Test("The delete leaves a qualifying archive that was not offered")
    func deletesOnlyWhatWasOffered() async throws {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let shown = ArchivedStoreRecovery.unrestorableArchivedCopies(
            in: dir, keychain: keychain(local: Self.staleKey, sync: Self.syncKey)
        ).offer(after: [:])

        // The key that opened the other archive goes away while the alert is open.
        let keyGone = keychain(local: Self.staleKey, sync: nil)
        let check = ArchivedStoreRecovery.unrestorableArchivedCopies(in: dir, keychain: keyGone)
        #expect(check.offered[Self.restorable] != nil)
        let result = try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
            in: dir, offered: Set(shown.keys), keychain: keyGone)
        #expect(result.deleted.folders == 2)
        #expect(try names(in: dir).contains(Self.restorable))
    }

    @Test("Sweeps an abandoned probe copy and leaves running probes and other folders")
    func sweepsAbandonedProbeCopies() throws {
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory
            .appendingPathComponent("gancho-sweep-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: temporary) }
        func folder(_ name: String, empty: Bool = false) throws -> URL {
            let url = temporary.appendingPathComponent(name, isDirectory: true)
            try manager.createDirectory(at: url, withIntermediateDirectories: true)
            if !empty { try Data([1]).write(to: url.appendingPathComponent("gancho.sqlite")) }
            return url
        }
        let abandoned = try folder("gancho-probe-\(UUID().uuidString)")
        let starting = try folder("gancho-probe-\(UUID().uuidString)", empty: true)
        let unrelated = try folder("gancho-probe-notes")

        let probe = ArchivedStoreRecovery.withProbeFolder(in: temporary) { running in
            let copy = running.appendingPathComponent("gancho.sqlite")
            manager.createFile(atPath: copy.path, contents: Data([1]))
            ArchivedStoreRecovery.sweepAbandonedProbeCopies(in: temporary)
            return manager.fileExists(atPath: copy.path) ? .wrongKey : .undetermined
        }
        #expect(probe == .wrongKey)
        #expect(
            Set(try manager.contentsOfDirectory(atPath: temporary.path))
                == [starting.lastPathComponent, unrelated.lastPathComponent])
        #expect(!manager.fileExists(atPath: abandoned.path))
    }

    @Test("A probe and a delete each sweep abandoned copies", arguments: [true, false])
    func sweepRuns(onProbe: Bool) async throws {
        let manager = FileManager.default
        let dir = try await makeStore()
        defer { try? manager.removeItem(at: dir) }
        let abandoned = manager.temporaryDirectory
            .appendingPathComponent("gancho-probe-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: abandoned, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: abandoned) }
        try Data([1]).write(to: abandoned.appendingPathComponent("gancho.sqlite"))

        if onProbe {
            let archive = dir.appendingPathComponent(Self.unopenable, isDirectory: true)
            try Data(count: 4096).write(to: archive.appendingPathComponent("gancho.sqlite-wal"))
            #expect(
                ArchivedStoreRecovery.probeKey(Self.staleKey, in: archive, expectedCipherMajor: 4)
                    == .wrongKey)
        } else {
            try ArchivedStoreRecovery.deleteArchivedCopies(in: dir)
        }
        #expect(!manager.fileExists(atPath: abandoned.path))
    }

    @Test("Keeps an archive whose sealed file could not be read")
    func keepsArchiveWithAnUnreadableSealedFile() async throws {
        let manager = FileManager.default
        let dir = try await makeStore()
        defer { try? manager.removeItem(at: dir) }
        let blobs = dir.appendingPathComponent("\(Self.unopenable)/blobs", isDirectory: true)
        let hash = try BlobStore(
            directory: blobs, encryptionKeyData: BlobStore.encryptionKeyData(for: Self.syncKey)
        ).write(Data("payload".utf8))
        try manager.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: blobs.appendingPathComponent(hash).path)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: Self.staleKey, sync: nil))

        try expectDeletes(in: dir, keychain: keychain, keeping: [Self.unopenable], offered: 2)
    }

    @Test("Unsealed files never crowd the sealed ones out of the sample")
    func samplesOnlySealedFiles() async throws {
        let dir = try await makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let blobs = dir.appendingPathComponent("\(Self.unopenable)/blobs", isDirectory: true)
        try BlobStore(
            directory: blobs, encryptionKeyData: BlobStore.encryptionKeyData(for: Self.staleKey)
        ).write(Data("payload".utf8))
        for index in 0..<8 {
            try Data([UInt8(index)]).write(to: blobs.appendingPathComponent("plain-\(index)"))
        }
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: Self.staleKey, sync: nil))

        try expectDeletes(in: dir, keychain: keychain, keeping: [Self.unopenable], offered: 2)
    }
}

extension UnrestorableArchivedCopiesTests {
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
                ).offered.count == 1)
            try ArchivedStoreRecovery.deleteUnrestorableArchivedCopies(
                in: dir, offered: names(in: dir), keychain: keychain, expectedCipherMajor: 5)
            #expect(try names(in: dir).isSuperset(of: [Self.restorable, Self.unopenable]))
        }

        @Test(
            "An archive whose key is proven right leaves the offer even if it can't be read",
            arguments: [true, false])
        func provenKeyLeavesTheOffer(bySealedBlob: Bool) async throws {
            let dir = try await makeStore()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = dir.appendingPathComponent(Self.restorable, isDirectory: true)
            let database = archive.appendingPathComponent("gancho.sqlite")
            if bySealedBlob {
                var bytes = try Data(contentsOf: database)
                bytes.replaceSubrange(0..<4096, with: Data(repeating: 0xA5, count: 4096))
                try bytes.write(to: database)
                try BlobStore(
                    directory: archive.appendingPathComponent("blobs", isDirectory: true),
                    encryptionKeyData: BlobStore.encryptionKeyData(for: Self.syncKey)
                ).write(Data("payload".utf8))
            } else {
                var configuration = Configuration()
                configuration.prepareDatabase {
                    try SQLCipherKeying.configure($0, key: Self.syncKey)
                }
                let queue = try DatabaseQueue(path: database.path, configuration: configuration)
                try await queue.write { try $0.execute(sql: "ALTER TABLE clip RENAME TO lost") }
                try queue.close()
            }
            let shown = ArchivedStoreRecovery.unrestorableArchivedCopies(
                in: dir, keychain: keychain(local: Self.staleKey, sync: nil)
            ).offer(after: [:])
            #expect(shown[Self.restorable] != nil)

            let check = ArchivedStoreRecovery.unrestorableArchivedCopies(
                in: dir, keychain: keychain(local: Self.staleKey, sync: Self.syncKey))
            #expect(check.unchecked.isEmpty)
            #expect(Set(check.offer(after: shown).keys) == [Self.unopenable, Self.replaced])
        }

        @Test("Probes an archive without taking a SQLite lock")
        func probesWithoutLocking() async throws {
            let dir = try await makeStore()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = dir.appendingPathComponent(Self.restorable, isDirectory: true)
            var configuration = Configuration()
            configuration.allowsUnsafeTransactions = true
            configuration.prepareDatabase { try SQLCipherKeying.configure($0, key: Self.syncKey) }
            let path = archive.appendingPathComponent("gancho.sqlite").path
            let holder = try DatabaseQueue(path: path, configuration: configuration)
            try await holder.writeWithoutTransaction { db in
                // Outside WAL, an exclusive transaction shuts every lock-taking reader out.
                try db.execute(sql: "PRAGMA journal_mode = DELETE")
                try db.execute(sql: "BEGIN EXCLUSIVE")
            }
            #expect(throws: DatabaseError.self) {
                try DatabaseQueue(path: path, configuration: configuration)
            }

            func probe(_ key: String) -> ArchivedStoreRecovery.KeyProbe {
                ArchivedStoreRecovery.probeKey(key, in: archive, expectedCipherMajor: 4)
            }
            #expect(probe(Self.syncKey) == .opens(clipCount: 1))
            #expect(probe(Self.staleKey) == .wrongKey)
            try await holder.writeWithoutTransaction { try $0.execute(sql: "ROLLBACK") }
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
