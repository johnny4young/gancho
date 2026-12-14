import Foundation
import Security
import Testing

@testable import GanchoKit

final class FakePassphraseKeychain: PassphraseKeychainOperations, @unchecked Sendable {
    private let lock = NSLock()
    var local: Data?
    var synchronized: Data?
    var malformedLocal = false
    var duplicateWinner: Data?
    var localReadStatus: OSStatus?
    var synchronizedReadStatus: OSStatus?
    private(set) var reads: [Bool] = []
    private(set) var adds = 0
    private(set) var deletes = 0

    init(
        local: Data? = nil,
        synchronized: Data? = nil,
        localReadStatus: OSStatus? = nil,
        synchronizedReadStatus: OSStatus? = nil
    ) {
        self.local = local
        self.synchronized = synchronized
        self.localReadStatus = localReadStatus
        self.synchronizedReadStatus = synchronizedReadStatus
    }

    func read(_ query: [String: Any]) -> (OSStatus, Data?) {
        lock.withLock {
            let sync = query[kSecAttrSynchronizable as String] as? Bool ?? false
            reads.append(sync)
            if !sync && malformedLocal { return (errSecSuccess, nil) }
            if !sync, let status = localReadStatus {
                return (status, nil)
            }
            if sync, let status = synchronizedReadStatus {
                return (status, nil)
            }
            let data = sync ? synchronized : local
            return (data == nil ? errSecItemNotFound : errSecSuccess, data)
        }
    }

    func add(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            adds += 1
            let sync = query[kSecAttrSynchronizable as String] as? Bool ?? false
            let stored = duplicateWinner ?? query[kSecValueData as String] as? Data
            if sync { synchronized = stored } else { local = stored }
            return duplicateWinner == nil ? errSecSuccess : errSecDuplicateItem
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            deletes += 1
            if let sync = query[kSecAttrSynchronizable as String] as? Bool {
                if sync { synchronized = nil } else { local = nil }
            } else {
                local = nil
                synchronized = nil
            }
            return errSecSuccess
        }
    }
}

@Suite("Passphrase Keychain failures — injected operations only")
struct PassphraseKeychainFailureTests {
    private let valid = Data(String(repeating: "a1", count: 32).utf8)

    @Test("Malformed preferred authority never deletes or falls through to another scope")
    func malformedPreferred() throws {
        for malformed in [Data([0xff]), Data(), Data("not-a-key".utf8)] {
            let fake = FakePassphraseKeychain(local: malformed, synchronized: valid)
            let store = KeychainPassphraseStore(operations: fake)
            #expect(throws: KeychainPassphraseStore.Failure.malformedKey) {
                try store.loadOrCreateKeyReportingFreshness()
            }
            #expect(fake.reads == [false])
            #expect(fake.adds == 0 && fake.deletes == 0)
            #expect(fake.local == malformed && fake.synchronized == valid)
        }
    }

    @Test("A successful non-Data read fails closed without touching stored authority")
    func unexpectedResultType() throws {
        let fake = FakePassphraseKeychain(synchronized: valid)
        fake.malformedLocal = true
        #expect(throws: KeychainPassphraseStore.Failure.malformedKey) {
            try KeychainPassphraseStore(operations: fake).loadOrCreateKey()
        }
        #expect(fake.adds == 0 && fake.deletes == 0)
        #expect(fake.synchronized == valid)
    }

    @Test("A malformed synchronizable key with no local key fails closed in place")
    func malformedSynchronized() throws {
        let malformed = Data("not-a-key".utf8)
        let fake = FakePassphraseKeychain(synchronized: malformed)
        #expect(throws: KeychainPassphraseStore.Failure.malformedKey) {
            try KeychainPassphraseStore(operations: fake).loadOrCreateKeyReportingFreshness()
        }
        #expect(fake.reads == [false, true])
        #expect(fake.adds == 0 && fake.deletes == 0)
        #expect(fake.local == nil && fake.synchronized == malformed)
    }

    @Test("Real absence creates once; duplicate first-launch contenders read the winner")
    func absenceAndDuplicate() throws {
        let empty = FakePassphraseKeychain()
        let store = KeychainPassphraseStore(operations: empty)
        #expect(try store.loadOrCreateKeyReportingFreshness().isFresh)
        #expect(try !store.loadOrCreateKeyReportingFreshness().isFresh)
        #expect(empty.adds == 1 && empty.deletes == 0)
        #expect(empty.local == nil && empty.synchronized != nil)

        let racing = FakePassphraseKeychain()
        racing.duplicateWinner = valid
        let result = try KeychainPassphraseStore(operations: racing)
            .loadOrCreateKeyReportingFreshness()
        #expect(result.key == String(data: valid, encoding: .utf8))
        #expect(!result.isFresh && racing.adds == 1 && racing.deletes == 0)
    }

    @Test("Valid preferred and synchronized keys remain byte-for-byte unchanged")
    func validLegacyAndFallback() throws {
        let uppercase = Data(String(repeating: "AB", count: 32).utf8)
        for fake in [
            FakePassphraseKeychain(local: uppercase, synchronized: valid),
            FakePassphraseKeychain(synchronized: valid)
        ] {
            let expected = fake.local ?? valid
            let result = try KeychainPassphraseStore(operations: fake)
                .loadOrCreateKeyReportingFreshness()
            #expect(result.key == String(data: expected, encoding: .utf8))
            #expect(!result.isFresh && fake.adds == 0 && fake.deletes == 0)
        }
        #expect(!KeychainPassphraseStore.isStoredKey(String(repeating: "é", count: 64)))
        let validString = try #require(String(bytes: valid, encoding: .utf8))
        #expect(!KeychainPassphraseStore.isStoredKey(validString + "\n"))
    }

    @Test("loadExistingKey fails closed with keyUnreachable on missing entitlement without adding")
    func loadExistingKeyMissingEntitlementFailsClosed() throws {
        for status in [errSecMissingEntitlement, errSecNotAvailable] {
            let syncBlocked = FakePassphraseKeychain(
                synchronized: valid, synchronizedReadStatus: status)
            #expect(throws: KeychainPassphraseStore.Failure.keyUnreachable) {
                try KeychainPassphraseStore(operations: syncBlocked).loadExistingKey()
            }
            #expect(syncBlocked.reads == [false, true])
            #expect(syncBlocked.adds == 0 && syncBlocked.deletes == 0)
            #expect(syncBlocked.local == nil)

            let localBlocked = FakePassphraseKeychain(
                synchronized: valid, localReadStatus: status)
            #expect(throws: KeychainPassphraseStore.Failure.keyUnreachable) {
                try KeychainPassphraseStore(operations: localBlocked).loadExistingKey()
            }
            #expect(localBlocked.reads == [false])
            #expect(localBlocked.adds == 0 && localBlocked.deletes == 0)
        }
    }

    @Test("loadExistingKey returns nil when truly absent and never generates a key")
    func loadExistingKeyAbsentDoesNotCreate() throws {
        let fake = FakePassphraseKeychain()
        let store = KeychainPassphraseStore(operations: fake)
        #expect(try store.loadExistingKey() == nil)
        #expect(fake.reads == [false, true])
        #expect(fake.adds == 0 && fake.deletes == 0)
    }

    @Test("loadExistingKey returns device-local key without failing on unreachable sync scope")
    func loadExistingKeyPrefersLocalKey() throws {
        let fake = FakePassphraseKeychain(
            local: valid, synchronizedReadStatus: errSecMissingEntitlement)
        let store = KeychainPassphraseStore(operations: fake)
        #expect(try store.loadExistingKey() == String(data: valid, encoding: .utf8))
        #expect(fake.reads == [false])
        #expect(fake.adds == 0)
    }
}
