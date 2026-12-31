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

        // One FTS token each: a separator would keep the needle out of the index.
        let sentinel = "z9q4x7m2k8p1v5n3"
        let item = ClipItem(kind: .text, preview: sentinel, contentHash: "sentinel-hash")
        try await store.insert(item, content: .text(sentinel))
        #expect(
            try await store.search(ClipSearchQuery(text: sentinel), limit: 10).map(\.id) == [
                item.id
            ])

        try await store.delete(id: item.id)
        #expect(try await store.search(ClipSearchQuery(text: sentinel), limit: 10).isEmpty)

        // PRAGMA secure_delete and FTS5 secure-delete scrub rewritten pages;
        // existing WAL frames are only cleared once the WAL is truncated.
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

        let updatedOld = "w3m8v2r6k9p4n1q7"
        let updatedNew = "b5c9f1j4t8y2h6x0"
        let updatable = ClipItem(kind: .text, preview: updatedOld, contentHash: "update-hash")
        try await store.insert(updatable, content: .text(updatedOld))
        try await store.writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET preview = ?, contentText = ? WHERE id = ?",
                arguments: [updatedNew, updatedNew, updatable.id.uuidString])
        }
        #expect(try await store.search(ClipSearchQuery(text: updatedOld), limit: 10).isEmpty)
        #expect(
            try await store.search(ClipSearchQuery(text: updatedNew), limit: 10).map(\.id) == [
                updatable.id
            ])
        _ = try await store.writer.writeWithoutTransaction { db in
            try db.checkpoint(.truncate)
        }
        let afterUpdateBytes = try Data(contentsOf: dir.appendingPathComponent("gancho.sqlite"))
        #expect(
            !afterUpdateBytes.contains(Data(updatedOld.utf8)),
            "replaced clip/FTS5 token must not remain in DB after UPDATE")
    }

    #if SQLITE_HAS_CODEC
        @Test(
            "Derived-key and raw-key stores enable secure_delete and FTS5 secure-delete"
        )
        func encryptedStoresSecureDelete() async throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let derived = try GRDBClipboardStore(directory: dir, passphrase: Self.hexPassphrase)
            let derivedFlag = try await derived.writer.write { db in
                try Int.fetchOne(db, sql: "PRAGMA secure_delete")
            }
            #expect(derivedFlag == 1)
            let derivedFTS = try await derived.writer.read { db in
                try Int.fetchOne(
                    db, sql: "SELECT v FROM clip_fts_config WHERE k = 'secure-delete'")
            }
            #expect(derivedFTS == 1)

            let rawDir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: rawDir) }
            let raw = try GRDBClipboardStore.encryptedRawKeyAdopting(
                directory: rawDir, passphrase: Self.hexPassphrase)
            let rawFlag = try await raw.writer.write { db in
                try Int.fetchOne(db, sql: "PRAGMA secure_delete")
            }
            #expect(rawFlag == 1)
            let rawFTS = try await raw.writer.read { db in
                try Int.fetchOne(
                    db, sql: "SELECT v FROM clip_fts_config WHERE k = 'secure-delete'")
            }
            #expect(rawFTS == 1)
            #expect(try posixMode(of: rawDir) == 0o700)
            let rawDB = rawDir.appendingPathComponent("gancho.sqlite")
            #expect(try posixMode(of: rawDB) == 0o600)
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: rawDB.path + suffix)
                if FileManager.default.fileExists(atPath: sidecar.path) {
                    #expect(try posixMode(of: sidecar) == 0o600)
                }
            }
        }

        @Test("encryptPlaintextStoreIfNeeded writes 0600 encrypted database")
        func encryptPlaintextStorePermissions() async throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let dbURL = dir.appendingPathComponent("gancho.sqlite")

            do {
                let plain = try GRDBClipboardStore(directory: dir, passphrase: nil)
                let item = ClipItem(kind: .text, preview: "plain", contentHash: "plain-hash")
                try await plain.insert(item, content: .text("plain"))
            }
            _ = chmod(dbURL.path, 0o644)

            try GRDBClipboardStore.encryptPlaintextStoreIfNeeded(
                at: dbURL.path, passphrase: Self.hexPassphrase)
            #expect(try posixMode(of: dbURL) == 0o600)
            for suffix in ["-wal", "-shm", "-journal"] {
                let sidecar = URL(fileURLWithPath: dbURL.path + suffix)
                if FileManager.default.fileExists(atPath: sidecar.path) {
                    #expect(try posixMode(of: sidecar) == 0o600)
                }
            }
            let reopened = try GRDBClipboardStore(directory: dir, passphrase: Self.hexPassphrase)
            #expect(try await reopened.items().count == 1)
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
        let reviewedThumbsDir = reviewedDir.appendingPathComponent("thumbnails", isDirectory: true)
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

        let dbURL = storeDir.appendingPathComponent("gancho.sqlite")
        let dirs = [storeDir, blobsDir, thumbsDir, reviewedDir, reviewedThumbsDir]
        let baseFiles = [
            dbURL, syncURL, pollURL, encMarker,
            blobsDir.appendingPathComponent(blobHash),
            thumbsDir.appendingPathComponent("\(blobHash).png"),
            reviewedDir.appendingPathComponent(reviewedHash),
            reviewedThumbsDir.appendingPathComponent("\(reviewedHash).png")
        ]
        let sidecars = ["-wal", "-shm"]
            .map { URL(fileURLWithPath: dbURL.path + $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        let files = baseFiles + sidecars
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

    @Test("hardenPermissionsIfNeeded retries when a directory sweep fails")
    func hardenPermissionsRetriesAfterFailure() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try GRDBClipboardStore(directory: dir, passphrase: Self.hexPassphrase)
        let blobsDir = dir.appendingPathComponent("blobs", isDirectory: true)
        let permMarker = blobsDir.appendingPathComponent(BlobStore.permissionsMarker)
        try FileManager.default.removeItem(at: permMarker)

        store.blobsForMaintenance.hardenPermissionsIfNeeded(tighten: { _ in false })
        #expect(!FileManager.default.fileExists(atPath: permMarker.path))

        store.blobsForMaintenance.hardenPermissionsIfNeeded()
        #expect(try posixMode(of: permMarker) == 0o600)
        #expect(try posixMode(of: blobsDir) == 0o700)
    }

    @Test("Tightening the live database files keeps this process's SQLite locks")
    func tighteningKeepsSQLiteLocks() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try GRDBClipboardStore(directory: dir, passphrase: Self.hexPassphrase)
        try withExtendedLifetime(store) {
            try PrivateFilePermissions.prepareStoreFiles(
                in: dir, dbPath: dir.appendingPathComponent("gancho.sqlite").path)
            let paths = ["gancho.sqlite", "gancho.sqlite-shm"]
                .map { dir.appendingPathComponent($0).path }
            // Open both before probing: closing either one drops locks too.
            let descriptors = paths.map { open($0, O_RDWR | O_CLOEXEC) }
            defer { for descriptor in descriptors { close(descriptor) } }
            for (path, descriptor) in zip(paths, descriptors) {
                try #require(descriptor >= 0)
                #expect(
                    flock(descriptor, LOCK_EX | LOCK_NB) == -1 && errno == EWOULDBLOCK,
                    "\(path) must stay locked while a store is open")
            }
        }
    }

    @Test("A symlinked blob directory never records a finished sweep")
    func symlinkedBlobDirectoryLeavesNoMarker() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        BlobStore(directory: link).hardenPermissionsIfNeeded()

        #expect(
            !FileManager.default.fileExists(
                atPath: target.appendingPathComponent(BlobStore.permissionsMarker).path))
    }

    @Test("A blob directory that refuses the sentinels still opens the store")
    func unwritableSentinelsDoNotFailTheOpen() async throws {
        let dir = try makeTempDirectory()
        let blobsDir = dir.appendingPathComponent("blobs", isDirectory: true)
        defer {
            _ = chmod(blobsDir.path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        try FileManager.default.createDirectory(at: blobsDir, withIntermediateDirectories: true)
        #expect(chmod(blobsDir.path, 0o500) == 0)

        let store = try GRDBClipboardStore(directory: dir, passphrase: Self.hexPassphrase)
        #expect(try await store.items().isEmpty)
    }

    @Test("The orphan sweep removes abandoned staged files and keeps fresh ones")
    func orphanSweepRemovesAbandonedStagedFiles() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let blobs = BlobStore(directory: dir)
        let hash = try blobs.write(Self.tinyPNG)
        let thumbsDir = dir.appendingPathComponent("thumbnails", isDirectory: true)

        let abandoned = [dir, thumbsDir].map { $0.appendingPathComponent(".old.\(UUID()).tmp") }
        let fresh = dir.appendingPathComponent(".fresh.\(UUID()).tmp")
        for file in abandoned + [fresh] { try Data("clip".utf8).write(to: file) }
        for file in abandoned {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: file.path)
        }

        #expect(blobs.removeAll(except: [hash]) == 0)
        for file in abandoned { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(try blobs.read(hash: hash) == Self.tinyPNG)
    }

    @Test("Permission tightening skips symlinks without altering target modes")
    func tighteningSkipsSymlinksWithoutModifyingTargets() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let external = root.appendingPathComponent("external.txt")
        try Data("outside".utf8).write(to: external)
        #expect(chmod(external.path, 0o644) == 0)

        let blobsDir = root.appendingPathComponent("blobs", isDirectory: true)
        try PrivateFilePermissions.ensurePrivateDirectory(blobsDir)
        let link = blobsDir.appendingPathComponent("escape-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)

        #expect(PrivateFilePermissions.tightenPrivateFileIfPresent(link))
        #expect(PrivateFilePermissions.tightenDirectoryContents(blobsDir))
        #expect(try posixMode(of: external) == 0o644)
    }

    @Test("Plaintext thumbnailURL and .key-check files enforce 0600 permissions")
    func plaintextThumbnailURLAndUnrecoverableKeyCheckEnforce0600() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try GRDBClipboardStore(directory: dir, passphrase: nil)
        let hash = try store.blobsForMaintenance.write(Self.tinyPNG)
        let thumbsDir = dir.appendingPathComponent("blobs/thumbnails", isDirectory: true)
        try? FileManager.default.removeItem(at: thumbsDir.appendingPathComponent("\(hash).png"))

        let thumbURL = try #require(try store.blobsForMaintenance.thumbnailURL(for: hash))
        #expect(try posixMode(of: thumbURL) == 0o600)

        _ = try await store.unrecoverableLocalClipIDs()
        let keyCheck = dir.appendingPathComponent("blobs/\(GRDBClipboardStore.keyCheckFile)")
        #expect(try posixMode(of: keyCheck) == 0o600)
    }
}

extension StorageHygieneTests {
    @Test("A bulk deletion leaves no deleted term in the FTS index and keeps secure-delete on")
    func bulkDeletionScrubsFTSIndex() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBClipboardStore(directory: dir, passphrase: nil)
        let sentinel = "z9q4x7m2k8p1v5n3"
        let kept = ClipItem(kind: .text, preview: "survivor", contentHash: "kept")
        try await store.insert(kept, content: .text("survivor"))
        let count = SQLiteHygiene.bulkDeletionThreshold
        try await importSensitive(count, sharing: sentinel, into: store)
        // A small buffer flushes delete markers mid-batch, as a real purge does.
        try await store.writer.write { db in
            try db.execute(sql: "INSERT INTO clip_fts(clip_fts, rank) VALUES('hashsize', 8000)")
        }
        #expect(try await indexBlocks(containing: sentinel, in: store) > 0)

        #expect(try await store.deleteAllSensitive() == count)

        #expect(try await indexBlocks(containing: sentinel, in: store) == 0)
        #expect(
            try await store.search(ClipSearchQuery(text: "survivor"), limit: 10).map(\.id) == [
                kept.id
            ])
        let secureDelete = try await store.writer.write { db in
            try db.execute(sql: "INSERT INTO clip_fts(clip_fts) VALUES('integrity-check')")
            return try Int.fetchOne(
                db, sql: "SELECT v FROM clip_fts_config WHERE k = 'secure-delete'")
        }
        #expect(secureDelete == 1)
    }

    @Test("A failed bulk deletion keeps the rows and secure-delete on, even if the caller commits")
    func failedBulkDeletionRollsBack() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBClipboardStore(directory: dir, passphrase: nil)
        let sentinel = "z9q4x7m2k8p1v5n3"
        let count = SQLiteHygiene.bulkDeletionThreshold
        try await importSensitive(count, sharing: sentinel, into: store)
        try await store.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER refuse BEFORE DELETE ON clip
                    WHEN old.contentHash = 'bulk-\(count - 1)'
                    BEGIN SELECT RAISE(ABORT, 'refused'); END
                    """)
            #expect(throws: DatabaseError.self) {
                try SQLiteHygiene.deleteClips(where: "isSensitive = 1", in: db)
            }
        }
        #expect(try await store.sensitiveCount() == count)

        // The connection has to honor the option again, not just store it.
        try await store.writer.write { db in
            let option = "SELECT v FROM clip_fts_config WHERE k = 'secure-delete'"
            #expect(try Int.fetchOne(db, sql: option) == 1)
            try db.execute(sql: "DROP TRIGGER refuse")
            try db.execute(sql: "INSERT INTO clip_fts(clip_fts, rank) VALUES('hashsize', 8000)")
            try db.execute(sql: "DELETE FROM clip WHERE isSensitive = 1")
        }
        #expect(try await indexBlocks(containing: sentinel, in: store) == 0)
    }

    @Test("Only updates that change indexed text rewrite the FTS index")
    func updatesReindexOnlyChangedText() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBClipboardStore(directory: dir, passphrase: nil)
        try await importSensitive(50, sharing: "body", into: store)
        let index = "SELECT group_concat(id || hex(block)) FROM clip_fts_data"
        let before = try await store.writer.read { try String.fetchOne($0, sql: index) }

        try await store.writer.write { db in
            try db.execute(sql: "UPDATE clip SET needsUpload = 1, preview = preview")
        }
        #expect(try await store.writer.read { try String.fetchOne($0, sql: index) } == before)

        try await store.writer.write { db in
            try db.execute(sql: "UPDATE clip SET title = 'headline' WHERE contentHash = 'bulk-7'")
        }
        #expect(
            try await store.search(ClipSearchQuery(text: "headline"), limit: 10).map(\.contentHash)
                == ["bulk-7"])
    }

    private func importSensitive(
        _ count: Int, sharing term: String, into store: GRDBClipboardStore
    ) async throws {
        try await store.importBatch(
            (0..<count).map { index in
                let text = "\(term) \(index)"
                return (
                    ClipItem(
                        kind: .text, preview: text, contentHash: "bulk-\(index)", isSensitive: true),
                    .text(text)
                )
            })
    }

    /// Skips the first characters: FTS5 omits what a term shares with its neighbor.
    private func indexBlocks(
        containing token: String, in store: GRDBClipboardStore
    ) async throws -> Int {
        try await store.writer.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM clip_fts_data WHERE instr(block, ?) > 0",
                arguments: [Data(token.dropFirst(4).utf8)]) ?? 0
        }
    }
}
