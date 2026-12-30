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

    static func tightenPrivateDirectoryIfPresent(_ url: URL) {
        var statBuf = stat()
        guard lstat(url.path, &statBuf) == 0,
            (statBuf.st_mode & S_IFMT) == S_IFDIR
        else { return }
        if (statBuf.st_mode & 0o077) != 0 {
            _ = chmod(url.path, directoryMode)
        }
    }

    /// Tightens an existing regular file (never following symlinks) to `0600`.
    static func tightenPrivateFileIfPresent(_ url: URL) {
        var statBuf = stat()
        guard lstat(url.path, &statBuf) == 0,
            (statBuf.st_mode & S_IFMT) == S_IFREG
        else { return }
        if (statBuf.st_mode & 0o077) != 0 {
            _ = chmod(url.path, fileMode)
        }
    }

    /// Tightens a SQLite database file and its sibling WAL/SHM files when present.
    static func tightenDatabaseFiles(at dbPath: String) {
        tightenPrivateFileIfPresent(URL(fileURLWithPath: dbPath))
        tightenPrivateFileIfPresent(URL(fileURLWithPath: dbPath + "-wal"))
        tightenPrivateFileIfPresent(URL(fileURLWithPath: dbPath + "-shm"))
    }

    /// Tightens the database, WAL/SHM, and sync-state sidecar files in `directory`.
    static func tightenStoreFiles(in directory: URL, dbPath: String) {
        tightenDatabaseFiles(at: dbPath)
        tightenPrivateFileIfPresent(directory.appendingPathComponent(SyncStateStore.filename))
        tightenPrivateFileIfPresent(directory.appendingPathComponent(SyncStateStore.pollFilename))
    }

    /// Tightens an existing directory (`0700`) and all regular files directly
    /// inside it (`0600`), including hidden sentinel files.
    static func tightenDirectoryContents(_ directory: URL) {
        var dirStat = stat()
        guard lstat(directory.path, &dirStat) == 0,
            (dirStat.st_mode & S_IFMT) == S_IFDIR
        else { return }
        if (dirStat.st_mode & 0o077) != 0 {
            _ = chmod(directory.path, directoryMode)
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return }
        for name in names {
            tightenPrivateFileIfPresent(directory.appendingPathComponent(name))
        }
    }

    /// Atomically writes `data` to `url` with `0600` permissions from creation,
    /// avoiding the default-umask window left by `Data.write(options: .atomic)`.
    static func writePrivateAtomically(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        let staged = parent.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(
            staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, fileMode)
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
