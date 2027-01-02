import Foundation
import Security

/// Keeps the per-install `SecretExceptionKey` in the Keychain. The key is
/// device-local (`…AfterFirstUnlockThisDeviceOnly`, never synchronizable): the
/// exceptions it keys live in this device's preferences only. On iOS the app
/// and its extensions share it through the `com.johnny4young.gancho.keys` group.
public struct SecretExceptionKeyStore: Sendable {
    public static let service = "com.johnny4young.gancho.secret-exceptions"
    static let account = "hmac-key"

    private let accessGroup: String?
    private let operations: any PassphraseKeychainOperations

    /// The store each app target uses: the shared group on iOS, none on macOS.
    public static var platformDefault: SecretExceptionKeyStore {
        #if os(iOS)
            SecretExceptionKeyStore(accessGroup: KeychainPassphraseStore.iosSharedAccessGroup)
        #else
            SecretExceptionKeyStore(accessGroup: nil)
        #endif
    }

    public init(accessGroup: String?) {
        self.init(accessGroup: accessGroup, operations: SystemPassphraseKeychainOperations())
    }

    init(accessGroup: String?, operations: any PassphraseKeychainOperations) {
        self.accessGroup = accessGroup
        self.operations = operations
    }

    /// The outcome of a key lookup. `locked` (before first unlock) is worth
    /// retrying; `unavailable` (denied, missing entitlement, malformed) is not.
    public enum KeyLoad: Sendable, Equatable {
        case loaded(SecretExceptionKey)
        case locked
        case unavailable

        public var key: SecretExceptionKey? {
            if case .loaded(let key) = self { key } else { nil }
        }
    }

    /// The existing key, or a new one stored now. Nil on any Keychain failure
    /// or a malformed item, so callers fail closed (no exceptions match).
    public func loadOrCreateKey() -> SecretExceptionKey? {
        loadKey().key
    }

    /// The key if one exists; never creates it.
    public func existingKey() -> SecretExceptionKey? {
        if case .found(let key) = read() { key } else { nil }
    }

    public func loadKey() -> KeyLoad {
        switch read() {
        case .found(let key): return .loaded(key)
        case .locked: return .locked
        case .unusable: return .unavailable
        case .missing: break
        }
        guard let key = SecretExceptionKey.random() else { return .unavailable }
        var insert = baseQuery()
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        insert[kSecValueData as String] = key.bytes
        switch operations.add(insert) {
        case errSecSuccess:
            return .loaded(key)
        case errSecDuplicateItem:
            // Another process (app or extension) won the first-launch race.
            if case .found(let winner) = read() { return .loaded(winner) }
            return .unavailable
        case errSecInteractionNotAllowed:
            return .locked
        default:
            return .unavailable
        }
    }

    private enum ReadResult {
        case found(SecretExceptionKey)
        case missing
        case locked
        case unusable
    }

    private func read() -> ReadResult {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = operations.read(query)
        switch status {
        case errSecSuccess:
            return data.flatMap(SecretExceptionKey.init(bytes:)).map(ReadResult.found) ?? .unusable
        case errSecItemNotFound:
            return .missing
        case errSecInteractionNotAllowed:
            return .locked
        default:
            return .unusable
        }
    }

    private func baseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecAttrSynchronizable as String: false
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }
}
