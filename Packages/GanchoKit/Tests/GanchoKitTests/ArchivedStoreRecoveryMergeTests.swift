import Foundation
import GRDB
import Testing

@testable import GanchoKit

@Suite("ArchivedStoreRecovery — dual-key merge, undo, total count, and 30-day expiry")
struct ArchivedStoreRecoveryMergeTests {
    func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-merge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func sampleKey(fill: UInt8) -> String {
        String(repeating: String(format: "%02x", fill), count: 32)
    }

    func removeOwnershipFiles(in archiveDir: URL) {
        for name in [
            ".store-ownership.sqlite", ".store-ownership.sqlite-wal", ".store-ownership.sqlite-shm"
        ] {
            try? FileManager.default.removeItem(at: archiveDir.appendingPathComponent(name))
        }
    }

    func makePNGBytes(seed: UInt8) -> Data {
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, seed, seed ^ 0xFF, 0x42, 0x99])
    }

    private func seedDualKeyArchive(
        at archiveDir: URL, key: String, now: Date, imageClipID: UUID, imagePayload: Data
    ) async throws {
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: key)
        let workBoard = try await archived.createPinboard(name: "Archived Work", sfSymbol: "folder")
        for idx in 0..<10 {
            // The live store has all of these; only the first is newer in the archive.
            let item = ClipItem(
                createdAt: now.addingTimeInterval(-Double(idx + 10)),
                updatedAt: now.addingTimeInterval(idx == 0 ? 60 : -60),
                kind: .text, preview: "shared \(idx)", contentHash: "shared-dup-\(idx)",
                sourceDeviceName: "Mac", isPinned: idx == 0 || idx == 2)
            let inserted = try await archived.insert(item, content: .text("shared \(idx)"))
            if idx == 1 { try await archived.assign(clipID: inserted.id, toBoard: workBoard.id) }
        }
        for idx in 0..<39 {
            let item = ClipItem(
                createdAt: now.addingTimeInterval(-Double(idx + 100)),
                kind: .text, preview: "archived unique \(idx)", contentHash: "arc-unique-\(idx)",
                sourceDeviceName: "Mac")
            let inserted = try await archived.insert(item, content: .text("archived unique \(idx)"))
            if idx == 0 { try await archived.assign(clipID: inserted.id, toBoard: workBoard.id) }
            if idx == 1 {
                try await archived.assign(clipID: inserted.id, toBoard: Pinboard.favoritesID)
            }
        }
        let imageItem = ClipItem(
            id: imageClipID, createdAt: now.addingTimeInterval(-500),
            kind: .image, preview: "image clip", contentHash: "arc-image-hash",
            sourceDeviceName: "Mac")
        _ = try await archived.insert(
            imageItem, content: .binary(data: imagePayload, typeIdentifier: "public.png"))
        try await archived.writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET syncSystemFields = ?",
                arguments: [Data("old-ck-fields".utf8)])
            try db.execute(
                sql: "INSERT INTO sync_tombstone (recordID, deletedAt) VALUES (?, ?)",
                arguments: [UUID().uuidString, now])
        }
    }

    private func seedLiveStoreForDualKeyMerge(
        in dir: URL, key: String, now: Date
    ) async throws -> GRDBClipboardStore {
        let live = try GRDBClipboardStore(directory: dir, passphrase: key)
        for idx in 0..<10 {
            let item = ClipItem(
                createdAt: now.addingTimeInterval(-Double(idx + 1)), updatedAt: now,
                kind: .text, preview: "shared \(idx)", contentHash: "shared-dup-\(idx)",
                sourceDeviceName: "Mac", isPinned: false)
            _ = try await live.insert(item, content: .text("shared \(idx)"))
        }
        for idx in 0..<90 {
            let item = ClipItem(
                createdAt: now.addingTimeInterval(-Double(idx + 20)),
                kind: .text, preview: "live unique \(idx)", contentHash: "live-unique-\(idx)",
                sourceDeviceName: "Mac")
            _ = try await live.insert(item, content: .text("live unique \(idx)"))
        }
        return live
    }

    @Test(
        "Merges encrypted archive under key A into live store under key B with boards, pins, and re-sealed blobs"
    )
    func mergesDualKeyArchiveWithBoardsPinsAndBlobs() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyA = sampleKey(fill: 0xA1)
        let keyB = sampleKey(fill: 0xB2)
        let now = Date()
        let oldEpoch = Int(now.addingTimeInterval(-90 * 86_400).timeIntervalSince1970)
        let archiveName = ".unreadable-\(oldEpoch)-aaaa"
        let archiveDir = dir.appendingPathComponent(archiveName, isDirectory: true)
        let imagePayload = makePNGBytes(seed: 0x11)
        let imageClipID = UUID()

        try await seedDualKeyArchive(
            at: archiveDir, key: keyA, now: now, imageClipID: imageClipID,
            imagePayload: imagePayload)
        removeOwnershipFiles(in: archiveDir)

        let live = try await seedLiveStoreForDualKeyMerge(in: dir, key: keyB, now: now)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: keyB, sync: keyA))
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first {
                $0.id == archiveName
            })
        #expect(archive.kind == .unreadable)
        #expect(archive.expiresAt == nil)
        #expect(archive.clipCount == 50)

        let summary = try await ArchivedStoreRecovery.merge(
            archive: archive, in: dir, into: live,
            policy: RetentionPolicy(), now: now, keychain: keychain)
        #expect(
            summary
                == ArchivedStoreRecovery.MergeSummary(
                    insertedClips: 40, skippedDuplicates: 10, boardsCreated: 1,
                    membershipsAdded: 3, skippedSensitive: 0, missingBlobs: 0, damagedBlobs: 0,
                    savedFiltersAdded: 0, recipesAdded: 0))
        #expect(try await live.totalRowCount() == 140)

        let pinned = try await live.writer.read { db in
            try String.fetchAll(db, sql: "SELECT contentHash FROM clip WHERE isPinned = 1")
        }
        #expect(pinned == ["shared-dup-0"])
        if case .binary(let data, _) = try await live.content(for: imageClipID) {
            #expect(data == imagePayload)
        } else {
            Issue.record("Expected re-sealed binary payload in live store")
        }
        #expect(try await live.pinboards().contains { $0.name == "Archived Work" })

        let (syncedCount, tombstoneCount) = try await live.writer.read { db in
            let synced =
                try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM clip WHERE syncSystemFields IS NOT NULL") ?? 0
            let tombs = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_tombstone") ?? 0
            return (synced, tombs)
        }
        #expect(syncedCount == 0)
        #expect(tombstoneCount == 0)

        let entries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!entries.contains(archiveName))
        let mergedName = try #require(entries.first { $0.hasPrefix(".merged-archive-") })
        let expiry = try #require(ArchivedStoreRecovery.archivedCopyExpiryDate(forName: mergedName))
        #expect(expiry > now.addingTimeInterval(29 * 86_400))
    }

    #if SQLITE_HAS_CODEC
        @Test(
            "Merges raw-key SQLCipher archive while deriving BlobStore key from plain 64-hex passphrase"
        )
        func mergesRawKeyArchiveWithSealedBlobs() async throws {
            let dir = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }

            let keyA = sampleKey(fill: 0xC1)
            let keyB = sampleKey(fill: 0xD2)
            let now = Date()
            let archiveName = ".unreadable-\(Int(now.timeIntervalSince1970))-raw1"
            let archiveDir = dir.appendingPathComponent(archiveName, isDirectory: true)
            try FileManager.default.createDirectory(
                at: archiveDir, withIntermediateDirectories: true)

            let payload = makePNGBytes(seed: 0x55)
            let clipID = UUID()
            do {
                let archived = try GRDBClipboardStore.encryptedRawKeyAdopting(
                    directory: archiveDir, passphrase: keyA, allowingRawKeyMigration: true)
                _ = try await archived.insert(
                    ClipItem(
                        id: clipID, createdAt: now.addingTimeInterval(-60),
                        kind: .image, preview: "raw image", contentHash: "raw-img"),
                    content: .binary(data: payload, typeIdentifier: "public.png"))
            }
            removeOwnershipFiles(in: archiveDir)

            let live = try GRDBClipboardStore(directory: dir, passphrase: keyB)
            let keychain = KeychainPassphraseStore(
                operations: RecoveryMemoryKeychain(local: keyB, sync: keyA))
            let archive = RecoverableStoreArchive(
                id: archiveName, url: archiveDir, archivedAt: now, clipCount: 1,
                keySource: .synchronizable)

            let summary = try await ArchivedStoreRecovery.merge(
                archive: archive, in: dir, into: live,
                protection: .none, policy: RetentionPolicy(), now: now,
                keychain: keychain, tryingRawForm: true)
            #expect(summary.insertedClips == 1)
            #expect(summary.damagedBlobs == 0)
            #expect(summary.missingBlobs == 0)
            if case .binary(let restored, _) = try await live.content(for: clipID) {
                #expect(restored == payload)
            } else {
                Issue.record("Expected blob decrypted via plain passphrase from raw-key archive")
            }
        }
    #endif

    @Test(
        "inspectMerge predicts at-risk clips and protection board preserves them through RetentionEngine"
    )
    func inspectMergeAndProtectionPreserveOldClips() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyA = sampleKey(fill: 0x31)
        let keyB = sampleKey(fill: 0x32)
        let now = Date()
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-\(Int(now.timeIntervalSince1970))-old1", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: keyA)
            _ = try await archived.insert(
                ClipItem(
                    createdAt: now.addingTimeInterval(-400 * 86_400),
                    kind: .text, preview: "window expired", contentHash: "old-win"),
                content: .text("window expired"))
            _ = try await archived.insert(
                ClipItem(
                    createdAt: now.addingTimeInterval(-60),
                    kind: .text, preview: "explicit expired", contentHash: "old-exp",
                    expiresAt: now.addingTimeInterval(-10)),
                content: .text("explicit expired"))
            _ = try await archived.insert(
                ClipItem(
                    createdAt: now.addingTimeInterval(-60),
                    kind: .text, preview: "fresh clip", contentHash: "fresh-1"),
                content: .text("fresh clip"))
        }
        removeOwnershipFiles(in: archiveDir)

        let live = try GRDBClipboardStore(directory: dir, passphrase: keyB)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: keyB, sync: keyA))
        let policy = RetentionPolicy(global: .year)
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first)

        let inspection = try await ArchivedStoreRecovery.inspectMerge(
            archive: archive, in: dir, into: live, policy: policy, now: now, keychain: keychain)
        #expect(inspection.atRiskByWindow == 1)
        #expect(inspection.atRiskByExplicitExpiry == 1)
        #expect(inspection.atRiskProtectable == 2)

        let summary = try await ArchivedStoreRecovery.merge(
            archive: archive, in: dir, into: live,
            protection: .putAtRiskInBoard(name: "Restored"),
            policy: policy, now: now, keychain: keychain)
        #expect(summary.insertedClips == 3)
        #expect(summary.boardsCreated == 1)
        #expect(summary.membershipsAdded == 2)

        let purged = try await RetentionEngine(store: live).runPurge(policy: policy, now: now)
        #expect(purged.totalRowsPurged == 0)
        #expect(try await live.totalRowCount() == 3)
    }

    @Test(
        "Sensitive filter skips expired sensitive non-snippets while keeping sensitive snippets and non-sensitive JWTs"
    )
    func sensitiveFilterBehaviorDuringMerge() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyA = sampleKey(fill: 0x41)
        let keyB = sampleKey(fill: 0x42)
        let now = Date()
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-\(Int(now.timeIntervalSince1970))-sens", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let policy = RetentionPolicy(global: .year, sensitiveLifetime: 600)
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: keyA)
            _ = try await archived.insert(
                ClipItem(
                    createdAt: now.addingTimeInterval(-3600),
                    kind: .jwt, preview: "jwt", contentHash: "jwt-1",
                    isPinned: true, isSensitive: false),
                content: .text("eyJ.eyJ.sig"))
            _ = try await archived.insert(
                ClipItem(
                    createdAt: now.addingTimeInterval(-1200),
                    kind: .secret, preview: "expired secret", contentHash: "exp-sec",
                    isPinned: true, isSensitive: true),
                content: .text("secret-value"))
            var snippetRow = ClipRow(
                item: ClipItem(
                    createdAt: now.addingTimeInterval(-3600),
                    kind: .text, preview: "snippet", contentHash: "sens-snip", isSensitive: true))
            snippetRow.isSnippet = true
            snippetRow.contentText = "snippet body"
            let finalSnippetRow = snippetRow
            try await archived.writer.write { db in try finalSnippetRow.insert(db) }
            _ = try await archived.insert(
                ClipItem(
                    createdAt: now.addingTimeInterval(-400 * 86_400),
                    kind: .text, preview: "old plain", contentHash: "old-plain",
                    isSensitive: false),
                content: .text("old plain"))
        }
        removeOwnershipFiles(in: archiveDir)

        let live = try GRDBClipboardStore(directory: dir, passphrase: keyB)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: keyB, sync: keyA))
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first)

        let inspection = try await ArchivedStoreRecovery.inspectMerge(
            archive: archive, in: dir, into: live, policy: policy, now: now, keychain: keychain)
        #expect(inspection.atRiskBySensitive == 1)

        let summary = try await ArchivedStoreRecovery.merge(
            archive: archive, in: dir, into: live,
            policy: policy, now: now, keychain: keychain)
        #expect(summary.insertedClips == 3)
        #expect(summary.skippedSensitive == 1)
        #expect(try await live.totalRowCount() == 3)
    }

    private func seedBrokenBlobArchive(
        at archiveDir: URL, key: String, now: Date,
        validClipID: UUID, validPayload: Data, recognizedImageID: UUID
    ) async throws {
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: key)
        _ = try await archived.insert(
            ClipItem(
                id: validClipID, createdAt: now.addingTimeInterval(-30),
                kind: .image, preview: "good img", contentHash: "good-img"),
            content: .binary(data: validPayload, typeIdentifier: "public.png"))
        let damagedInserted = try await archived.insert(
            ClipItem(
                createdAt: now.addingTimeInterval(-40),
                kind: .image, preview: "bad img", contentHash: "bad-img"),
            content: .binary(data: makePNGBytes(seed: 0x77), typeIdentifier: "public.png"))
        let damagedHash = try #require(
            try await archived.writer.read { db in
                try String.fetchOne(
                    db, sql: "SELECT contentBlobHash FROM clip WHERE id = ?",
                    arguments: [damagedInserted.id.uuidString])
            })
        let damagedBlobURL = archiveDir.appendingPathComponent("blobs/\(damagedHash)")
        var corrupt = try Data(contentsOf: damagedBlobURL)
        corrupt[corrupt.count - 1] ^= 0xFF
        try corrupt.write(to: damagedBlobURL)

        var recognizedRow = ClipRow(
            item: ClipItem(
                id: recognizedImageID, createdAt: now.addingTimeInterval(-50),
                kind: .image, preview: "recognized", contentHash: "recognized-1"))
        recognizedRow.contentText = "recognized text"
        recognizedRow.contentBlobHash = damagedHash

        var missingRow = ClipRow(
            item: ClipItem(
                createdAt: now.addingTimeInterval(-60),
                kind: .image, preview: "missing img", contentHash: "missing-img"))
        missingRow.contentBlobHash = String(repeating: "1", count: 64)

        let finalRecognizedRow = recognizedRow
        let finalMissingRow = missingRow
        try await archived.writer.write { db in
            try finalRecognizedRow.insert(db)
            try finalMissingRow.insert(db)
        }
    }

    @Test("Handles uncheckpointed WAL, missing blob, and damaged blob without mutating archive")
    func handlesWalAndBrokenBlobs() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyA = sampleKey(fill: 0x51)
        let keyB = sampleKey(fill: 0x52)
        let now = Date()
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-\(Int(now.timeIntervalSince1970))-wal1", isDirectory: true)
        let validPayload = makePNGBytes(seed: 0x88)
        let validClipID = UUID()
        let recognizedImageID = UUID()

        try await seedBrokenBlobArchive(
            at: archiveDir, key: keyA, now: now, validClipID: validClipID,
            validPayload: validPayload, recognizedImageID: recognizedImageID)
        removeOwnershipFiles(in: archiveDir)

        let dbURL = archiveDir.appendingPathComponent(GRDBClipboardStore.databaseFilename)
        let dbBefore = try Data(contentsOf: dbURL)
        let live = try GRDBClipboardStore(directory: dir, passphrase: keyB)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: keyB, sync: keyA))
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first)

        _ = try await ArchivedStoreRecovery.inspectMerge(
            archive: archive, in: dir, into: live, policy: RetentionPolicy(), now: now,
            keychain: keychain)
        #expect(try Data(contentsOf: dbURL) == dbBefore)

        let summary = try await ArchivedStoreRecovery.merge(
            archive: archive, in: dir, into: live, policy: RetentionPolicy(), now: now,
            keychain: keychain)
        #expect(summary.insertedClips == 1)
        #expect(summary.missingBlobs == 1)
        #expect(summary.damagedBlobs == 1)
        #expect(try await live.totalRowCount() == 1)
        #expect(try Data(contentsOf: dbURL) == dbBefore)

        if case .binary(let data, _) = try await live.content(for: validClipID) {
            #expect(data == validPayload)
        } else {
            Issue.record("Expected valid image payload")
        }
        #expect(try await live.content(for: recognizedImageID) == nil)
    }
}

extension ArchivedStoreRecoveryMergeTests {
    private struct InjectedMergeFailure: Error {}

    @Test("Merges older-schema archive via isolated temp-copy migration without mutating original")
    func mergesOlderSchemaArchive() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyA = sampleKey(fill: 0x61)
        let keyB = sampleKey(fill: 0x62)
        let now = Date()
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-\(Int(now.timeIntervalSince1970))-v1db", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)

        let dbURL = archiveDir.appendingPathComponent(GRDBClipboardStore.databaseFilename)
        do {
            var config = Configuration()
            #if SQLITE_HAS_CODEC
                config.prepareDatabase { db in
                    try SQLCipherKeying.configure(db, key: keyA)
                }
            #endif
            let queue = try DatabaseQueue(path: dbURL.path, configuration: config)
            try GanchoDatabaseMigrator.make().migrate(
                queue, upTo: GanchoDatabaseMigrator.Identifier.clips.rawValue)
            try await queue.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO clip
                            (id, createdAt, updatedAt, kind, title, preview, contentHash,
                             isPinned, isSensitive, tags, contentText)
                        VALUES (?, ?, ?, 'text', '', 'legacy clip', 'legacy-hash', 0, 0, '[]', 'legacy body')
                        """,
                    arguments: [UUID().uuidString, now, now])
            }
        }
        let originalBytes = try Data(contentsOf: dbURL)

        let live = try GRDBClipboardStore(directory: dir, passphrase: keyB)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: keyB, sync: keyA))
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first)

        _ = try await ArchivedStoreRecovery.inspectMerge(
            archive: archive, in: dir, into: live, policy: RetentionPolicy(), now: now,
            keychain: keychain)
        #expect(try Data(contentsOf: dbURL) == originalBytes)

        let summary = try await ArchivedStoreRecovery.merge(
            archive: archive, in: dir, into: live, policy: RetentionPolicy(), now: now,
            keychain: keychain)
        #expect(summary.insertedClips == 1)
        #expect(try await live.totalRowCount() == 1)
    }

    @Test("Mid-merge failure rolls back cleanly and retry yields exact count with zero duplicates")
    func midMergeFailureRollsBackAndRetryIsIdempotent() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyA = sampleKey(fill: 0x71)
        let keyB = sampleKey(fill: 0x72)
        let now = Date()
        let archiveDir = dir.appendingPathComponent(
            ".unreadable-\(Int(now.timeIntervalSince1970))-fail", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: keyA)
            for idx in 0..<5 {
                _ = try await archived.insert(
                    ClipItem(
                        createdAt: now.addingTimeInterval(-Double(idx)),
                        kind: .text, preview: "arc \(idx)", contentHash: "arc-\(idx)"),
                    content: .text("arc \(idx)"))
            }
        }
        removeOwnershipFiles(in: archiveDir)

        let live = try GRDBClipboardStore(directory: dir, passphrase: keyB)
        _ = try await live.insert(
            ClipItem(createdAt: now, kind: .text, preview: "live", contentHash: "live-0"),
            content: .text("live"))
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: keyB, sync: keyA))
        let archive = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain).first)

        await #expect(throws: InjectedMergeFailure.self) {
            _ = try await ArchivedStoreRecovery.merge(
                archive: archive, in: dir, into: live,
                protection: .none, policy: RetentionPolicy(), now: now,
                keychain: keychain, beforeCommit: { throw InjectedMergeFailure() })
        }
        #expect(try await live.totalRowCount() == 1)
        #expect(FileManager.default.fileExists(atPath: archiveDir.path))

        let retry = try await ArchivedStoreRecovery.merge(
            archive: archive, in: dir, into: live,
            policy: RetentionPolicy(), now: now, keychain: keychain)
        #expect(retry.insertedClips == 5)
        #expect(retry.skippedDuplicates == 0)
        #expect(try await live.totalRowCount() == 6)
        #expect(!FileManager.default.fileExists(atPath: archiveDir.path))
    }

    private func writeSyncCheckpoints(in dir: URL, content: String = "checkpoint") throws {
        for syncFile in [SyncStateStore.filename, SyncStateStore.pollFilename] {
            try Data(content.utf8).write(to: dir.appendingPathComponent(syncFile))
        }
    }

    @Test(
        "Replace -> Undo -> Replace cleans sync files and returns displaced store to .unreadable-*")
    func replaceUndoReplaceLifecycle() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = sampleKey(fill: 0x81)
        let now = Date()
        let archiveName = ".unreadable-\(Int(now.timeIntervalSince1970))-orig"
        let archiveDir = dir.appendingPathComponent(archiveName, isDirectory: true)
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        do {
            let archived = try GRDBClipboardStore(directory: archiveDir, passphrase: key)
            _ = try await archived.insert(
                ClipItem(createdAt: now, kind: .text, preview: "archived 1", contentHash: "a1"),
                content: .text("archived 1"))
        }
        removeOwnershipFiles(in: archiveDir)
        do {
            let live = try GRDBClipboardStore(directory: dir, passphrase: key)
            for idx in 0..<3 {
                _ = try await live.insert(
                    ClipItem(
                        createdAt: now.addingTimeInterval(-Double(idx)),
                        kind: .text, preview: "live \(idx)", contentHash: "l\(idx)"),
                    content: .text("live \(idx)"))
            }
        }
        try writeSyncCheckpoints(in: dir)
        let keychain = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: key, sync: nil))

        try ArchivedStoreRecovery.restore(archiveNamed: archiveName, into: dir, keychain: keychain)
        let replaced = try #require(
            ArchivedStoreRecovery.discover(in: dir, keychain: keychain, expiryFloor: now)
                .first { $0.kind == .replacedByRestore })
        #expect(replaced.clipCount == 3)
        #expect(replaced.expiresAt != nil)

        try writeSyncCheckpoints(in: dir, content: "new-checkpoint")
        try ArchivedStoreRecovery.restore(archiveNamed: replaced.id, into: dir, keychain: keychain)
        let afterUndo = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!afterUndo.contains(replaced.id))
        #expect(!afterUndo.contains { $0.hasPrefix(".replaced-by-restore-") })
        let returnedUnreadable = try #require(afterUndo.first { $0.hasPrefix(".unreadable-") })
        let discoveredAfterUndo = ArchivedStoreRecovery.discover(
            in: dir, keychain: keychain, expiryFloor: now)
        #expect(discoveredAfterUndo.map(\.id) == [returnedUnreadable])
        #expect(discoveredAfterUndo.first?.kind == .unreadable)
        #expect(discoveredAfterUndo.first?.expiresAt == nil)

        try ArchivedStoreRecovery.restore(
            archiveNamed: returnedUnreadable, into: dir, keychain: keychain)
        let afterSecondReplace = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!afterSecondReplace.contains(returnedUnreadable))
        #expect(afterSecondReplace.contains { $0.hasPrefix(".replaced-by-restore-") })
        let live = try GRDBClipboardStore(directory: dir, passphrase: key)
        #expect(try await live.totalRowCount() == 1)
    }

    @Test("totalRowCount includes Free-tier isArchived rows while count excludes them")
    func totalRowCountIncludesArchivedRows() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try GRDBClipboardStore(directory: dir)
        let visible = try await store.insert(
            ClipItem(kind: .text, preview: "visible", contentHash: "vis"),
            content: .text("visible"))
        let archived = try await store.insert(
            ClipItem(kind: .text, preview: "archived", contentHash: "arc"),
            content: .text("archived"))
        try await store.writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET isArchived = 1 WHERE id = ?",
                arguments: [archived.id.uuidString])
        }

        #expect(visible.id != archived.id)
        #expect(try await store.count() == 1)
        #expect(try await store.totalRowCount() == 2)
    }

    private func seedExpiryFolders(
        in dir: URL, now: Date
    ) throws -> (
        unreadable: String, unparseable: String
    ) {
        let manager = FileManager.default
        let old90d = Int(now.addingTimeInterval(-90 * 86_400).timeIntervalSince1970)
        let recent10d = Int(now.addingTimeInterval(-10 * 86_400).timeIntervalSince1970)
        let oldUnreadable = ".unreadable-\(old90d)-u1"
        let unparseableReplaced = ".replaced-by-restore-legacy-noepoch"
        let names = [
            oldUnreadable, ".replaced-by-restore-\(old90d)-r1", ".merged-archive-\(old90d)-m1",
            ".set-aside-by-undo-\(old90d)-s1", ".deleting-\(old90d)-d1",
            ".merged-archive-\(recent10d)-m2", unparseableReplaced
        ]
        for name in names {
            let folder = dir.appendingPathComponent(name, isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 4096).write(to: folder.appendingPathComponent("gancho.sqlite"))
        }
        return (oldUnreadable, unparseableReplaced)
    }

    @Test(
        "30-day auto-expiry honors first-launch activation floor and never prunes .unreadable-* or unparseable folders"
    )
    func autoExpiryRespectsActivationFloorAndSafetyRules() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = FileManager.default

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let seeded = try seedExpiryFolders(in: dir, now: now)

        let suiteName = "gancho.expiry.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let floor = ArchivedStoreRecovery.expiryActivationDate(in: defaults, now: now)
        #expect(floor == now)
        #expect(
            ArchivedStoreRecovery.expiryActivationDate(
                in: defaults, now: now.addingTimeInterval(3600)) == now)

        let retention = ArchivedStoreRecovery.archivedCopyRetentionInterval
        #expect(
            ArchivedStoreRecovery.archivedCopies(in: dir, expiryFloor: floor).earliestExpiry
                == now.addingTimeInterval(retention))
        #expect(
            try ArchivedStoreRecovery.pruneExpiredArchivedCopies(
                in: dir, expiryFloor: floor, now: now
            ).deleted.folders == 0)
        #expect(
            try ArchivedStoreRecovery.pruneExpiredArchivedCopies(
                in: dir, expiryFloor: floor, now: now.addingTimeInterval(29 * 86_400)
            ).deleted.folders == 0)

        let day10 = now.addingTimeInterval(10 * 86_400)
        let freshAfterFloor = ".merged-archive-\(Int(day10.timeIntervalSince1970))-m3"
        try manager.createDirectory(
            at: dir.appendingPathComponent(freshAfterFloor, isDirectory: true),
            withIntermediateDirectories: true)

        let prunedDay31 = try ArchivedStoreRecovery.pruneExpiredArchivedCopies(
            in: dir, expiryFloor: floor, now: now.addingTimeInterval(31 * 86_400))
        #expect(prunedDay31.deleted.folders == 5)
        let remaining = Set(
            try manager.contentsOfDirectory(atPath: dir.path).filter {
                !$0.hasPrefix(".store-ownership.sqlite")
            })
        #expect(remaining == [seeded.unreadable, seeded.unparseable, freshAfterFloor])
        #expect(
            ArchivedStoreRecovery.archivedCopies(in: dir, expiryFloor: floor).earliestExpiry
                == day10.addingTimeInterval(retention))

        try Data("{}".utf8).write(
            to: dir.appendingPathComponent(ArchivedStoreRecovery.pendingRestoreJournalName))
        #expect(throws: ArchivedStoreRecovery.Failure.recoveryInProgress) {
            try ArchivedStoreRecovery.pruneExpiredArchivedCopies(
                in: dir, expiryFloor: floor, now: now.addingTimeInterval(90 * 86_400))
        }
        #expect(manager.fileExists(atPath: dir.appendingPathComponent(freshAfterFloor).path))
    }
}
