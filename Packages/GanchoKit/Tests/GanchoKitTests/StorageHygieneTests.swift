import Darwin
import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Storage hygiene — secure_delete, FTS5 scrubbing, and 0700/0600 permissions")
struct StorageHygieneTests {
    /// Minimal valid 1x1 PNG so BlobStore warms a cached thumbnail on write.
    private static let tinyPNG = Data(
        base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII="
    )!

    private static let hexPassphrase = String(repeating: "a1", count: 32)

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-hygiene-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func posixMode(of url: URL) throws -> mode_t {
        var statBuf = stat()
        let result = lstat(url.path, &statBuf)
        #expect(result == 0, "expected \(url.lastPathComponent) to exist")
        return statBuf.st_mode & 0o777
    }

    @Test("SQLite version gate enables FTS5 secure-delete from 3.42.0 onward")
    func ftsVersionGate() {
        #expect(!GanchoDatabaseMigrator.supportsFTSSecureDelete(sqliteVersion: "3.41.9"))
        #expect(GanchoDatabaseMigrator.supportsFTSSecureDelete(sqliteVersion: "3.42.0"))
        #expect(GanchoDatabaseMigrator.supportsFTSSecureDelete(sqliteVersion: "3.49.1"))
        #expect(GanchoDatabaseMigrator.supportsFTSSecureDelete(sqliteVersion: "4.0.0"))
        #expect(!GanchoDatabaseMigrator.supportsFTSSecureDelete(sqliteVersion: "invalid"))
    }

    @Test(
        "Writable pool connections enable PRAGMA secure_delete and FTS5 secure-delete scrubs deleted bytes"
    )
    func secureDeleteAndFTSScrubbing() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try GRDBClipboardStore(directory: dir, passphrase: nil)
        let secureDelete = try await store.writer.write { db in
            try Int.fetchOne(db, sql: "PRAGMA secure_delete")
        }
        #expect(secureDelete == 1)

        let ftsConfig = try await store.writer.read { db in
            try Int.fetchOne(
                db, sql: "SELECT v FROM clip_fts_config WHERE k = 'secure-delete'")
        }
        #expect(ftsConfig == 1)

        let sentinel = "z9q4x7m2k8p1v5n3_secure_delete_sentinel"
        let item = ClipItem(kind: .text, preview: sentinel, contentHash: "sentinel-hash")
        try await store.insert(item, content: .text(sentinel))
        #expect(
            try await store.search(ClipSearchQuery(text: sentinel), limit: 10).map(\.id) == [
                item.id
            ])

        try await store.delete(id: item.id)
        #expect(try await store.search(ClipSearchQuery(text: sentinel), limit: 10).isEmpty)

        _ = try await store.writer.writeWithoutTransaction { db in
            try db.checkpoint(.truncate)
        }

        let needle = Data(sentinel.utf8)
        let dbBytes = try Data(contentsOf: dir.appendingPathComponent("gancho.sqlite"))
        #expect(!dbBytes.contains(needle), "deleted clip/FTS5 token must not remain in DB")
        let walURL = dir.appendingPathComponent("gancho.sqlite-wal")
        if FileManager.default.fileExists(atPath: walURL.path) {
            let walBytes = try Data(contentsOf: walURL)
            #expect(!walBytes.contains(needle), "deleted token must not remain in WAL")
        }
    }

    #if SQLITE_HAS_CODEC
        @Test(
            "Encrypted derived-key, raw-key, and read-only/immutable probes honor SQLiteHygiene safely"
        )
        func encryptedStoresAndReadOnlyProbes() async throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let derived = try GRDBClipboardStore(directory: dir, passphrase: Self.hexPassphrase)
            let derivedFlag = try await derived.writer.write { db in
                try Int.fetchOne(db, sql: "PRAGMA secure_delete")
            }
            #expect(derivedFlag == 1)

            // Read-only probe must not throw SQLITE_READONLY when SQLCipherKeying runs.
            let dbPath = dir.appendingPathComponent("gancho.sqlite").path
            #expect(
                try GRDBClipboardStore.opensWithKey(
                    path: dbPath, key: Self.hexPassphrase))

            // Immutable read-only URI probe (the shape ArchivedStoreRecovery+Probe uses).
            // Checkpoint WAL first so the main file carries the schema without -wal.
            _ = try await derived.writer.writeWithoutTransaction { db in
                try db.checkpoint(.truncate)
            }
            var immutableConfig = Configuration()
            immutableConfig.readonly = true
            immutableConfig.prepareDatabase { db in
                try SQLCipherKeying.configure(db, key: Self.hexPassphrase)
            }
            let immutableQueue = try DatabaseQueue(
                path: "file:\(dbPath)?immutable=1", configuration: immutableConfig)
            let count = try await immutableQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip")
            }
            #expect(count == 0)

            let rawDir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: rawDir) }
            let raw = try GRDBClipboardStore.encryptedRawKeyAdopting(
                directory: rawDir, passphrase: Self.hexPassphrase)
            let rawFlag = try await raw.writer.write { db in
                try Int.fetchOne(db, sql: "PRAGMA secure_delete")
            }
            #expect(rawFlag == 1)
        }
    #endif

    @Test(
        "Fresh store, blobs, thumbnails, reviewed images, and sync state enforce 0700/0600 permissions"
    )
    func freshStorePermissions() async throws {
        let parent = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let storeDir = parent.appendingPathComponent("store", isDirectory: true)

        let store = try GRDBClipboardStore(directory: storeDir, passphrase: Self.hexPassphrase)
        let image = ClipItem(kind: .image, preview: "Image", contentHash: "img-hash")
        try await store.insert(
            image, content: .binary(data: Self.tinyPNG, typeIdentifier: "public.png"))

        let reviewedHash = try store.blobsForMaintenance.reviewedImages.write(Self.tinyPNG)
        let syncURL = storeDir.appendingPathComponent(SyncStateStore.filename)
        let pollURL = SyncStateStore.pollURL(for: syncURL)
        try SyncStateStore.file(at: syncURL).save(Data("state".utf8))
        try SyncStateStore.file(at: pollURL).save(Data("poll".utf8))

        let blobsDir = storeDir.appendingPathComponent("blobs", isDirectory: true)
        let thumbsDir = blobsDir.appendingPathComponent("thumbnails", isDirectory: true)
        let reviewedDir = blobsDir.appendingPathComponent("reviewed-images", isDirectory: true)

        #expect(try posixMode(of: storeDir) == 0o700)
        #expect(try posixMode(of: blobsDir) == 0o700)
        #expect(try posixMode(of: thumbsDir) == 0o700)
        #expect(try posixMode(of: reviewedDir) == 0o700)

        let dbURL = storeDir.appendingPathComponent("gancho.sqlite")
        #expect(try posixMode(of: dbURL) == 0o600)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: dbURL.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) {
                #expect(try posixMode(of: sidecar) == 0o600)
            }
        }
        #expect(try posixMode(of: syncURL) == 0o600)
        #expect(try posixMode(of: pollURL) == 0o600)
        #expect(
            try posixMode(of: blobsDir.appendingPathComponent(BlobStore.permissionsMarker)) == 0o600
        )

        let blobHash = try #require(
            try await store.writer.read { db in
                try String.fetchOne(
                    db, sql: "SELECT contentBlobHash FROM clip WHERE id = ?",
                    arguments: [image.id.uuidString])
            })
        #expect(try posixMode(of: blobsDir.appendingPathComponent(blobHash)) == 0o600)
        #expect(try posixMode(of: thumbsDir.appendingPathComponent("\(blobHash).png")) == 0o600)
        #expect(try posixMode(of: reviewedDir.appendingPathComponent(reviewedHash)) == 0o600)
    }

    @Test(
        "Reopening an encrypted store tightens 0755/0644 files even with .blobs-encrypted present")
    func existingStoreUpgradeTightensPermissions() async throws {
        let parent = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let storeDir = parent.appendingPathComponent("legacy-store", isDirectory: true)

        let blobHash: String
        let reviewedHash: String
        do {
            let initial = try GRDBClipboardStore(
                directory: storeDir, passphrase: Self.hexPassphrase)
            let image = ClipItem(kind: .image, preview: "Image", contentHash: "legacy-img")
            try await initial.insert(
                image, content: .binary(data: Self.tinyPNG, typeIdentifier: "public.png"))
            blobHash = try #require(
                try await initial.writer.read { db in
                    try String.fetchOne(
                        db, sql: "SELECT contentBlobHash FROM clip WHERE id = ?",
                        arguments: [image.id.uuidString])
                })
            reviewedHash = try initial.blobsForMaintenance.reviewedImages.write(Self.tinyPNG)
        }

        let blobsDir = storeDir.appendingPathComponent("blobs", isDirectory: true)
        let thumbsDir = blobsDir.appendingPathComponent("thumbnails", isDirectory: true)
        let reviewedDir = blobsDir.appendingPathComponent("reviewed-images", isDirectory: true)
        let syncURL = storeDir.appendingPathComponent(SyncStateStore.filename)
        let pollURL = SyncStateStore.pollURL(for: syncURL)
        try Data("state".utf8).write(to: syncURL)
        try Data("poll".utf8).write(to: pollURL)

        // Simulate a v0.16.0 install: `.blobs-encrypted` exists, `.permissions-hardened`
        // does not, and directories/files carry default umask permissions (0755/0644).
        let permMarker = blobsDir.appendingPathComponent(BlobStore.permissionsMarker)
        try? FileManager.default.removeItem(at: permMarker)
        let encMarker = blobsDir.appendingPathComponent(BlobStore.migrationMarker)
        if !FileManager.default.fileExists(atPath: encMarker.path) {
            FileManager.default.createFile(atPath: encMarker.path, contents: Data())
        }

        let dirs = [storeDir, blobsDir, thumbsDir, reviewedDir]
        let files = [
            storeDir.appendingPathComponent("gancho.sqlite"),
            syncURL,
            pollURL,
            encMarker,
            blobsDir.appendingPathComponent(blobHash),
            thumbsDir.appendingPathComponent("\(blobHash).png"),
            reviewedDir.appendingPathComponent(reviewedHash)
        ]
        for dir in dirs { _ = chmod(dir.path, 0o755) }
        for file in files { _ = chmod(file.path, 0o644) }

        _ = try GRDBClipboardStore(directory: storeDir, passphrase: Self.hexPassphrase)

        for dir in dirs {
            #expect(try posixMode(of: dir) == 0o700, "dir \(dir.lastPathComponent) must be 0700")
        }
        for file in files {
            #expect(try posixMode(of: file) == 0o600, "file \(file.lastPathComponent) must be 0600")
        }
        #expect(try posixMode(of: permMarker) == 0o600)
    }
}
