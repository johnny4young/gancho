import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Bare JWT lifetime")
struct BareJWTLifetimeTests {
    enum Curation: CaseIterable {
        case unpin, unassign, removeFromAllBoards, syncedMembership, deleteBoard, deleteSyncedBoard,
            remoteBoardDeletion, demoteSnippet
    }

    private func makeStore() throws -> GRDBClipboardStore {
        GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("jwt-\(UUID().uuidString)")))
    }

    private func makeMigratedStore() throws -> GRDBClipboardStore {
        let store = try makeStore()
        try store.migrate()
        return store
    }

    private func clip(sensitive: Bool = false, expiresIn: TimeInterval?) -> ClipItem {
        ClipItem(
            kind: .jwt, preview: "●●●●", contentHash: "jwt", isSensitive: sensitive,
            expiresAt: expiresIn.map { Date.now.addingTimeInterval($0) })
    }

    private func remaining(_ id: UUID, in store: GRDBClipboardStore) async throws -> TimeInterval? {
        try await store.item(id: id)?.expiresAt?.timeIntervalSinceNow
    }

    private func isFresh(_ remaining: TimeInterval?) -> Bool {
        remaining.map { abs($0 - BareJWTLifetime.duration) < 30 } ?? false
    }

    @Test(
        "Letting go of a JWT past its date restarts its lifetime; a flagged one keeps its date",
        arguments: Curation.allCases, [false, true])
    func lettingGo(curation: Curation, sensitive: Bool) async throws {
        let store = try makeMigratedStore()
        let item = clip(sensitive: sensitive, expiresIn: -7_200)
        try await store.insert(item, content: .text("synthetic"))
        let board = try await store.createPinboard(name: "Work").id
        switch curation {
        case .unpin:
            try await store.setPinned(id: item.id, true)
            try await store.setPinned(id: item.id, false)
        case .demoteSnippet:
            try await store.promoteToSnippet(id: item.id)
            try await store.demoteFromSnippet(id: item.id)
        default:
            try await store.assign(clipID: item.id, toBoard: board)
        }
        switch curation {
        case .unpin, .demoteSnippet: break
        case .unassign: try await store.unassign(clipID: item.id, fromBoard: board)
        case .removeFromAllBoards: try await store.removeFromAllBoards(clipID: item.id)
        case .syncedMembership: try await store.setBoardMembership(clipID: item.id, boardIDs: [])
        case .deleteBoard: try await store.deletePinboard(id: board)
        case .deleteSyncedBoard: try await store.deletePinboardForSync(id: board)
        case .remoteBoardDeletion:
            try await store.applyRemoteBoardDeletion(recordID: board.uuidString)
        }

        #expect(isFresh(try await remaining(item.id, in: store)) == !sensitive)
        #expect(try await store.items().map(\.id) == (sensitive ? [] : [item.id]))
        if !sensitive {
            _ = try await RetentionEngine(store: store).runPurge(
                policy: RetentionPolicy(global: .never))
            #expect(try await store.count() == 1)
        }
    }

    @Test("Only the last thing keeping a JWT restarts it, and letting go twice does not")
    func onlyTheLastOneRestarts() async throws {
        let store = try makeMigratedStore()
        let item = clip(expiresIn: 60)
        try await store.insert(item, content: .text("synthetic"))
        try await store.setPinned(id: item.id, false)
        #expect(!isFresh(try await remaining(item.id, in: store)))

        let first = try await store.createPinboard(name: "A").id
        let last = try await store.createPinboard(name: "B").id
        for board in [first, last] { try await store.assign(clipID: item.id, toBoard: board) }
        try await store.unassign(clipID: item.id, fromBoard: first)
        #expect(!isFresh(try await remaining(item.id, in: store)))
        try await store.unassign(clipID: item.id, fromBoard: last)
        #expect(isFresh(try await remaining(item.id, in: store)))
    }

    @Test("Recopying at 29 minutes renews a JWT, not a flagged one", arguments: [false, true])
    func recopyNearTheEnd(sensitive: Bool) async throws {
        let store = try makeMigratedStore()
        try await store.insert(
            clip(sensitive: sensitive, expiresIn: 60), content: .text("synthetic"))
        let stored = try await store.insert(
            clip(sensitive: sensitive, expiresIn: BareJWTLifetime.duration),
            content: .text("synthetic"))
        #expect(isFresh(stored.expiresAt?.timeIntervalSinceNow) == !sensitive)
    }

    @Test("A JWT recopied while pinned survives an unpin past that date")
    func recopiedWhilePinned() async throws {
        let store = try makeMigratedStore()
        let item = clip(expiresIn: nil)
        try await store.insert(item, content: .text("synthetic"))
        try await store.setPinned(id: item.id, true)
        try await store.insert(
            clip(expiresIn: BareJWTLifetime.duration), content: .text("synthetic"))
        try await store.writer.write {
            try $0.execute(
                sql: "UPDATE clip SET expiresAt = ?", arguments: [Date.now.addingTimeInterval(-60)])
        }
        try await store.setPinned(id: item.id, false)
        #expect(isFresh(try await remaining(item.id, in: store)))
    }

    private struct Row {
        let name: String
        var set = "title = ''"
        var expiresIn: TimeInterval?
        var isDated = false
    }

    @Test("v37 dates only a JWT nothing keeps, without extending a shorter date")
    func migrationBackfill() async throws {
        let store = try makeStore()
        try store.migrate(upTo: GanchoDatabaseMigrator.Identifier.restoredMembership.rawValue)
        let rows = [
            Row(name: "loose", isDated: true), Row(name: "long", expiresIn: 86_400, isDated: true),
            Row(name: "short", expiresIn: 60), Row(name: "pinned", set: "isPinned = 1"),
            Row(name: "snippet", set: "isSnippet = 1"), Row(name: "board"),
            Row(name: "sensitive", set: "isSensitive = 1"),
            Row(name: "card", set: "kind = 'creditCard'"), Row(name: "text", set: "kind = 'text'")
        ]
        let now = Date.now
        try await store.writer.write { db in
            for row in rows {
                try db.execute(
                    sql: """
                        INSERT INTO clip (id, createdAt, updatedAt, kind, title, preview, contentHash,
                            isPinned, isSensitive, isArchived, isSnippet, uses, expiresAt)
                        VALUES (?, ?, ?, 'jwt', '', '', ?, 0, 0, 0, 0, 0, ?)
                        """,
                    arguments: [
                        row.name, now, now, row.name,
                        row.expiresIn.map { now.addingTimeInterval($0) }
                    ])
                try db.execute(
                    sql: "UPDATE clip SET \(row.set) WHERE id = ?", arguments: [row.name])
            }
            try db.execute(
                sql: "INSERT INTO clip_board (clipID, boardID) "
                    + "SELECT 'board', id FROM pinboard LIMIT 1")
        }

        try store.migrate()

        for row in rows {
            let expiry = try await store.writer.read {
                try Date.fetchOne(
                    $0, sql: "SELECT expiresAt FROM clip WHERE id = ?", arguments: [row.name])
            }
            let left = expiry?.timeIntervalSince(now)
            if row.isDated {
                #expect(isFresh(left), "\(row.name)")
            } else {
                #expect(left.map { $0.rounded() } == row.expiresIn, "\(row.name)")
            }
        }
    }
}
