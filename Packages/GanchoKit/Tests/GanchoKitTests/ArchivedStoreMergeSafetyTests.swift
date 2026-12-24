import Foundation
import GRDB
import Testing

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
        let blob = fixture.archive.url.appendingPathComponent(
            "blobs/\(GanchoArchive.sha256(image))")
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
}
