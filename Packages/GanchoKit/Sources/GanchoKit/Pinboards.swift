import Foundation
import GRDB

/// A user-made collection ("board") for grouping clips. A distinct axis from
/// the type filters and from the Library: a clip can belong to many boards
/// (the `clip_board` junction), and membership syncs with the clip record so the
/// same board set follows that clip across devices. Board members survive
/// history retention.
public struct Pinboard: Identifiable, Sendable, Equatable, Codable {
    public var id: UUID
    public var name: String
    /// Neutral SF Symbol shown in the board rail (the active board takes the
    /// system accent, not the glyph).
    public var sfSymbol: String
    public var sortIndex: Int
    public var createdAt: Date
    /// Built-in boards (Favorites) can't be renamed or deleted and always sort
    /// first; user boards are fully editable.
    public var isSystem: Bool
    /// Optional visual identity (v17). `colorHex` is a fixed-palette token; both
    /// sync with the board's record so a board looks the same on every device.
    public var colorHex: String?
    public var emoji: String?

    public init(
        id: UUID = UUID(), name: String, sfSymbol: String = "square.stack",
        sortIndex: Int = 0, createdAt: Date = .now, isSystem: Bool = false,
        colorHex: String? = nil, emoji: String? = nil
    ) {
        self.id = id
        self.name = name
        self.sfSymbol = sfSymbol
        self.sortIndex = sortIndex
        self.createdAt = createdAt
        self.isSystem = isSystem
        self.colorHex = colorHex
        self.emoji = emoji
    }

    /// The always-present, non-deletable Favorites board (seeded by migration).
    /// Display its name via a localized label keyed on `isSystem`, not this raw
    /// value, so it reads "Favoritos" in Spanish.
    public static let favoritesID = UUID(uuidString: "FA000000-0000-4000-A000-000000000001")!
}

/// Free-tier ceilings (PasteBar pattern — the cleanest conversion gate on
/// the market). Pure functions: the command layer consults them with the
/// user's tier; platform shells own the paywall and enforcement presentation.
public enum PinLimits {
    public static let freeMaxPins = 15
    public static let freeMaxPinboards = 3

    public static func canPin(currentPinCount: Int, isPro: Bool) -> Bool {
        isPro || currentPinCount < freeMaxPins
    }

    public static func canCreatePinboard(currentBoardCount: Int, isPro: Bool) -> Bool {
        isPro || currentBoardCount < freeMaxPinboards
    }
}

extension GRDBClipboardStore {
    // MARK: - Pins

    /// Pin state syncs (it rides the clip record), so a toggle re-flags the
    /// clip for upload; the `updatedAt` bump makes the change win last-writer-
    /// wins against a stale remote copy on the other devices.
    public func setPinned(id: UUID, _ pinned: Bool) async throws {
        try await writer.write { db in
            let queued =
                pinned ? UploadMark.queued : UploadMark.queuedKeepingRest(keepsPin: false)
            let now = Date()
            try BareJWTLifetime.restartingWhenLetGo(
                where: "id = ?", arguments: [id.uuidString], now: now, in: db
            ) {
                try db.execute(
                    sql: "UPDATE clip SET isPinned = ?, updatedAt = ?, needsUpload = \(queued) "
                        + "WHERE id = ?",
                    arguments: [pinned, now, id.uuidString])
            }
        }
    }

    public func pinnedCount() async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clip WHERE isPinned = 1") ?? 0
        }
    }

    // MARK: - Pinboards

    public func pinboards() async throws -> [Pinboard] {
        try await writer.read { db in
            try PinboardRow.order(
                Column("isSystem").desc, Column("sortIndex").asc, Column("createdAt").asc
            )
            .fetchAll(db).map(\.board)
        }
    }

    @discardableResult
    public func createPinboard(
        name: String, sfSymbol: String = "square.stack"
    ) async throws
        -> Pinboard
    {
        let board = Pinboard(name: name, sfSymbol: sfSymbol)
        try await writer.write { db in
            let nextIndex =
                (try Int.fetchOne(db, sql: "SELECT MAX(sortIndex) FROM pinboard") ?? -1) + 1
            var row = PinboardRow(board: board)
            row.sortIndex = nextIndex
            try row.insert(db)
        }
        return board
    }

    /// System boards (Favorites) are immutable — the `isSystem = 0` guard makes
    /// rename a no-op on them even if the UI ever offered it.
    public func renameBoard(id: UUID, name: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE pinboard SET name = ?, needsUpload = 1 WHERE id = ? AND isSystem = 0",
                arguments: [name, id.uuidString])
        }
    }

    /// Updates the optional color/emoji pair as one identity mutation so every
    /// caller gets the same dirty-flag behavior. System boards stay immutable.
    public func updateBoardIdentity(
        id: UUID, colorHex: String?, emoji: String?
    ) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE pinboard SET colorHex = ?, emoji = ?, needsUpload = 1
                    WHERE id = ? AND isSystem = 0
                    """,
                arguments: [colorHex, emoji, id.uuidString])
        }
    }

    /// Deleting a board never deletes its clips — the `clip_board` rows cascade
    /// away and the clips return to plain history. System boards can't be
    /// deleted (the `isSystem = 0` guard). A board that ever reached iCloud
    /// takes the tombstoning path even with sync off.
    public func deletePinboard(id: UUID) async throws {
        try await writer.write { db in
            let wasSynced =
                try Bool.fetchOne(
                    db,
                    sql: "SELECT syncSystemFields IS NOT NULL FROM pinboard WHERE id = ?",
                    arguments: [id.uuidString]) ?? false
            if wasSynced { return try deletePinboardForSync(id: id, now: .now, in: db) }
            try Self.lettingGoOfBoard(id.uuidString, now: .now, in: db) {
                try db.execute(
                    sql: "DELETE FROM pinboard WHERE id = ? AND isSystem = 0",
                    arguments: [id.uuidString])
            }
        }
    }

    /// Add a clip to a board (idempotent). Orthogonal to pinning: board
    /// membership does not touch `isPinned`. Membership rides the clip's sync
    /// record, so the change marks the clip for re-upload — the next sync cycle
    /// carries its fresh board set to the other devices. The `updatedAt` bump
    /// matters: without it, a fetched pre-change copy of the record (equal
    /// timestamp — remote wins ties) would silently revert the membership.
    public func assign(clipID: UUID, toBoard boardID: UUID) async throws {
        try await setBoardMembership(clipIDs: [clipID], boardID: boardID, member: true)
    }

    public func unassign(clipID: UUID, fromBoard boardID: UUID) async throws {
        try await setBoardMembership(clipIDs: [clipID], boardID: boardID, member: false)
    }

    /// Applies one membership choice to a batch atomically. `writer.write`
    /// wraps the loop in a transaction, so a constraint or I/O failure cannot
    /// leave only a prefix assigned while the UI reports a batch failure.
    public func setBoardMembership(
        clipIDs: [UUID], boardID: UUID, member: Bool
    ) async throws {
        var seen = Set<UUID>()
        let uniqueIDs = clipIDs.filter { seen.insert($0).inserted }
        guard !uniqueIDs.isEmpty else { return }
        let now = Date()
        try await writer.write { db in
            let queued =
                member ? UploadMark.queued : UploadMark.queuedKeepingRest(keepsPin: true)
            for clipID in uniqueIDs {
                if member {
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO clip_board (clipID, boardID) VALUES (?, ?)",
                        arguments: [clipID.uuidString, boardID.uuidString])
                } else {
                    try BareJWTLifetime.restartingWhenLetGo(
                        where: "id = ?", arguments: [clipID.uuidString], now: now, in: db
                    ) {
                        try db.execute(
                            sql: "DELETE FROM clip_board WHERE clipID = ? AND boardID = ?",
                            arguments: [clipID.uuidString, boardID.uuidString])
                    }
                }
                try db.execute(
                    sql: "UPDATE clip SET needsUpload = \(queued), updatedAt = ? WHERE id = ?",
                    arguments: [now, clipID.uuidString])
            }
        }
    }

    public func removeFromAllBoards(clipID: UUID) async throws {
        try await writer.write { db in
            try BareJWTLifetime.restartingWhenLetGo(
                where: "id = ?", arguments: [clipID.uuidString], now: .now, in: db
            ) {
                try db.execute(
                    sql: "DELETE FROM clip_board WHERE clipID = ?", arguments: [clipID.uuidString])
            }
            try db.execute(
                sql: "UPDATE clip SET needsUpload = "
                    + UploadMark.queuedKeepingRest(keepsPin: true) + ", updatedAt = ? WHERE id = ?",
                arguments: [Date(), clipID.uuidString])
        }
    }

    /// The boards a clip belongs to — drives the context menu's checkmarks.
    public func boardIDs(forClip clipID: UUID) async throws -> Set<UUID> {
        try await writer.read { db in try Self.boardIDs(forClip: clipID, in: db) }
    }

    /// Board membership inside a caller's existing database access, so a
    /// policy check can read it from the same snapshot as the clip row.
    static func boardIDs(forClip clipID: UUID, in db: Database) throws -> Set<UUID> {
        let ids = try String.fetchAll(
            db, sql: "SELECT boardID FROM clip_board WHERE clipID = ?",
            arguments: [clipID.uuidString])
        return Set(ids.compactMap { UUID(uuidString: $0) })
    }

    /// The trailing `id` breaks `updatedAt` ties — batch assignment stamps one
    /// timestamp across many rows, and without a total order two pages could
    /// overlap or drop a row between them.
    public func items(
        inBoard boardID: UUID, offset: Int = 0, limit: Int
    ) async throws -> [ClipItem] {
        try await writer.read { db in
            try ClipRow
                .select(ClipRow.metadataColumns)
                .filter(
                    sql: "id IN (SELECT clipID FROM clip_board WHERE boardID = ?)",
                    arguments: [boardID.uuidString]
                )
                .filter(Column("isArchived") == false)
                .filter(sql: Self.unexpiredPredicate, arguments: [Date.now])
                .order(Column("isPinned").desc, Column("updatedAt").desc, Column("id"))
                .limit(limit, offset: offset)
                .fetchAll(db).map(\.item)
        }
    }

    /// Counted with the same visibility as `items(inBoard:)`.
    public func count(inBoard boardID: UUID) async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM clip_board JOIN clip ON clip.id = clip_board.clipID
                    WHERE clip_board.boardID = ? AND clip.isArchived = 0
                      AND \(Self.unexpiredPredicate)
                    """,
                arguments: [boardID.uuidString, Date.now]) ?? 0
        }
    }

    /// Replace a clip's board membership from a synced set (the sync layer's
    /// receive path). Any id without a local board gets an unnamed placeholder
    /// so membership is never lost; its name/glyph arrive with the board's own
    /// synced record. `INSERT OR IGNORE` leaves an existing board (e.g. the
    /// seeded Favorites) untouched.
    public func setBoardMembership(clipID: UUID, boardIDs: Set<UUID>) async throws {
        try await writer.write { db in
            try setBoardMembership(clipID: clipID, boardIDs: boardIDs, in: db)
        }
    }

    /// Membership rebuild against an open transaction, so it can share one with
    /// the upsert that carried it rather than opening a second per record.
    func setBoardMembership(clipID: UUID, boardIDs: Set<UUID>, in db: Database) throws {
        // A clip can arrive separately from board metadata. Its stale board
        // reference must not recreate a locally deleted board as a placeholder.
        let eligibleBoardIDs = try boardIDs.filter { try !Self.isBoardTombstoned($0, in: db) }
        for boardID in eligibleBoardIDs {
            // needsUpload = 0: a placeholder is a stub for a board owned by
            // another device — its real record syncs in, we don't push it.
            try db.execute(
                sql: "INSERT OR IGNORE INTO pinboard "
                    + "(id, name, sfSymbol, sortIndex, createdAt, isSystem, needsUpload) "
                    + "VALUES (?, '', 'square.stack', 0, ?, 0, 0)",
                arguments: [boardID.uuidString, Date()])
        }
        try BareJWTLifetime.restartingWhenLetGo(
            where: "id = ?", arguments: [clipID.uuidString], now: .now, in: db
        ) {
            try db.execute(
                sql: "DELETE FROM clip_board WHERE clipID = ?", arguments: [clipID.uuidString])
            for boardID in eligibleBoardIDs {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO clip_board (clipID, boardID) VALUES (?, ?)",
                    arguments: [clipID.uuidString, boardID.uuidString])
            }
        }
        // The applied record still names the deleted board on the server.
        // Re-queue the clip so its next upload drops that id; otherwise the
        // stale reference outlives the tombstone and can seed a placeholder
        // once the deletion is acknowledged. `updatedAt` stays as received:
        // other devices take an equal-timestamp remote, so the upload wins.
        if eligibleBoardIDs.count != boardIDs.count {
            try db.execute(
                sql: "UPDATE clip SET needsUpload = \(UploadMark.queued) WHERE id = ?",
                arguments: [clipID.uuidString])
        }
    }

    // MARK: - Board deletion sync

    static func isBoardTombstoned(_ id: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT EXISTS (SELECT 1 FROM board_tombstone WHERE recordID = ?)",
            arguments: [id.uuidString]) ?? false
    }

    /// Record IDs of board deletions waiting to propagate (board-zone tombstones).
    public func pendingBoardDeletionRecordIDs() async throws -> [String] {
        try await writer.read { db in
            try String.fetchAll(db, sql: "SELECT recordID FROM board_tombstone")
        }
    }

    /// Deletes a board AND records a tombstone so the deletion reaches the user's
    /// other devices — call this instead of `deletePinboard` when sync is active.
    /// The member clips are re-queued for upload so their sync records drop the
    /// dead board id; otherwise a stale id would resurrect the board as a
    /// placeholder elsewhere. A no-op on the protected Favorites board.
    public func deletePinboardForSync(id: UUID, now: Date = .now) async throws {
        try await writer.write { db in
            try deletePinboardForSync(id: id, now: now, in: db)
        }
    }

    private func deletePinboardForSync(id: UUID, now: Date, in db: Database) throws {
        let isSystem =
            try Bool.fetchOne(
                db, sql: "SELECT isSystem FROM pinboard WHERE id = ?",
                arguments: [id.uuidString]) ?? true
        guard !isSystem else { return }
        try db.execute(
            sql: "INSERT OR REPLACE INTO board_tombstone (recordID, deletedAt) VALUES (?, ?)",
            arguments: [id.uuidString, now])
        let latestMemberRevision = try Date.fetchOne(
            db,
            sql: """
                SELECT MAX(updatedAt) FROM clip
                WHERE id IN (SELECT clipID FROM clip_board WHERE boardID = ?)
                """,
            arguments: [id.uuidString])
        // Membership travels on the clip record. A prior upload ack must
        // never clear this new dirty state, even if the clock did not move.
        let revision =
            latestMemberRevision.map {
                max(now, $0.addingTimeInterval(0.001))
            } ?? now
        // The members are still listed for the update, but this board no longer protects them.
        try db.execute(
            sql: "UPDATE clip_board SET isRestored = 0 WHERE boardID = ?",
            arguments: [id.uuidString])
        try db.execute(
            sql: "UPDATE clip SET needsUpload = "
                + UploadMark.queuedKeepingRest(keepsPin: true) + ", updatedAt = ? "
                + "WHERE id IN (SELECT clipID FROM clip_board WHERE boardID = ?)",
            arguments: [revision, id.uuidString])
        try Self.lettingGoOfBoard(id.uuidString, now: now, in: db) {
            try db.execute(
                sql: "DELETE FROM clip_board WHERE boardID = ?", arguments: [id.uuidString])
            try db.execute(sql: "DELETE FROM pinboard WHERE id = ?", arguments: [id.uuidString])
        }
    }

    /// Applies a board deletion that arrived from another device: removes the
    /// board and cascades its memberships. Never removes the protected Favorites
    /// board, and does NOT re-flag the affected clips (that would echo the change
    /// back). Unknown ids are a harmless no-op.
    public func applyRemoteBoardDeletion(recordID: String) async throws {
        try await writer.write { db in
            try applyRemoteBoardDeletion(recordID: recordID, in: db)
        }
    }

    /// Board deletion against an open transaction, so a page shares one.
    func applyRemoteBoardDeletion(recordID: String, in db: Database) throws {
        let isSystem =
            try Bool.fetchOne(
                db, sql: "SELECT isSystem FROM pinboard WHERE id = ?", arguments: [recordID])
            ?? false
        guard !isSystem else { return }
        try Self.lettingGoOfBoard(recordID, now: .now, in: db) {
            try db.execute(
                sql: "DELETE FROM clip_board WHERE boardID = ?", arguments: [recordID])
            try db.execute(sql: "DELETE FROM pinboard WHERE id = ?", arguments: [recordID])
        }
    }

    private static func lettingGoOfBoard(
        _ boardID: String, now: Date, in db: Database, _ change: () throws -> Void
    ) throws {
        try BareJWTLifetime.restartingWhenLetGo(
            where: "id IN (SELECT clipID FROM clip_board WHERE boardID = ?)",
            arguments: [boardID], now: now, in: db, change)
    }

    /// Forgets a board tombstone once its deletion has propagated.
    public func clearBoardTombstone(recordID: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "DELETE FROM board_tombstone WHERE recordID = ?", arguments: [recordID])
        }
    }

    /// Manual reorder (the SDK-27 Reorderable Containers API replaces the
    /// call sites when it ships; the column stays either way).
    public func setSortIndex(clipID: UUID, _ index: Int) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE clip SET sortIndex = ? WHERE id = ?",
                arguments: [index, clipID.uuidString])
        }
    }
}
