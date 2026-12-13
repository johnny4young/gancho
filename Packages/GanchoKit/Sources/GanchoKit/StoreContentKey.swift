import CryptoKit
import Foundation

/// The one way to obtain the symmetric key that `SealedEnvelope` uses for
/// content living outside the SQLCipher database.
///
/// `GRDBClipboardStore.encrypted(directory:keychainAccessGroup:)` derives the
/// same bytes for its `BlobStore`, but it only does so behind a full database
/// open. The share extension has no business opening the store — it lives for
/// seconds and GRDB stays single-owner in the host app — yet it still writes
/// content to disk, so it needs the key without the store. This is that seam,
/// and it derives the key identically, so bytes sealed by one side always open
/// on the other.
///
/// Reading also creates the key when none exists yet, matching every other
/// caller: whichever process reaches the keychain first wins, and the shared
/// access group makes that choice invisible to the rest.
public enum StoreContentKey {
    /// Loads (or first-creates) the content key.
    ///
    /// - Parameter keychainAccessGroup: the shared access group on iOS, where
    ///   the app and its extensions must resolve the same key. Nil uses the
    ///   process's own keychain, which is what macOS wants.
    /// - Throws: `KeychainPassphraseStore.Failure` when the keychain is
    ///   unreachable. Callers that write content MUST treat a throw as "do not
    ///   write" rather than falling back to plaintext.
    public static func load(keychainAccessGroup: String? = nil) throws -> Data {
        let passphrase = try KeychainPassphraseStore(accessGroup: keychainAccessGroup)
            .loadOrCreateKey()
        return BlobStore.encryptionKeyData(for: passphrase)
    }
}

/// Per-account keyed HMAC deduplication key derived via HKDF-SHA-256 from the
/// synchronizable Keychain database key. Never falls back to a device-local
/// key so devices without iCloud Keychain access omit `contentTag` instead of
/// leaking an unkeyed hash.
public enum SyncDedupeKey: Sendable {
    public static let hkdfInfo = Data("gancho.sync.dedupe.v1".utf8)
    public static let keyByteCount = 32

    public static func derive(fromPassphrase passphrase: String) -> Data {
        let rootKey = SymmetricKey(data: BlobStore.encryptionKeyData(for: passphrase))
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: rootKey,
            info: hkdfInfo,
            outputByteCount: keyByteCount)
        return derived.withUnsafeBytes { Data($0) }
    }

    public static func load(keychainAccessGroup: String? = nil) -> Data? {
        guard
            let passphrase = try? KeychainPassphraseStore(accessGroup: keychainAccessGroup)
                .loadSynchronizableKey()
        else { return nil }
        return derive(fromPassphrase: passphrase)
    }

    /// Computes the keyed HMAC-SHA-256 tag for `contentHash`. Returns `nil` if
    /// `keyData` is not a full 32-byte key or `contentHash` is empty.
    public static func contentTag(for contentHash: String, keyData: Data) -> String? {
        guard !contentHash.isEmpty, keyData.count == keyByteCount else { return nil }
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(contentHash.utf8),
            using: SymmetricKey(data: keyData))
        return mac.map { String(format: "%02x", $0) }.joined()
    }
}
