import Darwin
import Foundation

/// Explicit POSIX permission helpers (`0700` directories, `0600` files) so
/// direct-download, non-sandboxed installs never leave database, WAL/SHM,
/// blob, or sync checkpoint files group- or world-readable under default umask.
enum PrivateFilePermissions {
    static let directoryMode: mode_t = 0o700
    static let fileMode: mode_t = 0o600
    private static let stagedSuffix = ".tmp"

    /// Creates `url` as `0700` and tightens an existing directory if its group
    /// or other permission bits are open.
    static func ensurePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: Int(directoryMode)])
        tightenPrivateDirectoryIfPresent(url)
    }

    @discardableResult
    static func tightenPrivateDirectoryIfPresent(_ url: URL) -> Bool {
        tighten(url, type: S_IFDIR, to: directoryMode)
    }

    /// Tightens an existing regular file (never following symlinks) to `0600`.
    @discardableResult
    static func tightenPrivateFileIfPresent(_ url: URL) -> Bool {
        tighten(url, type: S_IFREG, to: fileMode)
    }

    /// Works by path because closing any descriptor to an open SQLite file drops
    /// this process's POSIX locks on it, letting another process discard the WAL.
    private static func tighten(_ url: URL, type: mode_t, to mode: mode_t) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT }
        guard (info.st_mode & S_IFMT) == type, (info.st_mode & 0o077) != 0 else { return true }
        return fchmodat(AT_FDCWD, url.path, mode, AT_SYMLINK_NOFOLLOW) == 0 || errno == ENOENT
    }

    /// Makes the database `0600` before SQLite opens it, creating it when missing:
    /// SQLite gives new WAL/SHM files the database's mode. Also tightens existing
    /// sidecars and sync-state files, and removes staged ones a killed process left.
    static func prepareStoreFiles(in directory: URL, dbPath: String) throws {
        do {
            try createEmptyPrivateFile(at: URL(fileURLWithPath: dbPath))
        } catch let error as POSIXError where error.code == .EEXIST {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                tightenPrivateFileIfPresent(URL(fileURLWithPath: dbPath + suffix))
            }
        }
        for name in [SyncStateStore.filename, SyncStateStore.pollFilename] {
            tightenPrivateFileIfPresent(directory.appendingPathComponent(name))
        }
        removeAbandonedStagedFiles(in: directory)
    }

    /// Tightens an existing directory (`0700`) and all regular files directly
    /// inside it (`0600`), including hidden sentinel files. False when `directory`
    /// is a symlink: nothing behind it was tightened.
    @discardableResult
    static func tightenDirectoryContents(_ directory: URL) -> Bool {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else { return errno == ENOENT }
        guard (info.st_mode & S_IFMT) == S_IFDIR,
            tightenPrivateDirectoryIfPresent(directory),
            let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return false }
        var succeeded = true
        for name in names
        where !tightenPrivateFileIfPresent(directory.appendingPathComponent(name)) {
            succeeded = false
        }
        return succeeded
    }

    /// Creates a new empty `0600` file, failing closed if the path already exists or is a symlink.
    static func createEmptyPrivateFile(at url: URL) throws {
        let descriptor = open(
            url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, fileMode)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard fchmod(descriptor, fileMode) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(descriptor)
            try? FileManager.default.removeItem(at: url)
            throw POSIXError(code)
        }
        guard close(descriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Atomically and durably writes `data` to `url` with `0600` permissions from
    /// creation, avoiding the default-umask window left by `Data.write(options: .atomic)`.
    static func writePrivateAtomically(_ data: Data, to url: URL) throws {
        try AtomicFileReplace.publish(staged: stage(data, for: url), as: url)
    }

    /// Writes `data` to a new `0600` file next to `url`, ready to be renamed.
    static func stage(_ data: Data, for url: URL) throws -> URL {
        let parent = url.deletingLastPathComponent()
        let staged = parent.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString)\(stagedSuffix)")
        try createEmptyPrivateFile(at: staged)
        do {
            let handle = try FileHandle(forWritingTo: staged)
            try handle.write(contentsOf: data)
            // Flush first, or a power loss can keep the rename and lose the bytes.
            try handle.synchronize()
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        return staged
    }

    /// Removes the staged files a killed process left in `directory`. Recent ones
    /// may belong to a write still in progress.
    static func removeAbandonedStagedFiles(
        in directory: URL, olderThan cutoff: Date = Date(timeIntervalSinceNow: -3600)
    ) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where isStagedName(name) {
            let path = directory.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                Double(info.st_mtimespec.tv_sec) < cutoff.timeIntervalSince1970
            else { continue }
            unlink(path)
        }
    }

    /// Only the exact names ``stage(_:for:)`` makes: the store folder can be
    /// one the user chose, with other files in it.
    private static func isStagedName(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(stagedSuffix) else { return false }
        let parts = name.dropFirst().dropLast(stagedSuffix.count)
        guard let dot = parts.lastIndex(of: "."), dot != parts.startIndex else { return false }
        return UUID(uuidString: String(parts[parts.index(after: dot)...])) != nil
    }
}
