import Foundation
import GRDB

extension ArchivedStoreRecovery {
    static func canOpenStoreReadOnly(
        in directory: URL,
        key: String,
        expectedCipherMajor: Int = SQLCipherKeying.expectedMajorVersion
    ) -> Bool {
        if case .opens = probeKey(
            key, in: directory, expectedCipherMajor: expectedCipherMajor,
            isLiveStore: true)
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
        /// An I/O, copy, codec-version, file-shape or schema failure: the key may
        /// still open it.
        case undetermined
    }

    /// `tryingRawForm` also tries the key's raw form when the next open would not.
    /// An archive is probed without a SQLite lock in its folder, which iOS would
    /// kill a suspended app for holding. `isLiveStore` locks and leaves the WAL to its owner.
    static func probeKey(
        _ key: String,
        in archiveDirectory: URL,
        expectedCipherMajor: Int,
        isLiveStore: Bool = false,
        tryingRawForm: Bool = GRDBClipboardStore.rawKeyAdoptionEnabled()
    ) -> KeyProbe {
        let dbURL = archiveDirectory.appendingPathComponent(GRDBClipboardStore.databaseFilename)
        let walURL = archiveDirectory.appendingPathComponent("gancho.sqlite-wal")
        let walHasData =
            ((try? walURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0

        let probe: KeyProbe
        if isLiveStore {
            probe = queryClipCount(
                at: dbURL.path, key: key, readonly: true,
                expectedCipherMajor: expectedCipherMajor, tryingRawForm: tryingRawForm)
        } else if walHasData {
            // When a non-empty WAL exists without a matching -shm, a read-only open
            // cannot recover uncheckpointed frames. Probe an isolated temp copy so
            // the archive on disk stays untouched.
            probe = queryClipCountViaTempCopy(
                from: archiveDirectory, key: key, expectedCipherMajor: expectedCipherMajor,
                tryingRawForm: tryingRawForm)
        } else {
            // Nothing writes to an archive, so SQLite may skip locking it.
            probe = queryClipCount(
                at: dbURL.absoluteString + "?immutable=1", key: key, readonly: true,
                expectedCipherMajor: expectedCipherMajor, tryingRawForm: tryingRawForm)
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
        tryingRawForm: Bool
    ) -> KeyProbe {
        // The process's own temporary folder, never the shared container.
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
            at: tempDB.path, key: key, readonly: false,
            expectedCipherMajor: expectedCipherMajor, tryingRawForm: tryingRawForm)
    }

    private static func queryClipCount(
        at path: String,
        key: String,
        readonly: Bool,
        expectedCipherMajor: Int,
        tryingRawForm: Bool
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
            #if SQLITE_HAS_CODEC
                configuration.prepareDatabase { db in
                    try SQLCipherKeying.configure(
                        db, key: candidate, expectedMajor: expectedCipherMajor)
                }
            #endif
            let queue: DatabaseQueue
            do {
                queue = try DatabaseQueue(path: path, configuration: configuration)
            } catch {
                if !GRDBClipboardStore.isDecryptionFailure(error) { everyFormIsWrong = false }
                continue
            }
            // Page 1 decrypted, so a later failure never means a wrong key.
            everyFormIsWrong = false
            if let count = try? queue.read({ db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip") ?? 0
            }) {
                return .opens(clipCount: count)
            }
        }
        return everyFormIsWrong ? .wrongKey : .undetermined
    }
}
