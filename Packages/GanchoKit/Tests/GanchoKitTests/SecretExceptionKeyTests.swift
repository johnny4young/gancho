import CryptoKit
import Foundation
import Security
import Testing

@testable import GanchoKit

private final class MemoryKeychain: PassphraseKeychainOperations, @unchecked Sendable {
    private let lock = NSLock()
    var stored: Data?
    var readStatus: OSStatus?
    var addStatus: OSStatus?
    /// Stored by "another process" between this process's miss and its add.
    var racingWinner: Data?

    func read(_ query: [String: Any]) -> (OSStatus, Data?) {
        lock.withLock {
            if let readStatus { return (readStatus, nil) }
            return stored.map { (errSecSuccess, $0) } ?? (errSecItemNotFound, nil)
        }
    }

    func add(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            if let racingWinner {
                stored = racingWinner
                return errSecDuplicateItem
            }
            if let addStatus { return addStatus }
            stored = query[kSecValueData as String] as? Data
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus { errSecSuccess }
}

@Suite("Secret exception key — keyed, fail-closed exception hashes")
struct SecretExceptionKeyTests {
    @Test("The key is created once and reused")
    func createsAndReuses() throws {
        let keychain = MemoryKeychain()
        let store = SecretExceptionKeyStore(accessGroup: nil, operations: keychain)
        let first = try #require(store.loadOrCreateKey())
        #expect(store.loadOrCreateKey() == first)
        #expect(keychain.stored?.count == SecretExceptionKey.byteCount)
    }

    @Test("A first-launch race converges on the winner's key")
    func raceConverges() throws {
        let keychain = MemoryKeychain()
        let winner = Data(repeating: 9, count: SecretExceptionKey.byteCount)
        keychain.racingWinner = winner
        let store = SecretExceptionKeyStore(accessGroup: "group", operations: keychain)
        #expect(store.loadOrCreateKey() == SecretExceptionKey(bytes: winner))
    }

    @Test("Only a Keychain locked before first unlock is worth retrying")
    func lockedKeychainIsRetryable() throws {
        let keychain = MemoryKeychain()
        let store = SecretExceptionKeyStore(accessGroup: nil, operations: keychain)
        keychain.readStatus = errSecInteractionNotAllowed
        #expect(store.loadKey() == .locked)
        keychain.readStatus = nil
        keychain.addStatus = errSecInteractionNotAllowed
        #expect(store.loadKey() == .locked)
        keychain.addStatus = nil
        #expect(try #require(store.loadKey().key).bytes.count == SecretExceptionKey.byteCount)

        let denied = MemoryKeychain()
        denied.readStatus = errSecAuthFailed
        #expect(
            SecretExceptionKeyStore(accessGroup: nil, operations: denied).loadKey() == .unavailable)
        let malformed = MemoryKeychain()
        malformed.stored = Data(repeating: 1, count: 4)
        #expect(
            SecretExceptionKeyStore(accessGroup: nil, operations: malformed).loadKey()
                == .unavailable)
    }

    @Test("An unreadable, unwritable, or malformed key yields no key")
    func failsClosed() {
        let locked = MemoryKeychain()
        locked.readStatus = errSecInteractionNotAllowed
        #expect(
            SecretExceptionKeyStore(accessGroup: nil, operations: locked).loadOrCreateKey() == nil)

        let readOnly = MemoryKeychain()
        readOnly.addStatus = errSecMissingEntitlement
        #expect(
            SecretExceptionKeyStore(accessGroup: nil, operations: readOnly).loadOrCreateKey() == nil
        )

        let malformed = MemoryKeychain()
        malformed.stored = Data(repeating: 1, count: 4)
        #expect(
            SecretExceptionKeyStore(accessGroup: nil, operations: malformed).loadOrCreateKey()
                == nil)
        #expect(malformed.stored?.count == 4, "a malformed item is never replaced")
    }

    @Test("Without a key nothing is remembered and nothing matches")
    func policyWithoutKeyFailsClosed() throws {
        var keyless = SecretDetectionPolicy()
        keyless.allow(fullText: "DB_PASSWORD=Sup3r$ecret!")
        #expect(keyless.exceptionCount == 0)
        #expect(keyless.exceptionHash(of: "anything") == nil)

        let key = try #require(SecretExceptionKey.random())

        var keyed = SecretDetectionPolicy(exceptionKey: key)
        keyed.allow(fullText: "DB_PASSWORD=Sup3r$ecret!")
        var stripped = keyed
        stripped.exceptionKey = nil
        #expect(stripped.exceptionCount == 1)
        #expect(!stripped.isAllowed(fullText: "DB_PASSWORD=Sup3r$ecret!"))
    }

    @Test("Hashes are keyed: another install's key matches nothing, and no plain SHA-256 is stored")
    func hashesAreKeyed() throws {
        let value = "DB_PASSWORD=Sup3r$ecret!"
        let key = try #require(SecretExceptionKey.random())
        var mine = SecretDetectionPolicy(exceptionKey: key)
        mine.allow(fullText: value)
        var theirs = mine
        theirs.exceptionKey = SecretExceptionKey.random()
        #expect(mine.isAllowed(fullText: value))
        #expect(!theirs.isAllowed(fullText: value))

        let encoded = try #require(String(bytes: JSONEncoder().encode(mine), encoding: .utf8))
        #expect(!encoded.contains(value))
        #expect(!encoded.contains(Self.sha256Hex(value)))
    }

    @Test("Plain SHA-256 exceptions from development builds are dropped on decode")
    func legacyExceptionsAreDropped() throws {
        let legacy =
            #"{"disabledGroups":["passwords"],"exceptions":[{"textHash":"abc","fragmentHashes":[]}]}"#
        let decoded = try JSONDecoder().decode(SecretDetectionPolicy.self, from: Data(legacy.utf8))
        #expect(decoded.exceptionCount == 0)
        #expect(!decoded.isEnabled(.passwords))
    }

    @Test("Mark as secret revokes the demoted clip's exception, re-copies included")
    func revokeForgetsDemotedClip() throws {
        let clip = UUID()
        let key = try #require(SecretExceptionKey.random())
        var policy = SecretDetectionPolicy(exceptionKey: key)
        policy.allow(
            fullText: "PASSWORD=Sup3r$ecret!", matchedFragments: ["PASSWORD=Sup3r$ecret!"],
            clipID: clip)
        policy.allow(fullText: "other false positive")
        #expect(policy.wasDemoted(clipID: clip))

        policy.revoke(clipID: clip, fullText: nil)
        #expect(!policy.wasDemoted(clipID: clip))
        #expect(!policy.isAllowed(fragment: "PASSWORD=Sup3r$ecret!"))
        #expect(policy.isAllowed(fullText: "other false positive"))
    }

    @Test("Partial exceptions isolate downgrade builds, merge cleanly, and never mark demoted")
    func partialExceptionsAndDowngradeSafety() throws {
        let clip = UUID()
        let key = try #require(SecretExceptionKey.random())
        let fullText = "first=" + "tokA123456\nsecond=tokB123456"
        let firstFrag = "first=" + "tokA123456"
        let secondFrag = "second=" + "tokB123456"

        var policy = SecretDetectionPolicy(exceptionKey: key)
        // Partial exception without fragments fails closed to nil.
        #expect(
            policy.makeException(
                fullText: fullText, matchedFragments: [], clipID: clip, allowsFullText: false)
                == nil)

        let partial = try #require(
            policy.makeException(
                fullText: fullText, matchedFragments: [firstFrag], clipID: clip,
                allowsFullText: false))
        #expect(!partial.allowsFullText)
        #expect(partial.textHash.hasPrefix("partial:"))
        policy.allow(partial)

        #expect(!policy.isAllowed(fullText: fullText))
        #expect(policy.isAllowed(fragment: firstFrag))
        #expect(!policy.isAllowed(fragment: secondFrag))
        #expect(!policy.wasDemoted(clipID: clip))

        // Saving and loading keeps it partial.
        var reloaded = try JSONDecoder().decode(
            SecretDetectionPolicy.self, from: JSONEncoder().encode(policy))
        reloaded.exceptionKey = key
        #expect(!reloaded.wasDemoted(clipID: clip) && !reloaded.isAllowed(fullText: fullText))
        #expect(reloaded.isAllowed(fragment: firstFrag))

        // Partial -> full merges into one promoted entry without duplicating.
        let promotion = try #require(
            policy.makeException(
                fullText: fullText, matchedFragments: [secondFrag], clipID: clip,
                allowsFullText: true))
        policy.allow(promotion)
        #expect(policy.exceptionCount == 1)
        #expect(policy.isAllowed(fullText: fullText))
        #expect(policy.isAllowed(fragment: firstFrag))
        #expect(policy.isAllowed(fragment: secondFrag))
        #expect(policy.wasDemoted(clipID: clip))
        #expect(!policy.exceptions[0].textHash.hasPrefix("partial:"))

        // Full -> partial also merges without duplicating or downgrading allowsFullText.
        let latePartial = try #require(
            policy.makeException(
                fullText: fullText, matchedFragments: ["third=" + "tokC123456"], clipID: clip,
                allowsFullText: false))
        policy.allow(latePartial)
        #expect(policy.exceptionCount == 1)
        #expect(policy.isAllowed(fullText: fullText))
        #expect(policy.isAllowed(fragment: "third=" + "tokC123456"))

        // Revoking by full text clears both full and partial entries.
        let otherClip = UUID()
        var partialOnly = SecretDetectionPolicy(exceptionKey: key)
        let pOnly = try #require(
            partialOnly.makeException(
                fullText: fullText, matchedFragments: [firstFrag], clipID: otherClip,
                allowsFullText: false))
        partialOnly.allow(pOnly)
        partialOnly.revoke(clipID: UUID(), fullText: fullText)
        #expect(partialOnly.exceptionCount == 0)
    }

    @Test("Legacy JSON exceptions without allowsFullText decode as full-text exceptions")
    func legacyAllowsFullTextDefaultsTrue() throws {
        let key = try #require(SecretExceptionKey.random())
        let value = "legacy-" + "secret-value"
        let seed = SecretDetectionPolicy(exceptionKey: key)
        let hash = try #require(seed.exceptionHash(of: value))
        let json =
            #"{"disabledGroups":[],"keyedExceptions":[{"textHash":"\#(hash)","fragmentHashes":[]}]}"#
        var decoded = try JSONDecoder().decode(SecretDetectionPolicy.self, from: Data(json.utf8))
        decoded.exceptionKey = key
        #expect(decoded.exceptionCount == 1)
        #expect(decoded.exceptions[0].allowsFullText)
        #expect(decoded.isAllowed(fullText: value))
    }

    private static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
