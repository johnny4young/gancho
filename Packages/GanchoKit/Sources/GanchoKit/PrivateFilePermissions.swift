import Darwin
import Foundation

/// Explicit POSIX permission helpers (`0700` directories, `0600` files) so
/// direct-download, non-sandboxed installs never leave database, WAL/SHM,
/// blob, or sync checkpoint files group- or world-readable under default umask.
enum PrivateFilePermissions {
    static let directoryMode: mode_t = 0o700
    static let fileMode: mode_t = 0o600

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
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            return errno == ENOENT || errno == ELOOP || errno == ENOTDIR
        }
        defer { close(descriptor) }
        var statBuf = stat()
        guard fstat(descriptor, &statBuf) == 0 else { return false }
        guard (statBuf.st_mode & S_IFMT) == S_IFDIR else { return true }
        if (statBuf.st_mode & 0o077) != 0 {
            return fchmod(descriptor, directoryMode) == 0
        }
        return true
    }

    /// Tightens an existing regular file (never following symlinks) to `0600`.
    @discardableResult
    static func tightenPrivateFileIfPresent(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            return errno == ENOENT || errno == ELOOP
        }
        defer { close(descriptor) }
        var statBuf = stat()
        guard fstat(descriptor, &statBuf) == 0 else { return false }
        guard (statBuf.st_mode & S_IFMT) == S_IFREG else { return true }
        if (statBuf.st_mode & 0o077) != 0 {
            return fchmod(descriptor, fileMode) == 0
        }
        return true
    }

    /// Tightens a SQLite database file and its sibling WAL/SHM/journal files when present.
    static func tightenDatabaseFiles(at dbPath: String) {
        tightenPrivateFileIfPresent(URL(fileURLWithPath: dbPath))
        tightenPrivateFileIfPresent(URL(fileURLWithPath: dbPath + "-wal"))
        tightenPrivateFileIfPresent(URL(fileURLWithPath: dbPath + "-shm"))
        tightenPrivateFileIfPresent(URL(fileURLWithPath: dbPath + "-journal"))
    }

    /// Tightens the database, WAL/SHM/journal, and sync-state sidecar files in `directory`.
    static func tightenStoreFiles(in directory: URL, dbPath: String) {
        tightenDatabaseFiles(at: dbPath)
        tightenPrivateFileIfPresent(directory.appendingPathComponent(SyncStateStore.filename))
        tightenPrivateFileIfPresent(directory.appendingPathComponent(SyncStateStore.pollFilename))
    }

    /// Tightens an existing directory (`0700`) and all regular files directly
    /// inside it (`0600`), including hidden sentinel files.
    @discardableResult
    static func tightenDirectoryContents(_ directory: URL) -> Bool {
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            return errno == ENOENT || errno == ELOOP || errno == ENOTDIR
        }
        defer { close(descriptor) }
        var dirStat = stat()
        guard fstat(descriptor, &dirStat) == 0 else { return false }
        guard (dirStat.st_mode & S_IFMT) == S_IFDIR else { return true }
        var succeeded = true
        if (dirStat.st_mode & 0o077) != 0 {
            succeeded = (fchmod(descriptor, directoryMode) == 0) && succeeded
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            return false
        }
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

    /// Atomically writes `data` to `url` with `0600` permissions from creation,
    /// avoiding the default-umask window left by `Data.write(options: .atomic)`.
    static func writePrivateAtomically(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        let staged = parent.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(
            staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, fileMode)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            guard fchmod(descriptor, fileMode) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if !data.isEmpty {
                try handle.write(contentsOf: data)
            }
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        try AtomicFileReplace.publish(staged: staged, as: url)
    }
}
