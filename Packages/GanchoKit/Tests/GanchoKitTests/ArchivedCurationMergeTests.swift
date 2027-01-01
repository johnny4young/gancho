import Foundation
import GRDB
import Testing

@testable import GanchoKit

/// The archive expires after a merge, so a pin or board it had must be here by
/// then, or the archive must stay.
@Suite("ArchivedStoreRecovery — a merge never costs a clip its pin or its boards")
struct ArchivedCurationMergeTests {
    private let now = Date()
    private let liveKey = String(repeating: "b2", count: 32)
    private let archiveKey = String(repeating: "a1", count: 32)

    private var keychain: KeychainPassphraseStore {
        KeychainPassphraseStore(
            operations: RecoveryMemoryKeychain(local: liveKey, sync: archiveKey))
    }

    private struct Fixture {
        let directory: URL
        let live: GRDBClipboardStore
        let archive: RecoverableStoreArchive

        var isRetired: Bool { !FileManager.default.fileExists(atPath: archive.url.path) }
    }

    /// One text, last changed `seconds` from now and older than a month.
    private func clip(
        id: UUID = UUID(), changed seconds: Double, isPinned: Bool = false
    )
        -> ClipItem
    {
        ClipItem(
            id: id, createdAt: now.addingTimeInterval(-300 * 86_400),
            updatedAt: now.addingTimeInterval(seconds), kind: .text, preview: "address",
            contentHash: "address", sourceDeviceName: "Mac", isPinned: isPinned)
    }

    /// Inserts the clip as an uploaded one, in `boards`, without changing its date.
    private func seed(
        _ item: ClipItem, text: String = "address", boards: [String], in store: GRDBClipboardStore
    ) async throws {
        _ = try await store.insert(item, content: .text(text))
        var ids = boards.contains("Favorites") ? [Pinboard.favoritesID] : []
        for name in boards where name != "Favorites" {
            ids.append(try await store.createPinboard(name: name).id)
        }
        let boardIDs = ids
        try await store.writer.write { db in
            for id in boardIDs {
                try db.execute(
                    sql: "INSERT INTO clip_board (clipID, boardID) VALUES (?, ?)",
                    arguments: [item.id.uuidString, id.uuidString])
            }
            try db.execute(
                sql: "UPDATE clip SET needsUpload = 0, syncSystemFields = ?", arguments: [Data([1])]
            )
        }
    }

    private func makeFixture(
        archived: ClipItem, archivedBoards: [String] = [], archivedText: String = "address",
        live: ClipItem, liveBoards: [String] = [], emptyBoards: [String] = []
    ) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gancho-curation-\(UUID().uuidString)", isDirectory: true)
        let folder = directory.appendingPathComponent(
            ".unreadable-\(Int(now.timeIntervalSince1970))-pins", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await seed(
            archived, text: archivedText, boards: archivedBoards,
            in: GRDBClipboardStore(directory: folder, passphrase: archiveKey))
        let store = try GRDBClipboardStore(directory: directory, passphrase: liveKey)
        try await seed(live, boards: liveBoards, in: store)
        for name in emptyBoards { try await store.createPinboard(name: name) }
        return Fixture(
            directory: directory, live: store,
            archive: try #require(
                ArchivedStoreRecovery.discover(in: directory, keychain: keychain).first))
    }

    private func merge(_ fixture: Fixture) async throws -> ArchivedStoreRecovery.MergeSummary {
        try await ArchivedStoreRecovery.merge(
            archive: fixture.archive, in: fixture.directory, into: fixture.live,
            policy: RetentionPolicy(global: .month), now: now, keychain: keychain)
    }

    private func boards(of id: UUID, in store: GRDBClipboardStore) async throws -> Set<String> {
        let ids = try await store.boardIDs(forClip: id)
        return Set(
            try await store.pinboards().filter { ids.contains($0.id) }
                .map { $0.isSystem ? "Favorites" : $0.name })
    }

    @Test("A clip copied again here gains the archived pin and boards, and keeps its own")
    func copiedAgainGainsCuration() async throws {
        let live = clip(changed: 60)
        let fixture = try await makeFixture(
            archived: clip(changed: 0, isPinned: true), archivedBoards: ["Work", "Favorites"],
            live: live, liveBoards: ["Mine"], emptyBoards: ["Work"])
        defer { try? FileManager.default.removeItem(at: fixture.directory) }

        let summary = try await merge(fixture)
        let merged = try #require(try await fixture.live.item(id: live.id))
        #expect(merged.isPinned)
        #expect(try await boards(of: live.id, in: fixture.live) == ["Mine", "Work", "Favorites"])
        #expect(summary.boardsCreated == 0 && summary.membershipsAdded == 2)
        #expect(summary.clipsLeft == 0)
        #expect(fixture.isRetired)
        #expect(merged.updatedAt > live.updatedAt)
        #expect(try await fixture.live.pendingUploadIDs() == [live.id])
    }

    @Test("The merged pin and boards survive a newer iCloud copy of the clip here")
    func mergedCurationSurvivesNewerCopy() async throws {
        let live = clip(changed: 60)
        let fixture = try await makeFixture(
            archived: clip(changed: 0, isPinned: true), archivedBoards: ["Work"],
            live: live, emptyBoards: ["Work"])
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        // Protected by what it gains, so the merge has nothing to ask about.
        let inspection = try await ArchivedStoreRecovery.inspectMerge(
            archive: fixture.archive, in: fixture.directory, into: fixture.live,
            policy: RetentionPolicy(global: .month), now: now, keychain: keychain)
        #expect(inspection.atRiskProtectable == 0)
        _ = try await merge(fixture)

        _ = try await fixture.live.applyRemoteChanges(
            clips: [
                RemoteClipChange(
                    item: clip(id: live.id, changed: 600), content: .text("address"),
                    systemFields: Data([2]), boardIDs: [])
            ],
            boards: [], clipDeletions: [], boardDeletions: [])
        #expect(try await fixture.live.item(id: live.id)?.isPinned == true)
        #expect(try await boards(of: live.id, in: fixture.live) == ["Work"])
        #expect(try await fixture.live.pendingUploadIDs() == [live.id])
    }

    @Test("Only what the merge added survives: a board removed on another device stays off")
    func otherBoardsFollowTheNewerCopy() async throws {
        for archivedBoards in [[], ["Work"]] {
            let live = clip(changed: 60)
            let fixture = try await makeFixture(
                archived: clip(changed: 0, isPinned: true), archivedBoards: archivedBoards,
                live: live, liveBoards: ["Mine"], emptyBoards: ["Work"])
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            _ = try await merge(fixture)
            #expect(
                try await boards(of: live.id, in: fixture.live) == Set(["Mine"] + archivedBoards))

            // Two pulls: the board has to outlive every copy that arrives before the upload.
            for changed in [600.0, 700] {
                _ = try await fixture.live.applyRemoteChanges(
                    clips: [
                        RemoteClipChange(
                            item: clip(id: live.id, changed: changed), content: .text("address"),
                            systemFields: Data([2]), boardIDs: [])
                    ],
                    boards: [], clipDeletions: [], boardDeletions: [])
                #expect(
                    try await boards(of: live.id, in: fixture.live) == Set(archivedBoards))
                #expect(try await fixture.live.item(id: live.id)?.isPinned == true)
            }
        }
    }

    @Test("A board from an earlier, uploaded merge is not protected by the next one")
    func uploadedBoardIsNoLongerProtected() async throws {
        let live = clip(changed: 60)
        let fixture = try await makeFixture(
            archived: clip(changed: 0, isPinned: true), archivedBoards: ["Work"],
            live: live, emptyBoards: ["Work"])
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        _ = try await merge(fixture)
        let uploaded = try #require(try await fixture.live.item(id: live.id)?.updatedAt)
        try await fixture.live.markUploaded(
            id: live.id, systemFields: Data([2]), uploadedAt: uploaded)
        try await fixture.live.writer.write { db in
            try db.execute(sql: "UPDATE clip SET isPinned = 0")
        }
        let retired = try #require(
            try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
                .first { $0.hasPrefix(".merged-archive-") })
        try FileManager.default.moveItem(
            at: fixture.directory.appendingPathComponent(retired), to: fixture.archive.url)
        _ = try await merge(fixture)

        _ = try await fixture.live.applyRemoteChanges(
            clips: [
                RemoteClipChange(
                    item: clip(id: live.id, changed: 600), content: .text("address"),
                    systemFields: Data([3]), boardIDs: [])
            ],
            boards: [], clipDeletions: [], boardDeletions: [])
        #expect(try await boards(of: live.id, in: fixture.live).isEmpty)
        #expect(try await fixture.live.item(id: live.id)?.isPinned == true)
    }

    @Test("A pin or board on an edited text never lands on the original", arguments: [-60.0, 60])
    func editedTextKeepsItsCuration(liveChanged: Double) async throws {
        let live = clip(changed: liveChanged)
        let archived = clip(changed: 0, isPinned: true)
        let fixture = try await makeFixture(
            archived: archived, archivedBoards: ["Work", "Only there"],
            archivedText: "my edited text", live: live, emptyBoards: ["Work"])
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let summary = try await merge(fixture)
        #expect(try await fixture.live.item(id: live.id)?.isPinned == false)
        #expect(try await boards(of: live.id, in: fixture.live).isEmpty)
        #expect(summary.clipsLeft == 1)
        #expect(!fixture.isRetired)
    }

    @Test("A merge that adds nothing says so, and still retires an archive that is all here")
    func nothingNew() async throws {
        for (title, isRetired) in [("", true), ("Mine", false)] {
            var archived = clip(changed: 0)
            archived.title = title
            let fixture = try await makeFixture(archived: archived, live: clip(changed: 60))
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let summary = try await merge(fixture)
            #expect(!summary.addedAnything)
            #expect(summary.clipsLeft == (isRetired ? 0 : 1))
            #expect(fixture.isRetired == isRetired)
        }
        let fixture = try await makeFixture(
            archived: clip(changed: 0, isPinned: true), live: clip(changed: 60))
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        #expect(try await merge(fixture).addedAnything)
    }

    private struct MergeCase {
        let archived: ClipItem
        var boards: [String] = []
        var emptyBoards: [String] = []
        let expected: ArchivedStoreRecovery.MergeOutcome
    }

    @Test("The message after a merge matches what the merge did", arguments: [false, true])
    func outcomeMatchesTheMerge(leavesSomething: Bool) async throws {
        let same = clip(changed: 0)
        var other = clip(changed: 0)
        other.contentHash = "other"
        let cases: [MergeCase] = [
            MergeCase(archived: same, expected: .nothingNew),
            MergeCase(archived: clip(changed: 0, isPinned: true), expected: .updatedHistory),
            MergeCase(
                archived: same, boards: ["Work"], emptyBoards: ["Work"], expected: .updatedHistory),
            MergeCase(archived: other, expected: .addedClips(1)),
            MergeCase(
                archived: other, boards: ["Work"],
                expected: leavesSomething
                    ? .addedClips(1) : .addedClipsAndBoards(clips: 1, boards: 1)),
            MergeCase(
                archived: same, boards: ["Work"],
                expected: leavesSomething
                    ? .updatedHistory : .addedClipsAndBoards(clips: 0, boards: 1))
        ]
        for testCase in cases {
            var archived = testCase.archived
            var live = clip(changed: 60)
            if leavesSomething { live.title = "Mine" }
            if leavesSomething, archived.contentHash == live.contentHash {
                archived.title = "Theirs"
            }
            let fixture = try await makeFixture(
                archived: archived, archivedBoards: testCase.boards, live: live,
                emptyBoards: testCase.emptyBoards)
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            if leavesSomething, archived.contentHash != live.contentHash {
                // A second archived clip whose title differs from the one here.
                var left = clip(changed: 0)
                left.title = "Theirs"
                try await insert(left, content: .text("address"), intoArchiveOf: fixture)
            }
            let summary = try await merge(fixture)
            #expect(summary.outcome == testCase.expected)
            #expect(summary.isComplete == !leavesSomething)
            #expect(fixture.isRetired == !leavesSomething)
        }
    }

    @Test("Bringing back a missing image file counts as an update", arguments: [false, true])
    func repairedImageIsAnUpdate(isDamaged: Bool) async throws {
        let fixture = try await makeFixture(archived: clip(changed: 0), live: clip(changed: 60))
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let picture = ClipContent.binary(
            data: Data([0x89, 0x50, 0x42]), typeIdentifier: "public.png")
        let image = ClipItem(
            createdAt: now, updatedAt: now, kind: .image, preview: "image", contentHash: "image",
            sourceDeviceName: "Mac")
        try await insert(image, content: picture, intoArchiveOf: fixture)
        _ = try await fixture.live.insert(image, content: picture)
        let hash = GanchoArchive.sha256(Data([0x89, 0x50, 0x42]))
        let file = fixture.live.blobsForMaintenance.directory.appendingPathComponent(hash)
        try FileManager.default.removeItem(at: file)
        if isDamaged { try Data([1]).write(to: file) }

        let summary = try await merge(fixture)
        #expect(try await fixture.live.content(for: image.id) == picture)
        #expect(summary.outcome == .updatedHistory)
        #expect(summary.isComplete)
        #expect(fixture.isRetired)
    }

    private func insert(
        _ item: ClipItem, content: ClipContent, intoArchiveOf fixture: Fixture
    ) async throws {
        let store = try GRDBClipboardStore(directory: fixture.archive.url, passphrase: archiveKey)
        _ = try await store.insert(item, content: content)
    }

    @Test("A pin or board here is never taken away by an archive without it")
    func mergeNeverRemovesCuration() async throws {
        for changed in [-60.0, 60] {
            let live = clip(changed: changed, isPinned: true)
            let fixture = try await makeFixture(
                archived: clip(changed: 0), live: live, liveBoards: ["Mine"])
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            #expect(try await merge(fixture).clipsLeft == 0)
            #expect(try await fixture.live.item(id: live.id)?.isPinned == true)
            #expect(try await boards(of: live.id, in: fixture.live) == ["Mine"])
            #expect(try await fixture.live.pendingUploadIDs().isEmpty)
            #expect(fixture.isRetired)
        }
    }

    @Test("A pin or board taken off that same clip later stays off, and the archive stays")
    func laterRemovalIsRespected() async throws {
        let id = UUID()
        let removals: [(Bool, [String])] = [(true, []), (false, ["Work"]), (true, ["Work"])]
        for (isPinned, boardNames) in removals {
            let fixture = try await makeFixture(
                archived: clip(id: id, changed: 0, isPinned: isPinned),
                archivedBoards: boardNames,
                live: clip(id: id, changed: 60), emptyBoards: ["Work"])
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let summary = try await merge(fixture)
            #expect(try await fixture.live.item(id: id)?.isPinned == false)
            #expect(try await boards(of: id, in: fixture.live).isEmpty)
            #expect(summary.clipsLeft == 1)
            #expect(!fixture.isRetired)
        }
    }
}
