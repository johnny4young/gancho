import Foundation
import GRDB
import Testing

@testable import GanchoKit

/// The Privacy Center hides Merge clips for these archives, so a wrong yes would
/// strand what the archive still has.
@Suite("ArchivedStoreRecovery — an archive with nothing left to add")
struct ArchiveNothingToMergeTests {
    private let now = Date()
    private let liveKey = String(repeating: "b2", count: 32)
    private let archiveKey = String(repeating: "a1", count: 32)
    private let lostKey = String(repeating: "c3", count: 32)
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

    /// The same image and text on both sides, then what `prepare` adds to the archive.
    private func makeFixture(
        preparing prepare: (GRDBClipboardStore) async throws -> Void = { _ in }
    ) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-nothing-\(UUID().uuidString)", isDirectory: true)
        let name = ".unreadable-\(Int(now.timeIntervalSince1970))-none"
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let archived = try GRDBClipboardStore(directory: folder, passphrase: archiveKey)
        let live = try GRDBClipboardStore(directory: directory, passphrase: liveKey)
        for store in [archived, live] {
            _ = try await store.insert(
                ClipItem(createdAt: now, kind: .image, preview: "image", contentHash: "image"),
                content: .binary(data: image, typeIdentifier: "public.png"))
            _ = try await store.insert(
                ClipItem(createdAt: now, kind: .text, preview: "text", contentHash: "text"),
                content: .text("text"))
        }
        // Copied again here, so the clips here are the newer ones.
        try await live.writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET updatedAt = ?", arguments: [now.addingTimeInterval(60)])
        }
        try await prepare(archived)
        return Fixture(
            directory: directory, live: live,
            archive: RecoverableStoreArchive(
                id: name, url: folder, archivedAt: now, clipCount: 2, keySource: .synchronizable))
    }

    private func hasAnythingToMerge(
        _ fixture: Fixture, keychain: KeychainPassphraseStore? = nil
    ) async throws -> Bool {
        try await ArchivedStoreRecovery.hasAnythingToMerge(
            archive: fixture.archive, in: fixture.directory, into: fixture.live,
            policy: RetentionPolicy(), now: now, keychain: keychain ?? self.keychain)
    }

    private func merge(_ fixture: Fixture) async throws -> ArchivedStoreRecovery.MergeSummary {
        try await ArchivedStoreRecovery.merge(
            archive: fixture.archive, in: fixture.directory, into: fixture.live,
            policy: RetentionPolicy(), now: now, keychain: keychain)
    }

    private func text(in store: GRDBClipboardStore) async throws -> UUID {
        try #require(
            try await store.items(offset: 0, limit: 10).first { $0.contentHash == "text" }?.id)
    }

    @Test("Everything already here, or kept out by the clips here, leaves nothing to merge")
    func nothingLeft() async throws {
        let same = try await makeFixture()
        let otherTitle = try await makeFixture { archived in
            try await archived.writer.write { db in
                try db.execute(
                    sql: "UPDATE clip SET title = 'Mine' WHERE contentHash = 'text'")
            }
        }
        let expiredSecret = try await makeFixture { archived in
            _ = try await archived.insert(
                ClipItem(
                    createdAt: now.addingTimeInterval(-90 * 86_400), kind: .secret,
                    preview: "masked", contentHash: "secret", isSensitive: true),
                content: .text("masked"))
        }
        for fixture in [same, otherTitle, expiredSecret] {
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let before = try await fixture.live.writer.read { try ClipRow.fetchAll($0) }
            #expect(try await !hasAnythingToMerge(fixture))
            let summary = try await merge(fixture)
            #expect(summary.insertedClips + summary.membershipsAdded == 0)
            #expect(try await fixture.live.writer.read { try ClipRow.fetchAll($0) } == before)
        }
    }

    enum Addition: CaseIterable, Sendable {
        case clip, pin, membership, board, filter, recipe, snippet
    }

    @Test("Anything the merge would add keeps it offered, until it is added")
    func somethingLeft() async throws {
        for addition in Addition.allCases {
            let fixture = try await makeFixture { archived in
                let id = try await text(in: archived)
                switch addition {
                case .clip:
                    _ = try await archived.insert(
                        ClipItem(createdAt: now, kind: .text, preview: "new", contentHash: "new"),
                        content: .text("new"))
                case .pin: try await archived.setPinned(id: id, true)
                case .membership:
                    try await archived.assign(clipID: id, toBoard: Pinboard.favoritesID)
                case .board: try await archived.createPinboard(name: "Work")
                case .filter:
                    try await archived.saveFilter(
                        SmartCollectionRule(name: "Work", textContains: "work"))
                case .recipe:
                    try await archived.saveTextRecipe(
                        TextRecipe(
                            name: "Mine",
                            steps: [TextActionStep(actionID: TextActionCatalog.trimLines)]))
                case .snippet:
                    try await archived.promoteToSnippet(id: id, title: "Greeting")
                    try await archived.writer.write { db in
                        try db.execute(
                            sql: "UPDATE clip SET updatedAt = ?",
                            arguments: [now.addingTimeInterval(120)])
                    }
                }
            }
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            #expect(try await hasAnythingToMerge(fixture), "\(addition)")
            _ = try await merge(fixture)
            // The merge retired it: back under its name, to be asked about again.
            let retired = try #require(
                try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
                    .first { $0.hasPrefix(".merged-archive-") })
            try FileManager.default.moveItem(
                at: fixture.directory.appendingPathComponent(retired), to: fixture.archive.url)
            #expect(try await !hasAnythingToMerge(fixture), "\(addition)")
        }
    }

    private func reseal(_ blobs: URL, under key: String) throws {
        try FileManager.default.removeItem(
            at: blobs.appendingPathComponent(GanchoArchive.sha256(image)))
        try BlobStore(directory: blobs, encryptionKeyData: BlobStore.encryptionKeyData(for: key))
            .write(image)
    }

    @Test("An archive that can’t be read in full is never reported as empty")
    func unreadIsNotEmpty() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let otherKey = KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: liveKey, sync: nil))
        await #expect(throws: ArchivedStoreRecovery.Failure.archiveUnreadable) {
            _ = try await hasAnythingToMerge(fixture, keychain: otherKey)
        }

        // The archive can still give back an image that no longer opens here.
        let blobs = fixture.directory.appendingPathComponent("blobs", isDirectory: true)
        try reseal(blobs, under: lostKey)
        #expect(try await hasAnythingToMerge(fixture))
        try reseal(blobs, under: liveKey)
        #expect(try await !hasAnythingToMerge(fixture))

        // An image only the archive has, under a key that is gone.
        try reseal(fixture.archive.url.appendingPathComponent("blobs"), under: lostKey)
        try await fixture.live.writer.write { db in
            try db.execute(sql: "DELETE FROM clip WHERE kind = 'image'")
        }
        #expect(try await hasAnythingToMerge(fixture))
    }
}
