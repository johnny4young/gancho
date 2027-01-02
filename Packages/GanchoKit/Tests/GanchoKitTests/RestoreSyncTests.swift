import Foundation
import GRDB
import Testing

@testable import GanchoKit

/// What a restored clip keeps, and what it takes, when its iCloud copy arrives.
@Suite("Restored clips meeting their iCloud copy")
struct RestoreSyncTests {
    private let now = Date(timeIntervalSince1970: 1_750_000_000)
    private let policy = RetentionPolicy(global: .year)

    private func makeStore() throws -> GRDBClipboardStore {
        try GRDBClipboardStore(directory: makeDirectory())
    }

    private func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-sync-\(UUID().uuidString)")
    }

    /// Clips 400, 401, 402… days old, newest first, all in the board "Work".
    private func makeBackup(
        clips count: Int, inBoard: Bool = true
    ) async throws -> (url: URL, clipIDs: [UUID], work: UUID) {
        let source = try makeStore()
        let work = try await source.createPinboard(name: "Work")
        var ids: [UUID] = []
        for index in 0..<count {
            let date = now.addingTimeInterval(-Double(400 + index) * 86_400)
            let item = ClipItem(
                createdAt: date, updatedAt: date, kind: .text, title: "January",
                preview: "january \(index)", contentHash: "hash-\(index)")
            _ = try await source.insert(item, content: .text("january \(index)"))
            ids.append(item.id)
        }
        let members = inBoard ? ids : []
        try await source.writer.write { db in
            for id in members {
                try db.execute(
                    sql: "INSERT INTO clip_board (clipID, boardID) VALUES (?, ?)",
                    arguments: [id.uuidString, work.id.uuidString])
            }
        }
        let url = makeDirectory()
        try await GanchoArchive.export(from: source, to: url)
        return (url, ids, work.id)
    }

    private func pull(
        _ id: UUID, updatedAt: Date, text: String = "march", isPinned: Bool = false,
        boardIDs: Set<UUID> = [], into store: GRDBClipboardStore
    ) async throws {
        let item = ClipItem(
            id: id, createdAt: now.addingTimeInterval(-400 * 86_400), updatedAt: updatedAt,
            kind: .text, title: "March", preview: text, contentHash: "hash-\(text)",
            isPinned: isPinned)
        _ = try await store.applyRemoteChanges(
            clips: [
                RemoteClipChange(
                    item: item, content: .text(text), systemFields: Data([1]), boardIDs: boardIDs)
            ],
            boards: [], clipDeletions: [], boardDeletions: [])
    }

    private func row(_ id: UUID, in store: GRDBClipboardStore) async throws -> ClipRow {
        try #require(
            try await store.writer.read { db in
                try ClipRow.filter(key: id.uuidString).fetchOne(db)
            })
    }

    @Test("A newer iCloud copy brings its text and title, and the restored board stays")
    func newerCopyKeepsItsContent() async throws {
        let backup = try await makeBackup(clips: 1)
        let id = backup.clipIDs[0]
        let store = try makeStore()
        try await GanchoArchive.restore(from: backup.url, into: store)
        let march = now.addingTimeInterval(-300 * 86_400)
        let phoneBoard = UUID()
        // The second pull covers a record that arrives again before the upload.
        for _ in 0..<2 {
            try await pull(id, updatedAt: march, boardIDs: [phoneBoard], into: store)
        }

        let clip = try await row(id, in: store)
        #expect(clip.contentText == "march")
        #expect(clip.title == "March")
        #expect(!clip.isPinned)
        #expect(clip.updatedAt == march)
        #expect(try await store.boardIDs(forClip: id) == [backup.work, phoneBoard])
        #expect(try await store.pendingUploadIDs() == [id])

        try await store.markUploaded(id: id, systemFields: Data([2]), uploadedAt: march)
        #expect(try await store.pendingUploadIDs().isEmpty)
    }

    @Test(
        "The protection chosen on restore survives a newer iCloud copy, even after an account reset",
        arguments: [GanchoArchive.RestoreProtection.putAtRiskInBoard(name: "Restored"), .pinAtRisk],
        [false, true])
    func protectionSurvivesNewerCopy(
        _ protection: GanchoArchive.RestoreProtection, resets: Bool
    ) async throws {
        let backup = try await makeBackup(clips: 1, inBoard: false)
        let id = backup.clipIDs[0]
        let store = try makeStore()
        try await GanchoArchive.restore(
            from: backup.url, into: store, protection: protection, policy: policy, now: now)
        if resets { try await store.forgetAllSyncFields() }
        try await pull(id, updatedAt: now.addingTimeInterval(-380 * 86_400), into: store)

        #expect(try await row(id, in: store).contentText == "march")
        let purge = try await RetentionEngine(store: store).runPurge(policy: policy, now: now)
        #expect(purge.totalRowsPurged == 0)
        #expect(try await store.pendingUploadIDs() == [id])
    }

    enum Edit: CaseIterable, Sendable {
        case title, generatedTitle, contentBoundTitle, text, snippet, anotherBoard
    }

    @Test("An edit after the restore keeps its protection", arguments: Edit.allCases)
    func editKeepsProtection(_ edit: Edit) async throws {
        let backup = try await makeBackup(clips: 1)
        let id = backup.clipIDs[0]
        let store = try makeStore()
        try await GanchoArchive.restore(from: backup.url, into: store)
        // As "Pin them" leaves it; the board keeps this clip out of that choice.
        try await store.writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET isPinned = 1, title = ?, isSnippet = ?, needsUpload = ?",
                arguments: [
                    edit == .generatedTitle || edit == .contentBoundTitle ? "" : "January",
                    edit == .snippet, UploadMark.restoredPin
                ])
        }
        switch edit {
        case .title: try await store.updateTitle(id: id, title: "Renamed")
        case .generatedTitle: _ = try await store.updateTitleIfEmpty(id: id, title: "Renamed")
        case .contentBoundTitle:
            #expect(
                try await store.updateTitleIfEmptyAndCurrent(
                    id: id, title: "Renamed", expectedText: "january 0"))
        case .text: try await store.updateClipText(id: id, text: "edited")
        case .snippet: try await store.updateSnippet(id: id, title: "Renamed", text: "edited")
        case .anotherBoard:
            let other = try await store.createPinboard(name: "Other")
            try await store.assign(clipID: id, toBoard: other.id)
        }

        try await pull(id, updatedAt: Date().addingTimeInterval(60), into: store)
        #expect(try await row(id, in: store).contentText == "march")
        #expect(try await row(id, in: store).isPinned)
        #expect(try await store.boardIDs(forClip: id).contains(backup.work))
    }

    @Test("Unpinning after the restore lets a newer iCloud copy decide")
    func unpinningDropsTheProtection() async throws {
        let backup = try await makeBackup(clips: 1, inBoard: false)
        let id = backup.clipIDs[0]
        let store = try makeStore()
        try await GanchoArchive.restore(
            from: backup.url, into: store, protection: .pinAtRisk, policy: policy, now: now)
        try await store.setPinned(id: id, false)
        try await pull(id, updatedAt: Date().addingTimeInterval(60), into: store)
        #expect(try await !row(id, in: store).isPinned)
    }

    @Test("Once uploaded, a later change on another device wins, also after an account reset")
    func laterChangeWinsOnceUploaded() async throws {
        let backup = try await makeBackup(clips: 1)
        let id = backup.clipIDs[0]
        let store = try makeStore()
        try await GanchoArchive.restore(from: backup.url, into: store)
        let uploaded = try await row(id, in: store).updatedAt
        try await store.markUploaded(id: id, systemFields: Data([1]), uploadedAt: uploaded)
        try await store.forgetAllSyncFields()

        try await pull(id, updatedAt: now, into: store)
        #expect(try await store.boardIDs(forClip: id).isEmpty)
    }

    @Test("Nothing uploads when iCloud already has the restored boards and pin")
    func matchingCopyNeedsNoUpload() async throws {
        let backup = try await makeBackup(clips: 1)
        let id = backup.clipIDs[0]
        let store = try makeStore()
        try await GanchoArchive.restore(
            from: backup.url, into: store, protection: .pinAtRisk, policy: policy, now: now)
        let march = now.addingTimeInterval(-300 * 86_400)
        try await pull(
            id, updatedAt: march, isPinned: true, boardIDs: [backup.work], into: store)
        #expect(try await store.pendingUploadIDs().isEmpty)
    }

    @Test("A restored board keeps the order of its clips", arguments: [false, true])
    func boardKeepsItsOrder(clipsAlreadyHere: Bool) async throws {
        let backup = try await makeBackup(clips: 6)
        let store = try makeStore()
        if clipsAlreadyHere {
            try await GanchoArchive.restore(from: backup.url, into: store)
            try await store.writer.write { db in
                try db.execute(sql: "DELETE FROM pinboard WHERE isSystem = 0")
                try db.execute(sql: "DELETE FROM clip_board")
            }
        }
        try await GanchoArchive.restore(from: backup.url, into: store)
        let items = try await store.items(inBoard: backup.work, limit: 10)
        #expect(items.map(\.id) == backup.clipIDs)
    }

    @Test("A clip already here counts as changed, so an upload in flight cannot settle it")
    func existingClipIsANewRevision() async throws {
        let backup = try await makeBackup(clips: 1)
        let id = backup.clipIDs[0]
        let store = try makeStore()
        try await GanchoArchive.restore(from: backup.url, into: store)
        try await store.writer.write { db in
            try db.execute(sql: "DELETE FROM pinboard WHERE isSystem = 0")
            try db.execute(sql: "DELETE FROM clip_board")
            try db.execute(sql: "UPDATE clip SET needsUpload = 0, syncSystemFields = x'01'")
        }
        let inFlight = try await row(id, in: store).updatedAt
        try await GanchoArchive.restore(from: backup.url, into: store)
        try await store.markUploaded(id: id, systemFields: Data([2]), uploadedAt: inFlight)
        #expect(try await store.pendingUploadIDs() == [id])
    }

    enum CurationChange: CaseIterable {
        case unpin, leaveAnotherBoard, deleteAnotherBoard
    }

    @Test(
        "Unpinning, or leaving another board, keeps the restored board",
        arguments: CurationChange.allCases)
    func otherCurationKeepsRestoredBoard(_ change: CurationChange) async throws {
        let backup = try await makeBackup(clips: 1)
        let id = backup.clipIDs[0]
        let store = try makeStore()
        try await GanchoArchive.restore(from: backup.url, into: store)
        let other = try await store.createPinboard(name: "Other")
        try await store.assign(clipID: id, toBoard: other.id)
        switch change {
        case .unpin: try await store.setPinned(id: id, false)
        case .leaveAnotherBoard: try await store.unassign(clipID: id, fromBoard: other.id)
        case .deleteAnotherBoard: try await store.deletePinboardForSync(id: other.id)
        }

        try await pull(id, updatedAt: Date().addingTimeInterval(60), into: store)
        #expect(try await store.boardIDs(forClip: id).contains(backup.work))
        #expect(try await store.pendingUploadIDs() == [id])
    }

    enum RestoredBoardChange: CaseIterable {
        case leave, leaveAll, delete
    }

    @Test(
        "Giving up the restored board drops its protection, not the restored pin's",
        arguments: RestoredBoardChange.allCases, [UploadMark.restoredBoards, UploadMark.restoredPin]
    )
    func givingUpRestoredBoardKeepsOnlyThePin(
        _ change: RestoredBoardChange, mark: Int
    ) async throws {
        let backup = try await makeBackup(clips: 1)
        let id = backup.clipIDs[0]
        let store = try makeStore()
        try await GanchoArchive.restore(from: backup.url, into: store)
        try await store.writer.write { db in
            try db.execute(sql: "UPDATE clip SET needsUpload = ?", arguments: [mark])
        }
        switch change {
        case .leave: try await store.unassign(clipID: id, fromBoard: backup.work)
        case .leaveAll: try await store.removeFromAllBoards(clipID: id)
        case .delete: try await store.deletePinboardForSync(id: backup.work)
        }
        let queued = try await store.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT needsUpload FROM clip")
        }
        #expect(queued == (mark == UploadMark.restoredPin ? mark : UploadMark.pending))
    }
}
