import Foundation
import GRDB

/// Controls whether a caller may bootstrap a new Keychain key or archive an
/// unreadable database on open. Only the owning app (`.owner`) may create keys
/// or recover an unreachable store; auxiliary processes (`.auxiliary`, such as
/// the CLI and MCP server) always fail closed.
public enum KeyAccessRole: Sendable, Equatable {
    case owner
    case auxiliary
}

extension GRDBClipboardStore {
    static let databaseFilename = "gancho.sqlite"

    /// Opens the production store encrypted with the Keychain-managed key.
    ///
    /// - Parameters:
    ///   - directory: store directory containing `gancho.sqlite` and `blobs/`.
    ///   - keychainAccessGroup: shared keychain group for iOS database-reading
    ///     extensions; `nil` for the macOS app, the CLI, and the iOS main app.
    ///   - role: `.owner` for the app (may bootstrap a key and recover an
    ///     unreachable store); `.auxiliary` for CLI/MCP (fail closed).
    ///
    /// - Note: Setting `GANCHO_RAWKEY_ADOPT=1` in the launch environment routes
    ///   this open through the raw-key variant in `RawKeyAdoption.swift`. Only
    ///   `.owner` may migrate a derived-key file to raw-key format in place;
    ///   `.auxiliary` always passes `allowingRawKeyMigration: false`.
    public static func encrypted(
        directory: URL,
        keychainAccessGroup: String? = nil,
        role: KeyAccessRole = .owner
    ) throws -> GRDBClipboardStore {
        let keychain = KeychainPassphraseStore(accessGroup: keychainAccessGroup)
        return try encrypted(directory: directory, keychain: keychain, role: role)
    }

    static func encrypted(
        directory: URL,
        keychain: KeychainPassphraseStore,
        role: KeyAccessRole = .owner,
        rawKeyAdoption: Bool = rawKeyAdoptionEnabled()
    ) throws -> GRDBClipboardStore {
        switch role {
        case .auxiliary:
            guard let existingKey = try keychain.loadExistingKey() else {
                throw KeychainPassphraseStore.Failure.keyUnreachable
            }
            let dbPath = directory.appendingPathComponent(databaseFilename).path
            guard FileManager.default.fileExists(atPath: dbPath) else {
                throw KeychainPassphraseStore.Failure.keyUnreachable
            }
            let fallback: () throws -> String? = {
                guard let candidate = try keychain.readSynchronizableKey(failOnUnavailable: true),
                    candidate != existingKey
                else { return nil }
                return candidate
            }
            #if SQLITE_HAS_CODEC
                if rawKeyAdoption {
                    return try openEncryptedRawKeyAdopting(
                        directory: directory, key: existingKey, keyIsFresh: false,
                        role: .auxiliary, fallbackKey: fallback)
                }
            #endif
            return try openEncrypted(
                directory: directory, key: existingKey, keyIsFresh: false,
                role: .auxiliary, fallbackKey: fallback)

        case .owner:
            let resolved = try keychain.loadOrCreateKeyReportingFreshness()
            let fallback: () throws -> String? = {
                guard !resolved.isFresh,
                    let candidate = try keychain.readSynchronizableKey(failOnUnavailable: false),
                    candidate != resolved.key
                else { return nil }
                return candidate
            }
            let onFallbackSucceeded: () -> Void = {
                try? keychain.deleteLocalKey()
            }
            #if SQLITE_HAS_CODEC
                if rawKeyAdoption {
                    return try openEncryptedRawKeyAdopting(
                        directory: directory, key: resolved.key, keyIsFresh: resolved.isFresh,
                        role: .owner, fallbackKey: fallback,
                        onFallbackSucceeded: onFallbackSucceeded)
                }
            #endif
            return try openEncrypted(
                directory: directory, key: resolved.key, keyIsFresh: resolved.isFresh,
                role: .owner, fallbackKey: fallback,
                onFallbackSucceeded: onFallbackSucceeded)
        }
    }

    /// Opens the encrypted store, recovering from a store keyed by an
    /// unreachable key only when the caller is `.owner`, the key is fresh, and
    /// SQLCipher reports a decryption failure. Auxiliary callers fail closed
    /// with ``KeychainPassphraseStore/Failure/keyUnreachable``.
    static func openEncrypted(
        directory: URL,
        key: String,
        keyIsFresh: Bool,
        role: KeyAccessRole = .owner,
        fallbackKey: () throws -> String? = { nil },
        onFallbackSucceeded: () -> Void = {}
    ) throws -> GRDBClipboardStore {
        do {
            return try GRDBClipboardStore(directory: directory, passphrase: key)
        } catch {
            if isDecryptionFailure(error), !keyIsFresh {
                if let candidate = try fallbackKey(),
                    let store = try? GRDBClipboardStore(directory: directory, passphrase: candidate)
                {
                    onFallbackSucceeded()
                    return store
                }
            }
            if role == .auxiliary {
                if isDecryptionFailure(error) {
                    throw KeychainPassphraseStore.Failure.keyUnreachable
                }
                throw error
            }
            guard keyIsFresh, isDecryptionFailure(error) else { throw error }
            try archiveUnreadableStore(in: directory)
            return try GRDBClipboardStore(directory: directory, passphrase: key)
        }
    }

    #if SQLITE_HAS_CODEC
        static func openEncryptedRawKeyAdopting(
            directory: URL,
            key: String,
            keyIsFresh: Bool,
            role: KeyAccessRole = .owner,
            fallbackKey: () throws -> String? = { nil },
            onFallbackSucceeded: () -> Void = {}
        ) throws -> GRDBClipboardStore {
            let allowMigration = role == .owner
            do {
                return try encryptedRawKeyAdopting(
                    directory: directory, passphrase: key,
                    allowingRawKeyMigration: allowMigration)
            } catch {
                if isDecryptionFailure(error), !keyIsFresh {
                    if let candidate = try fallbackKey(),
                        let store = try? encryptedRawKeyAdopting(
                            directory: directory, passphrase: candidate,
                            allowingRawKeyMigration: allowMigration)
                    {
                        onFallbackSucceeded()
                        return store
                    }
                }
                if role == .auxiliary {
                    if isDecryptionFailure(error) {
                        throw KeychainPassphraseStore.Failure.keyUnreachable
                    }
                    throw error
                }
                guard keyIsFresh, isDecryptionFailure(error) else { throw error }
                try archiveUnreadableStore(in: directory)
                return try encryptedRawKeyAdopting(
                    directory: directory, passphrase: key,
                    allowingRawKeyMigration: allowMigration)
            }
        }
    #endif
}
