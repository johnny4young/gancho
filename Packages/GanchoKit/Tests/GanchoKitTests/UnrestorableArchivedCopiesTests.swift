import Foundation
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
}
