import Foundation
import GRDB

extension ArchivedStoreRecovery {
    static func canOpenStoreReadOnly(
        in directory: URL,
        key: String,
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) -> Bool {
        // The live store's WAL belongs to the running app: never copy it.
        if case .opens = probeKey(
            key, in: directory, expectedCipherMajor: expectedCipherMajor,
            copyingUncheckpointedWAL: false)
        {
            return true
        }
        return false
    }

    /// What trying one key on an archive proved.
    enum KeyProbe: Equatable {
        case opens(clipCount: Int)
        /// SQLCipher rejected page 1 of a file shaped like an encrypted store. A
        /// damaged page 1 or another cipher format is reported the same way.
        case wrongKey
        /// An I/O, copy, codec-version, file-shape or schema failure, or the app
        /// is suspended: the key may still open it.
        case undetermined
    }

    /// `tryingRawForm` also tries the key's raw form when the next open would not.
    /// Runs under `lifecycle`, so iOS suspension waits for an open probe to release
    /// its lock in the shared container, and no later one starts.
    static func probeKey(
        _ key: String,
        in archiveDirectory: URL,
        expectedCipherMajor: Int,
        copyingUncheckpointedWAL: Bool = true,
        tryingRawForm: Bool = GRDBClipboardStore.rawKeyAdoptionEnabled(),
        lifecycle: StoreOwnershipLifecycle = .shared
    ) -> KeyProbe {
        // Checked before the temporary copy too, which holds no SQLite lock.
        guard (try? lifecycle.withProbe {}) != nil else { return .undetermined }
        let dbURL = archiveDirectory.appendingPathComponent(GRDBClipboardStore.databaseFilename)
        let walURL = archiveDirectory.appendingPathComponent("gancho.sqlite-wal")
        let walHasData =
            ((try? walURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0

        let probe: KeyProbe
        if walHasData, copyingUncheckpointedWAL {
            // When a non-empty WAL exists without a matching -shm, a read-only open
            // cannot recover uncheckpointed frames. Probe an isolated temp copy so
            // the archive on disk stays untouched.
            probe = queryClipCountViaTempCopy(
                from: archiveDirectory, key: key, expectedCipherMajor: expectedCipherMajor,
                tryingRawForm: tryingRawForm, lifecycle: lifecycle)
        } else {
            probe = queryClipCount(
                at: dbURL, key: key, readonly: true, expectedCipherMajor: expectedCipherMajor,
                tryingRawForm: tryingRawForm, lifecycle: lifecycle)
        }
        return probe == .wrongKey && !isShapedLikeEncryptedStore(dbURL) ? .undetermined : probe
    }

    /// Whole SQLCipher 4 pages without a plaintext header; false if unreadable.
    private static func isShapedLikeEncryptedStore(_ database: URL) -> Bool {
        let pageSize: UInt64 = 4096
        guard let handle = try? FileHandle(forReadingFrom: database) else { return false }
        defer { try? handle.close() }
        let plaintextHeader = GRDBClipboardStore.plaintextHeader
        guard let header = try? handle.read(upToCount: plaintextHeader.count),
            header != plaintextHeader, let size = try? handle.seekToEnd()
        else { return false }
        return size > 0 && size.isMultiple(of: pageSize)
    }

    private static func queryClipCountViaTempCopy(
        from archiveDirectory: URL,
        key: String,
        expectedCipherMajor: Int,
        tryingRawForm: Bool,
        lifecycle: StoreOwnershipLifecycle
    ) -> KeyProbe {
        let manager = FileManager.default
        let tempDir = manager.temporaryDirectory.appendingPathComponent(
            "gancho-probe-\(UUID().uuidString)", isDirectory: true)
        guard
            (try? manager.createDirectory(
                at: tempDir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])) != nil
        else { return .undetermined }
        defer { try? manager.removeItem(at: tempDir) }

        for name in ["gancho.sqlite", "gancho.sqlite-wal", "gancho.sqlite-shm"] {
            let src = archiveDirectory.appendingPathComponent(name)
            guard manager.fileExists(atPath: src.path) else { continue }
            guard (try? manager.copyItem(at: src, to: tempDir.appendingPathComponent(name))) != nil
            else { return .undetermined }
        }
        let tempDB = tempDir.appendingPathComponent(GRDBClipboardStore.databaseFilename)
        return queryClipCount(
            at: tempDB, key: key, readonly: false, expectedCipherMajor: expectedCipherMajor,
            tryingRawForm: tryingRawForm, lifecycle: lifecycle)
    }

    private static func queryClipCount(
        at databaseURL: URL,
        key: String,
        readonly: Bool,
        expectedCipherMajor: Int,
        tryingRawForm: Bool,
        lifecycle: StoreOwnershipLifecycle
    ) -> KeyProbe {
        var candidates = [key]
        #if SQLITE_HAS_CODEC
            if tryingRawForm, let raw = GRDBClipboardStore.rawKeyLiteral(for: key) {
                candidates.append(raw)
            }
        #endif
        var everyFormIsWrong = true
        for candidate in candidates {
            var configuration = Configuration()
            configuration.readonly = readonly
            #if os(iOS)
                configuration.observesSuspensionNotifications = true
            #endif
            #if SQLITE_HAS_CODEC
                configuration.prepareDatabase { db in
                    try SQLCipherKeying.configure(
                        db, key: candidate, expectedMajor: expectedCipherMajor)
                }
            #endif
            // The connection opens, reads and closes inside the probe.
            let count: Int?
            do {
                count = try lifecycle.withProbe {
                    let queue = try DatabaseQueue(
                        path: databaseURL.path, configuration: configuration)
                    // Page 1 decrypted, so a later failure never means a wrong key.
                    return try? queue.read { db in
                        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip") ?? 0
                    }
                }
            } catch {
                if !GRDBClipboardStore.isDecryptionFailure(error) { everyFormIsWrong = false }
                continue
            }
            if let count { return .opens(clipCount: count) }
            everyFormIsWrong = false
        }
        return everyFormIsWrong ? .wrongKey : .undetermined
    }
}
