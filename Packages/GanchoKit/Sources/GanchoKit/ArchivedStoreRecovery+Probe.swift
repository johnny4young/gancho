import Darwin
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
        /// The key decrypted page 1, but the clips could not be read.
        case decryptsOnly
        /// SQLCipher rejected page 1 of a file shaped like an encrypted store. A
        /// damaged page 1 or another cipher format is reported the same way.
        case wrongKey
        /// An I/O, copy, codec-version or file-shape failure: the key may still open it.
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
        if case .opens = probe { return probe }
        return isShapedLikeEncryptedStore(dbURL) ? probe : .undetermined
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

    private static let probeFolderPrefix = "gancho-probe-"

    /// Removes the copies a killed process left behind. A running probe, in this
    /// process or another, holds a lock on its folder from before it copies.
    static func sweepAbandonedProbeCopies(
        in temporary: URL = FileManager.default.temporaryDirectory
    ) {
        let manager = FileManager.default
        for name in probeFolderNames(in: temporary)
        where UUID(uuidString: String(name.dropFirst(probeFolderPrefix.count))) != nil {
            let folder = temporary.appendingPathComponent(name, isDirectory: true)
            let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            defer { close(descriptor) }
            // An empty folder may belong to a probe about to lock it.
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0,
                (try? manager.contentsOfDirectory(atPath: folder.path))?.isEmpty == false
            else { continue }
            try? manager.removeItem(at: folder)
        }
    }

    /// A delete waits for this. `FileManager` takes seconds to list a temporary
    /// folder with 100,000 entries, so only the matching names become strings.
    private static func probeFolderNames(in temporary: URL) -> [String] {
        guard let stream = opendir(temporary.path) else { return [] }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let length = Int(entry.pointee.d_namlen)
            withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                let name = bytes.prefix(length)
                if name.starts(with: probeFolderPrefix.utf8),
                    let match = String(bytes: name, encoding: .utf8)
                {
                    names.append(match)
                }
            }
        }
        return names
    }

    /// Runs `body` with a locked folder for a probe or merge temp copy, then
    /// removes it. Defaults to the process's own temporary folder.
    static func withProbeFolder<T>(
        in temporary: URL = FileManager.default.temporaryDirectory,
        _ body: (URL) throws -> T
    ) throws -> T {
        let manager = FileManager.default
        let folder = temporary.appendingPathComponent(
            probeFolderPrefix + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_SH) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try body(folder)
    }

    /// Non-throwing `KeyProbe` convenience wrapper over `withProbeFolder`.
    static func withProbeFolder(
        in temporary: URL = FileManager.default.temporaryDirectory,
        _ body: (URL) -> KeyProbe
    ) -> KeyProbe {
        (try? withProbeFolder(in: temporary) { (folder: URL) throws -> KeyProbe in
            body(folder)
        }) ?? .undetermined
    }

    private static func queryClipCountViaTempCopy(
        from archiveDirectory: URL,
        key: String,
        expectedCipherMajor: Int,
        tryingRawForm: Bool
    ) -> KeyProbe {
        sweepAbandonedProbeCopies()
        return withProbeFolder { folder in
            let manager = FileManager.default
            for name in ["gancho.sqlite", "gancho.sqlite-wal", "gancho.sqlite-shm"] {
                let src = archiveDirectory.appendingPathComponent(name)
                guard manager.fileExists(atPath: src.path) else { continue }
                guard
                    (try? manager.copyItem(at: src, to: folder.appendingPathComponent(name))) != nil
                else { return .undetermined }
            }
            let copy = folder.appendingPathComponent(GRDBClipboardStore.databaseFilename)
            return queryClipCount(
                at: copy.path, key: key, readonly: false,
                expectedCipherMajor: expectedCipherMajor, tryingRawForm: tryingRawForm)
        }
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
        var failure = KeyProbe.wrongKey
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
                if !GRDBClipboardStore.isDecryptionFailure(error) { failure = .undetermined }
                continue
            }
            if let count = try? queue.read({ db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip") ?? 0
            }) {
                return .opens(clipCount: count)
            }
            return .decryptsOnly
        }
        return failure
    }
}
