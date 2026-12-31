import Foundation
import Security
import Testing

@testable import GanchoKit

private final class CountingMemoryKeychain: PassphraseKeychainOperations, @unchecked Sendable {
    private let local: Data?
    private let sync: Data?
    private let status: OSStatus?
    private(set) var addCalls = 0

    init(local: String?, sync: String? = nil, status: OSStatus? = nil) {
        self.local = local.map { Data($0.utf8) }
        self.sync = sync.map { Data($0.utf8) }
        self.status = status
    }

    func read(_ query: [String: Any]) -> (OSStatus, Data?) {
        if let status { return (status, nil) }
        let isSync = (query[kSecAttrSynchronizable as String] as? Bool) == true
        if let value = isSync ? sync : local { return (errSecSuccess, value) }
        return (errSecItemNotFound, nil)
    }

    func add(_ query: [String: Any]) -> OSStatus {
        addCalls += 1
        return errSecSuccess
    }

    func delete(_ query: [String: Any]) -> OSStatus { errSecSuccess }
}

@Suite("StoreContentKey — auxiliary safe loading")
struct StoreContentKeyTests {
    @Test("loadExisting returns nil without creating a key when missing")
    func missingReturnsNilWithoutAdd() throws {
        let fake = CountingMemoryKeychain(local: nil, sync: nil)
        let store = KeychainPassphraseStore(operations: fake)
        let key = try StoreContentKey.loadExisting(using: store)
        #expect(key == nil)
        #expect(fake.addCalls == 0)
    }

    @Test("loadExisting derives the exact same bytes as load when present")
    func presentMatchesLoad() throws {
        let passphrase = try KeychainPassphraseStore.generateKey()
        let fake = CountingMemoryKeychain(local: passphrase)
        let store = KeychainPassphraseStore(operations: fake)
        let existing = try #require(try StoreContentKey.loadExisting(using: store))
        let loaded = try StoreContentKey.load(using: store)
        #expect(existing == loaded)
        #expect(existing == BlobStore.encryptionKeyData(for: passphrase))
        #expect(fake.addCalls == 0)
    }

    @Test("loadExisting propagates unreachable keychain errors instead of returning nil")
    func unreachableThrows() {
        let fake = CountingMemoryKeychain(local: nil, status: errSecInteractionNotAllowed)
        let store = KeychainPassphraseStore(operations: fake)
        #expect(throws: (any Error).self) {
            _ = try StoreContentKey.loadExisting(using: store)
        }
    }
}
