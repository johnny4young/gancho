import CoreGraphics
import Foundation
import GRDB
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import GanchoKit

/// The archive is the only copy of its clips until a merge is safe on disk.
@Suite("ArchivedStoreRecovery — a merge never costs the archive a clip")
struct ArchivedStoreMergeSafetyTests {
    private let now = Date()
    private let liveKey = String(repeating: "b2", count: 32)
    private let archiveKey = String(repeating: "a1", count: 32)
    private let image = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x42, 0x99])

    private var keychain: KeychainPassphraseStore {
        KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: liveKey, sync: archiveKey))
    }

    private struct Fixture {
        let directory: URL
        let live: GRDBClipboardStore
        let archive: RecoverableStoreArchive
    }

    /// An archive with one image and one text clip.
    private func makeArchive(
        preparing prepare: (GRDBClipboardStore) async throws -> Void = { _ in }
    ) async throws -> (directory: URL, archive: RecoverableStoreArchive) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-merge-safety-\(UUID().uuidString)", isDirectory: true)
        let name = ".unreadable-\(Int(now.timeIntervalSince1970))-safe"
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let archived = try GRDBClipboardStore(directory: folder, passphrase: archiveKey)
            _ = try await archived.insert(
                ClipItem(createdAt: now, kind: .image, preview: "image", contentHash: "image"),
                content: .binary(data: image, typeIdentifier: "public.png"))
            _ = try await archived.insert(
                ClipItem(createdAt: now, kind: .text, preview: "text", contentHash: "text"),
                content: .text("text"))
            try await prepare(archived)
        }
        return (
            directory,
            try #require(ArchivedStoreRecovery.discover(in: directory, keychain: keychain).first)
        )
    }

    /// The archive beside an empty open store.
    private func makeFixture(
        preparing prepare: (GRDBClipboardStore) async throws -> Void = { _ in }
    ) async throws -> Fixture {
        let (directory, archive) = try await makeArchive(preparing: prepare)
        return Fixture(
            directory: directory,
            live: try GRDBClipboardStore(directory: directory, passphrase: liveKey),
            archive: archive)
    }

    private func merge(_ fixture: Fixture) async throws -> ArchivedStoreRecovery.MergeSummary {
        try await ArchivedStoreRecovery.merge(
            archive: fixture.archive, in: fixture.directory, into: fixture.live,
            policy: RetentionPolicy(), now: now, keychain: keychain)
    }

    private var picture: ClipContent { .binary(data: image, typeIdentifier: "public.png") }

    private func blobURL(in fixture: Fixture) -> URL {
        fixture.archive.url.appendingPathComponent("blobs/\(GanchoArchive.sha256(image))")
    }

    private func imageContents(in store: GRDBClipboardStore) async throws -> [ClipContent] {
        let rows = try await store.writer.read { db in
            try ClipRow.filter(Column("kind") == "image").fetchAll(db)
        }
        return try rows.compactMap { try store.content(from: $0) }
    }

    private func isOffered(_ fixture: Fixture) -> Bool {
        ArchivedStoreRecovery.discover(in: fixture.directory, keychain: keychain)
            .contains { $0.id == fixture.archive.id }
    }

    @Test("A blob the store can’t write stops the merge and keeps the archive")
    func failedBlobWriteStopsMerge() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let blobs = fixture.live.blobsForMaintenance.directory
        try? FileManager.default.removeItem(at: blobs)
        try Data().write(to: blobs)

        await #expect(throws: (any Error).self) { try await merge(fixture) }
        #expect(try await fixture.live.totalRowCount() == 0)
        #expect(isOffered(fixture))

        try FileManager.default.removeItem(at: blobs)
        #expect(try await merge(fixture).insertedClips == 2)
        #expect(!isOffered(fixture))
    }

    @Test("A blob whose file can’t be read now is skipped, and the archive stays to retry")
    func unreadableBlobFileKeepsArchive() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let blob = blobURL(in: fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blob.path)

        let first = try await merge(fixture)
        #expect(first.insertedClips == 1)
        #expect(first.damagedBlobs == 1)
        #expect(isOffered(fixture))

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: blob.path)
        let second = try await merge(fixture)
        #expect(second.insertedClips == 1)
        #expect(second.skippedDuplicates == 1)
        #expect(!isOffered(fixture))
    }

    @Test("An image is never merged as its recognized text, and a retry brings the picture")
    func unreadableImageKeepsItsPicture() async throws {
        let fixture = try await makeFixture { archived in
            try await archived.writer.write { db in
                try db.execute(
                    sql: "UPDATE clip SET contentText = 'recognized' WHERE kind = 'image'")
            }
        }
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let blob = blobURL(in: fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blob.path)
        #expect(try await merge(fixture).insertedClips == 1)
        #expect(try await fixture.live.pendingUploads().map(\.content) == [.text("text")])
        #expect(isOffered(fixture))

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: blob.path)
        #expect(try await merge(fixture).insertedClips == 1)
        #expect(try await imageContents(in: fixture.live) == [picture])
        #expect(!isOffered(fixture))
    }

    @Test("A merge gives a clip already here the picture it lacks")
    func fillsMissingPicture() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        var broken = ClipRow(
            item: ClipItem(createdAt: now, kind: .image, preview: "image", contentHash: "image"))
        broken.contentText = "recognized here"
        var edited = ClipRow(
            item: ClipItem(createdAt: now, kind: .text, preview: "text", contentHash: "text"))
        edited.contentText = "edited here"
        try await fixture.live.writer.write { [broken, edited] db in
            try broken.insert(db)
            try edited.insert(db)
            try db.execute(sql: "UPDATE clip SET needsUpload = 0, syncSystemFields = x'00'")
        }

        #expect(try await merge(fixture).skippedDuplicates == 2)
        #expect(try await imageContents(in: fixture.live) == [picture])
        // Only the repaired clip changed, so only it uploads.
        #expect(try await fixture.live.pendingUploads().map(\.content) == [picture])
        let texts = try await fixture.live.writer.read { db in
            try String.fetchAll(db, sql: "SELECT contentText FROM clip ORDER BY contentText")
        }
        #expect(texts == ["edited here", "recognized here"])
    }

    @Test("Each blob is tried with every key; one under a lost key keeps the archive")
    func triesEveryKeyPerBlob() async throws {
        for (key, isReachable) in [
            (liveKey, true), (String(repeating: "c3", count: 32), false)
        ] {
            let fixture = try await makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let blob = blobURL(in: fixture)
            try FileManager.default.removeItem(at: blob)
            try BlobStore(
                directory: blob.deletingLastPathComponent(),
                encryptionKeyData: BlobStore.encryptionKeyData(for: key)
            ).write(image)

            let summary = try await merge(fixture)
            #expect(summary.insertedClips == (isReachable ? 2 : 1))
            #expect(summary.damagedBlobs == (isReachable ? 0 : 1))
            #expect(try await imageContents(in: fixture.live) == (isReachable ? [picture] : []))
            #expect(isOffered(fixture) == !isReachable)
        }
    }

    @Test("Only a blob that is not there counts as missing")
    func unreadableBlobFolderKeepsArchive() async throws {
        let fixture = try await makeFixture()
        let blobs = blobURL(in: fixture).deletingLastPathComponent()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: blobs.path)
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blobs.path)
        let locked = try await merge(fixture)
        #expect(locked.damagedBlobs == 1)
        #expect(locked.missingBlobs == 0)
        #expect(isOffered(fixture))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blobs.path)
        try FileManager.default.removeItem(at: blobs)
        let gone = try await merge(fixture)
        #expect(gone.missingBlobs == 1)
        #expect(!isOffered(fixture))
    }

    @Test("Saved filters and recipes come across once and never replace the ones here")
    func mergesFiltersAndRecipes() async throws {
        let archivedBoard = UUID()
        let shared = SmartCollectionRule(name: "Shared", textContains: "archived")
        let filter = SmartCollectionRule(name: "Work", boardID: archivedBoard)
        let recipe = TextRecipe(
            name: "Mine", steps: [TextActionStep(actionID: TextActionCatalog.trimLines)])
        var preset = TextRecipePresets.all[0]
        preset.name = "My OCR"
        // An unreadable image keeps the archive, so the merge can run twice.
        let fixture = try await makeFixture { [preset] archived in
            try await archived.writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO pinboard
                            (id, name, sfSymbol, sortIndex, createdAt, isSystem, needsUpload)
                        VALUES (?, 'Work', 'folder', 1, ?, 0, 1)
                        """, arguments: [archivedBoard.uuidString, now])
            }
            for rule in [shared, filter] { try await archived.saveFilter(rule) }
            for each in [recipe, preset] { try await archived.saveTextRecipe(each) }
        }
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0], ofItemAtPath: blobURL(in: fixture).path)
        let board = try await fixture.live.createPinboard(name: "Work", sfSymbol: "folder")
        var localShared = shared
        localShared.textContains = "local"
        try await fixture.live.saveFilter(localShared)
        let deletedPreset = TextRecipePresets.all[1]
        try await fixture.live.deleteTextRecipe(id: deletedPreset.id.uuidString)

        let first = try await merge(fixture)
        #expect(first.savedFiltersAdded == 2)
        #expect(first.recipesAdded == 2)
        let second = try await merge(fixture)
        #expect(second.savedFiltersAdded == 0)
        #expect(second.recipesAdded == 0)

        let filters = try await fixture.live.savedFilters()
        #expect(filters.count == 3)
        #expect(filters.contains(localShared))
        #expect(filters.contains { $0.name == "Shared" && $0.textContains == "archived" })
        #expect(filters.first { $0.name == "Work" }?.boardID == board.id)
        let recipes = try await fixture.live.textRecipes().compactMap(\.recipe)
        #expect(recipes.contains(recipe))
        #expect(recipes.contains(TextRecipePresets.all[0]))
        #expect(recipes.contains { $0.name == "My OCR" })
        #expect(!recipes.contains(deletedPreset))
    }

    @Test("Merged clips are in the database file, not only its WAL, when the archive is retired")
    func retiredArchiveSurvivesLosingTheWAL() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        _ = try await merge(fixture)
        #expect(!isOffered(fixture))

        // What a power loss may leave: the database file without its WAL.
        let survivor = fixture.directory.appendingPathComponent("survivor", isDirectory: true)
        try FileManager.default.createDirectory(at: survivor, withIntermediateDirectories: true)
        let database = GRDBClipboardStore.databaseFilename
        try FileManager.default.copyItem(
            at: fixture.directory.appendingPathComponent(database),
            to: survivor.appendingPathComponent(database))
        let reopened = try GRDBClipboardStore(directory: survivor, passphrase: liveKey)
        #expect(try await reopened.totalRowCount() == 2)
    }

    @Test("An archive keeps its name while a reader holds back the checkpoint")
    func blockedCheckpointKeepsArchive() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let pool = try #require(fixture.live.writer as? DatabasePool)
        do {
            let reader = try pool.makeSnapshot()
            #expect(try await merge(fixture).insertedClips == 2)
            #expect(isOffered(fixture))
            withExtendedLifetime(reader) {}
        }

        let retry = try await merge(fixture)
        #expect(retry.insertedClips == 0)
        #expect(retry.skippedDuplicates == 2)
        #expect(!isOffered(fixture))
    }

    @Test("A board left without a name comes across; an unnamed sync stub does not")
    func mergesBlankNamedBoards() async throws {
        let fixture = try await makeFixture { archived in
            try await archived.writer.write { db in
                for (id, symbol, queued) in [
                    (UUID(), "hammer", true), (UUID(), "questionmark", false)
                ] {
                    try db.execute(
                        sql: """
                            INSERT INTO pinboard
                                (id, name, sfSymbol, sortIndex, createdAt, isSystem, needsUpload)
                            VALUES (?, '', ?, 1, ?, 0, ?)
                            """,
                        arguments: [id.uuidString, symbol, now, queued])
                }
            }
        }
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        #expect(try await merge(fixture).boardsCreated == 1)
        let symbols = try await fixture.live.pinboards().map(\.sfSymbol)
        #expect(symbols.contains("hammer"))
        #expect(!symbols.contains("questionmark"))
    }

    @Test("A merged secret keeps its protection and never waits for upload")
    func mergedSecretStaysLocal() async throws {
        let secretID = UUID()
        let fixture = try await makeFixture { archived in
            _ = try await archived.insert(
                ClipItem(
                    id: secretID, createdAt: now, kind: .secret, preview: "masked",
                    contentHash: "secret", isPinned: true, isSensitive: true),
                content: .text("masked"))
            try await archived.assign(clipID: secretID, toBoard: Pinboard.favoritesID)
        }
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        #expect(try await merge(fixture).insertedClips == 3)
        let uploads = try await fixture.live.pendingUploads().map(\.item.contentHash)
        #expect(Set(uploads) == ["image", "text"])
        let sensitive = try await fixture.live.writer.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM clip WHERE isSensitive = 1")
        }
        #expect(sensitive == [secretID.uuidString])
    }

    @Test(
        "Undoing a completed restore finishes after a crash at any move",
        arguments: 0...4)
    func undoOfCompletedRestoreResumes(movesBeforeCrash: Int) async throws {
        let (directory, archive) = try await makeArchive()
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = FileManager.default
        // A closed store beside a replaced copy, as a completed restore leaves them.
        let replaced = ".replaced-by-restore-\(Int(now.timeIntervalSince1970))-back"
        try manager.moveItem(
            at: archive.url, to: directory.appendingPathComponent(replaced))
        do {
            let live = try GRDBClipboardStore(directory: directory, passphrase: liveKey)
            _ = try await live.insert(
                ClipItem(createdAt: now, kind: .text, preview: "live", contentHash: "live"),
                content: .text("live"))
        }

        let displaced = ".unreadable-\(Int(now.timeIntervalSince1970))-displaced"
        try manager.createDirectory(
            at: directory.appendingPathComponent(displaced), withIntermediateDirectories: false)
        func present(_ folder: URL) -> [String] {
            StoreGenerationRecovery.members.filter {
                manager.fileExists(atPath: folder.appendingPathComponent($0).path)
            }
        }
        let journal = ArchivedStoreRecovery.InProgressRestoreJournal(
            archiveName: replaced, backupName: displaced,
            currentMembers: present(directory),
            archiveMembers: present(directory.appendingPathComponent(replaced)))
        try ArchivedStoreRecovery.writeJournalAtomically(
            journal, named: ArchivedStoreRecovery.inProgressJournalName, in: directory)
        let moves =
            journal.currentMembers.map { ($0, "", displaced) }
            + journal.archiveMembers.map { ($0, replaced, "") }
        #expect(moves.count >= 4)
        for (member, source, target) in moves.prefix(movesBeforeCrash) {
            try manager.moveItem(
                at: directory.appendingPathComponent(source).appendingPathComponent(member),
                to: directory.appendingPathComponent(target).appendingPathComponent(member))
        }

        #expect(
            try ArchivedStoreRecovery.applyPendingRestoreIfNeeded(
                in: directory, keychain: keychain))
        let undone = try GRDBClipboardStore(directory: directory, passphrase: archiveKey)
        #expect(try await undone.totalRowCount() == 2)
        let offered = ArchivedStoreRecovery.discover(in: directory, keychain: keychain)
        #expect(offered.map(\.id) == [displaced])
        #expect(offered.first?.clipCount == 1)
        #expect(offered.first?.expiresAt == nil)
    }

    @Test("A picture the store already has needs none from the archive")
    func livePictureCompletesMerge() async throws {
        let fixture = try await makeFixture { archived in
            try await archived.writer.write { db in
                try db.execute(
                    sql: "UPDATE clip SET isPinned = 1, updatedAt = ? WHERE kind = 'image'",
                    arguments: [now.addingTimeInterval(60)])
            }
        }
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        _ = try await fixture.live.insert(
            ClipItem(createdAt: now, kind: .image, preview: "image", contentHash: "image"),
            content: picture)
        // Sealed under a key nobody has any more.
        try Data("damaged".utf8).write(to: blobURL(in: fixture))

        let summary = try await merge(fixture)
        #expect(summary.damagedBlobs == 0)
        #expect(summary.skippedDuplicates == 1)
        let pinned = try await fixture.live.writer.read { db in
            try String.fetchAll(db, sql: "SELECT contentHash FROM clip WHERE isPinned = 1")
        }
        #expect(pinned == ["image"])
        #expect(!isOffered(fixture))
    }

    @Test("A restore keeps a store it can’t open as an archive that never expires")
    func displacedUnopenableStoreNeverExpires() async throws {
        for (key, prefix) in [
            (liveKey, ArchivedStoreRecovery.replacedPrefix),
            (String(repeating: "c3", count: 32), ArchivedStoreRecovery.unreadablePrefix)
        ] {
            let (directory, archive) = try await makeArchive()
            defer { try? FileManager.default.removeItem(at: directory) }
            do {
                let current = try GRDBClipboardStore(directory: directory, passphrase: key)
                _ = try await current.insert(
                    ClipItem(createdAt: now, kind: .text, preview: "live", contentHash: "live"),
                    content: .text("live"))
            }
            try ArchivedStoreRecovery.restore(
                archiveNamed: archive.id, into: directory, keychain: keychain)
            let copies = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter {
                    $0 != archive.id
                        && ($0.hasPrefix(".unreadable-") || $0.hasPrefix(".replaced-by-restore-"))
                }
            #expect(copies.count == 1)
            #expect(copies.first?.hasPrefix(prefix) == true)
        }
    }
}

extension ArchivedStoreMergeSafetyTests {
    @Test("A secret expired by its own expiresAt is dropped and never offered for protection")
    func secretExpiredByExplicitExpiryIsDroppedAndNeverProtectable() async throws {
        let secretID = UUID()
        let created = now.addingTimeInterval(-400)
        let expiredAt = now.addingTimeInterval(-100)
        let fixture = try await makeFixture { archived in
            _ = try await archived.insert(
                ClipItem(
                    id: secretID, createdAt: created, kind: .secret, preview: "masked",
                    contentHash: "expired-secret", isSensitive: true, expiresAt: expiredAt),
                content: .text("masked"))
        }
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let longerPolicy = RetentionPolicy(global: .month, sensitiveLifetime: 600)
        let inspection = try await ArchivedStoreRecovery.inspectMerge(
            archive: fixture.archive, in: fixture.directory, into: fixture.live,
            policy: longerPolicy, now: now, keychain: keychain)
        #expect(inspection.atRiskProtectable == 0)
        #expect(inspection.atRiskByExplicitExpiry == 0)
        #expect(inspection.atRiskBySensitive == 1)

        let summary = try await ArchivedStoreRecovery.merge(
            archive: fixture.archive, in: fixture.directory, into: fixture.live,
            policy: longerPolicy, now: now, keychain: keychain)
        #expect(summary.skippedSensitive == 1)
        #expect(try await fixture.live.item(id: secretID) == nil)
    }

    @Test("A secret on a board outlives its own expiresAt in a merge, as it does in the history")
    func secretOnABoardIgnoresItsOwnExpiry() async throws {
        let secretID = UUID()
        let fixture = try await makeFixture { archived in
            _ = try await archived.insert(
                ClipItem(
                    id: secretID, createdAt: now.addingTimeInterval(-400), kind: .secret,
                    preview: "masked", contentHash: "board-secret", isSensitive: true,
                    expiresAt: now.addingTimeInterval(-100)),
                content: .text("masked"))
            let board = try await archived.createPinboard(name: "Keys")
            try await archived.assign(clipID: secretID, toBoard: board.id)
        }
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let summary = try await merge(fixture)
        #expect(summary.skippedSensitive == 0)
        #expect(try await fixture.live.item(id: secretID) != nil)
    }

    @Test("A live blob file that doesn’t open is replaced with the archive’s copy")
    func deadLiveBlobIsReplaced() async throws {
        let sealed = { (key: String) in
            try SealedEnvelope.seal(image, key: BlobStore.encryptionKeyData(for: key))
        }
        let truncated = try sealed(liveKey).dropLast(4)
        let underLostKey = try sealed(String(repeating: "c3", count: 32))
        for dead in [truncated, underLostKey] {
            let fixture = try await makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            _ = try await fixture.live.insert(
                ClipItem(createdAt: now, kind: .image, preview: "image", contentHash: "image"),
                content: picture)
            try dead.write(
                to: fixture.live.blobsForMaintenance.directory
                    .appendingPathComponent(GanchoArchive.sha256(image)))

            #expect(try await merge(fixture).damagedBlobs == 0)
            #expect(try await imageContents(in: fixture.live) == [picture])
            #expect(!isOffered(fixture))
        }
    }

    @Test("A retry syncs the blob folder before retiring, even with every blob already here")
    func retrySyncsBlobFolder() async throws {
        let fixture = try await makeFixture()
        let blobs = fixture.live.blobsForMaintenance.directory
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: blobs.path)
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        _ = try await fixture.live.insert(
            ClipItem(createdAt: now, kind: .image, preview: "image", contentHash: "image"),
            content: picture)
        // The blob still opens by name, but the folder can’t be opened to sync it.
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: blobs.path)

        await #expect(throws: POSIXError.self) { try await merge(fixture) }
        #expect(isOffered(fixture))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blobs.path)
        #expect(try await merge(fixture).skippedDuplicates == 1)
        #expect(!isOffered(fixture))
    }

    @Test("A verified live blob file is not reopened, and its thumbnail not re-warmed")
    func verifiedLiveBlobIsLeftAlone() async throws {
        let context = try #require(
            CGContext(
                data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let cgImage = try #require(context.makeImage())
        let pngBuffer = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(
                pngBuffer, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, cgImage, nil)
        #expect(CGImageDestinationFinalize(destination))
        let pngData = pngBuffer as Data
        let hash = GanchoArchive.sha256(pngData)

        let fixture = try await makeFixture { archived in
            _ = try await archived.insert(
                ClipItem(createdAt: now, kind: .image, preview: "png", contentHash: "png"),
                content: .binary(data: pngData, typeIdentifier: "public.png"))
        }
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        _ = try await fixture.live.insert(
            ClipItem(createdAt: now, kind: .image, preview: "png", contentHash: "png"),
            content: .binary(data: pngData, typeIdentifier: "public.png"))

        let blobsDir = fixture.live.blobsForMaintenance.directory
        let liveBlob = blobsDir.appendingPathComponent(hash)
        let cachedThumbnail = blobsDir.appendingPathComponent("thumbnails/\(hash).png")
        try #require(FileManager.default.fileExists(atPath: cachedThumbnail.path))
        try FileManager.default.removeItem(at: cachedThumbnail)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o400], ofItemAtPath: liveBlob.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: liveBlob.path)
        }

        let summary = try await merge(fixture)
        #expect(summary.damagedBlobs == 0)
        #expect(summary.insertedClips == 2)
        #expect(summary.skippedDuplicates == 1)
        #expect(!FileManager.default.fileExists(atPath: cachedThumbnail.path))
        #expect(!isOffered(fixture))
    }
}
