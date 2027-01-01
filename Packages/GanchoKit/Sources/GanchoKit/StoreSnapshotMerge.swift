import CryptoKit
import Foundation
import GRDB

/// Portable board record shared by archive v2 export/restore and archived-store
/// recovery merges. Sync bookkeeping columns (`syncSystemFields`, `needsUpload`)
/// are deliberately excluded so imported boards start clean on the target store.
struct BoardArchiveRow: Codable, Sendable, Equatable {
    var id: String
    var name: String
    var sfSymbol: String
    var sortIndex: Int
    var createdAt: Date
    var isSystem: Bool
    var colorHex: String?
    var emoji: String?

    init(
        id: String, name: String, sfSymbol: String, sortIndex: Int,
        createdAt: Date, isSystem: Bool, colorHex: String? = nil, emoji: String? = nil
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

    init(row: PinboardRow) {
        id = row.id
        name = row.name
        sfSymbol = row.sfSymbol
        sortIndex = row.sortIndex
        createdAt = row.createdAt
        isSystem = row.isSystem
        colorHex = row.colorHex
        emoji = row.emoji
    }
}

/// Portable clip-to-board junction entry for archive v2 and recovery merges.
struct BoardMembershipRow: Codable, Sendable, Equatable {
    var clipID: String
    var boardID: String
}

extension BoardArchiveRow {
    /// The boards of a store to carry over: every one but the unnamed stubs sync
    /// creates. Boards a person left without a name are kept.
    static func fetchAll(_ db: Database) throws -> [BoardArchiveRow] {
        try PinboardRow.filter(
            sql: "NOT (isSystem = 0 AND name = '' AND needsUpload = 0 "
                + "AND syncSystemFields IS NULL)"
        ).order(
            Column("isSystem").desc, Column("sortIndex").asc,
            Column("createdAt").asc, Column("id").asc
        ).fetchAll(db).map(BoardArchiveRow.init(row:))
    }
}

extension BoardMembershipRow {
    static func fetchAll(
        _ db: Database, clipIDs: Set<String>, boardIDs: Set<String>
    ) throws -> [BoardMembershipRow] {
        try Row.fetchAll(
            db, sql: "SELECT clipID, boardID FROM clip_board ORDER BY clipID ASC, boardID ASC"
        ).compactMap { row in
            let clipID: String = row["clipID"]
            let boardID: String = row["boardID"]
            guard clipIDs.contains(clipID), boardIDs.contains(boardID) else { return nil }
            return BoardMembershipRow(clipID: clipID, boardID: boardID)
        }
    }
}

/// Transactional clip + board + membership merge engine shared across portable
/// archive restores and archived-store recovery merges.
enum StoreSnapshotMerge {
    struct Options: Sendable, Equatable {
        var protectionBoardName: String?
        var pinAtRiskClipIDs: Set<String>
        var atRiskClipIDs: Set<String>
        /// For a source that is deleted later: its pins and boards also reach a
        /// newer clip here, and the ones left out are counted in `clipsLeft`.
        var carriesAllCuration: Bool

        init(
            protectionBoardName: String? = nil,
            pinAtRiskClipIDs: Set<String> = [],
            atRiskClipIDs: Set<String> = [],
            carriesAllCuration: Bool = false
        ) {
            self.protectionBoardName = protectionBoardName
            self.pinAtRiskClipIDs = pinAtRiskClipIDs
            self.atRiskClipIDs = atRiskClipIDs
            self.carriesAllCuration = carriesAllCuration
        }
    }

    struct Summary: Sendable, Equatable {
        var inserted: Int
        var skippedDuplicates: Int
        /// Archived clips with a text, title, keyword or snippet status that stayed
        /// out, or a pin or board when the merge carries all curation.
        var clipsLeft: Int
        var boardsCreated: Int
        var membershipsAdded: Int
        var savedFiltersAdded: Int
        var recipesAdded: Int
        var changedStore: Bool
    }

    struct InspectionResult: Sendable, Equatable {
        var inspection: GanchoArchive.RestoreInspection
        var protectableAtRiskClipIDs: Set<String>
    }

    struct PreexistingBoards {
        let byID: [String: PinboardRow]
        let byFoldedName: [String: [String]]

        init(in db: Database) throws {
            let rows = try PinboardRow.filter(Column("isSystem") == false).fetchAll(db)
            var idMap: [String: PinboardRow] = [:]
            var nameMap: [String: [String]] = [:]
            for board in rows {
                let key = StoreSnapshotMerge.canonicalID(board.id)
                idMap[key] = board
                let name = StoreSnapshotMerge.foldedName(board.name)
                if !name.isEmpty { nameMap[name, default: []].append(board.id) }
            }
            byID = idMap
            byFoldedName = nameMap
        }

        func match(for archivedID: String) -> String? {
            StoreSnapshotMerge.restoredIDs(for: archivedID).first { byID[$0] != nil }
        }
    }

    private struct ClipMergeState {
        /// Archived clip ID to row, for clips that take the archived curation.
        var clipIDMap: [String: String] = [:]
        /// The rest: clips already here that keep their own curation.
        var keptClipIDMap: [String: String] = [:]
        var insertedClipIDs: Set<String> = []
        var atRiskClipIDs: [String] = []
        /// Archived boards the merge brings back.
        var createdBoardIDs: Set<String> = []
        var inserted = 0
        var skippedDuplicates = 0
        /// Archived clips, by canonical ID, with something that stayed out.
        var leftClipIDs: Set<String> = []
    }

    /// Merges clips, boards, and memberships in one atomic write transaction.
    /// Free-tier limits are intentionally bypassed during restore/merge so
    /// backed-up curation and the protection board are never dropped.
    static func merge(
        clips: [ClipRow],
        boards: [BoardArchiveRow],
        memberships: [BoardMembershipRow],
        definitions: SavedDefinitions = SavedDefinitions(),
        into store: GRDBClipboardStore,
        options: Options = Options(),
        now: Date = .now
    ) async throws -> Summary {
        let blobs = store.blobsForMaintenance
        return try await store.writer.write { db in
            // Left by an earlier restore iCloud already has.
            try db.execute(
                sql: """
                    UPDATE clip_board SET isRestored = 0 WHERE isRestored = 1 AND clipID IN
                        (SELECT id FROM clip WHERE needsUpload < \(UploadMark.restoredBoards))
                    """)
            let changesBefore = db.totalChangesCount
            let preexisting = try PreexistingBoards(in: db)
            var clipState = try mergeClips(clips, options: options, blobs: blobs, in: db)
            clipState.createdBoardIDs = createdBoardIDs(from: boards, in: preexisting)
            var nextSortIndex =
                (try Int.fetchOne(db, sql: "SELECT MAX(sortIndex) FROM pinboard") ?? -1) + 1
            var boardsCreated = 0
            let boardIDMap = try reconcileBoards(
                boards, preexisting: preexisting, nextSortIndex: &nextSortIndex,
                boardsCreated: &boardsCreated, in: db)
            let protectionBoardID = try resolveProtectionBoardID(
                name: options.protectionBoardName,
                hasAtRiskClips: !clipState.atRiskClipIDs.isEmpty,
                nextSortIndex: &nextSortIndex, boardsCreated: &boardsCreated, now: now, in: db)
            let membershipsAdded = try applyMemberships(
                memberships, clipState: clipState, boardIDMap: boardIDMap,
                protectionBoardID: protectionBoardID, in: db)
            if options.carriesAllCuration {
                clipState.leftClipIDs.formUnion(
                    try clipsMissingCuration(
                        clips, memberships: memberships, keptClipIDMap: clipState.keptClipIDMap,
                        boardIDMap: boardIDMap, in: db))
            }
            let savedFiltersAdded = try add(
                definitions.filters(movingBoards: boardIDMap), to: "saved_filter", in: db)
            let recipesAdded = try add(definitions.recipes, to: "text_recipe", in: db)
            return Summary(
                inserted: clipState.inserted,
                skippedDuplicates: clipState.skippedDuplicates,
                clipsLeft: clipState.leftClipIDs.count,
                boardsCreated: boardsCreated,
                membershipsAdded: membershipsAdded,
                savedFiltersAdded: savedFiltersAdded, recipesAdded: recipesAdded,
                changedStore: db.totalChangesCount > changesBefore)
        }
    }
}

extension StoreSnapshotMerge {
    // MARK: - Helpers

    static func canonicalID(_ raw: String) -> String {
        UUID(uuidString: raw)?.uuidString ?? raw
    }

    static func findExistingDuplicate(
        for row: ClipRow, in db: Database
    ) throws -> ClipRow? {
        let sameID = ClipRow.filter(keys: restoredIDs(for: row.id))
        if row.contentHash.isEmpty {
            return try sameID.fetchOne(db)
        }
        if let copy =
            try ClipRow
            .filter(Column("contentHash") == row.contentHash)
            .filter(Column("sourceDeviceName") == row.sourceDeviceName)
            .fetchOne(db)
        {
            return copy
        }
        return try sameID.filter(sql: "contentHash = ''").fetchOne(db)
    }

    /// Archives drop fractions of a second, so a tie is not newer: the choice
    /// made in the library stays.
    static func isNewer(_ archived: ClipRow, than local: ClipRow) -> Bool {
        archived.updatedAt > local.updatedAt
    }

    /// The archived ID, then the ones a restore uses while an earlier one is
    /// still being deleted from iCloud. Derived, so restoring again finds the
    /// same row instead of adding another.
    static func restoredIDs(for archivedID: String) -> [String] {
        guard var id = UUID(uuidString: archivedID) else { return [] }
        var ids = [id.uuidString]
        while ids.count < 4 {
            let digest = Array(SHA256.hash(data: Data("restored:\(id.uuidString)".utf8)).prefix(16))
            id = digest.withUnsafeBytes { NSUUID(uuidBytes: $0.baseAddress) as UUID }
            ids.append(id.uuidString)
        }
        return ids
    }

    /// The first of those IDs without a pending iCloud deletion. A queued
    /// deletion would remove a row that reused its ID.
    private static func insertionID(
        for archivedID: String, tombstones table: String, in db: Database
    ) throws -> String {
        for id in restoredIDs(for: archivedID) {
            let isTombstoned =
                try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM \(table) WHERE recordID = ?)",
                    arguments: [id]) ?? false
            if !isTombstoned { return id }
        }
        return UUID().uuidString
    }

    /// Queues restored curation for upload without making the archived text and
    /// title look newer than the iCloud copy. `mark` says what must survive it.
    static func queueUpload(
        _ clipID: String, mark: Int, isInserted: Bool, in db: Database
    ) throws {
        try db.execute(
            sql: """
                UPDATE clip
                SET isArchived = 0,
                    needsUpload = CASE WHEN \(ClipSafePresentation.isUnprotectedSQL()) THEN MAX(needsUpload, ?) ELSE 0 END
                WHERE id = ?
                """,
            arguments: [mark, clipID])
        guard !isInserted,
            let updatedAt = try Date.fetchOne(
                db, sql: "SELECT updatedAt FROM clip WHERE id = ?", arguments: [clipID])
        else { return }
        // The next stored millisecond: a new revision for an upload in flight,
        // and the same order in its boards.
        try db.execute(
            sql: "UPDATE clip SET updatedAt = ? WHERE id = ?",
            arguments: [updatedAt.addingTimeInterval(0.0015), clipID])
    }

    /// Gives a clip already here the image or file it lacks. A clip with text of
    /// its own is left alone; for an image that text was only recognized in it.
    private static func fillMissingBlob(
        of existing: ClipRow, from row: ClipRow, blobs: BlobStore, isInserted: Bool,
        in db: Database
    ) throws {
        guard existing.contentBlobHash == nil, let hash = row.contentBlobHash,
            existing.kind == row.kind,
            existing.contentText == nil || row.kind == ClipContentKind.image.rawValue,
            blobs.contains(hash: hash)
        else { return }
        try db.execute(
            sql: """
                UPDATE clip SET contentBlobHash = ?, contentTypeIdentifier = ?,
                    imageWidth = ?, imageHeight = ?, contentText = COALESCE(contentText, ?)
                WHERE id = ?
                """,
            arguments: [
                hash, row.contentTypeIdentifier, row.imageWidth, row.imageHeight,
                row.contentText, existing.id
            ])
        try queueUpload(existing.id, mark: UploadMark.pending, isInserted: isInserted, in: db)
    }

    /// The archived clip as this store inserts it.
    private static func freshRow(
        for row: ClipRow, usedKeywords: inout Set<String>, in db: Database
    ) throws -> ClipRow {
        var fresh = row
        // Paste times belong to the device that pasted.
        fresh.lastPastedAt = nil
        fresh.isLiteralText = literalText(of: row)
        if row.isSnippet, let keyword = row.keyword {
            if usedKeywords.contains(keyword.lowercased()) {
                fresh.keyword = nil
            } else if !keyword.isEmpty {
                usedKeywords.insert(keyword.lowercased())
            }
        }
        // Reset Free-tier archival so restored clips stay visible on the
        // target device until its own TierEnforcement runs.
        fresh.isArchived = false
        // A secret never uploads, so it can share its ID with the deletion.
        fresh.id =
            row.isSensitive && UUID(uuidString: row.id) != nil
            ? canonicalID(row.id)
            : try insertionID(for: row.id, tombstones: "sync_tombstone", in: db)
        if try ClipRow.filter(key: fresh.id).fetchCount(db) > 0 {
            fresh.id = UUID().uuidString
        }
        return fresh
    }

    private static func pin(
        _ clipID: String, mark: Int, isInserted: Bool, in db: Database
    ) throws {
        try db.execute(sql: "UPDATE clip SET isPinned = 1 WHERE id = ?", arguments: [clipID])
        try queueUpload(clipID, mark: mark, isInserted: isInserted, in: db)
    }

    private static func mergeClips(
        _ clips: [ClipRow], options: Options, blobs: BlobStore, in db: Database
    ) throws -> ClipMergeState {
        var state = ClipMergeState()
        var usedKeywords = try usedKeywords(in: db)
        for row in clips {
            try Task.checkCancellation()
            let canonical = canonicalID(row.id)
            let isAtRisk =
                options.atRiskClipIDs.contains(row.id)
                || options.atRiskClipIDs.contains(canonical)
            let pinsAtRisk =
                options.pinAtRiskClipIDs.contains(row.id)
                || options.pinAtRiskClipIDs.contains(canonical)
            if let existing = try findExistingDuplicate(for: row, in: db) {
                state.skippedDuplicates += 1
                let isInserted = state.insertedClipIDs.contains(existing.id)
                try fillMissingBlob(
                    of: existing, from: row, blobs: blobs, isInserted: isInserted, in: db)
                if try !addEdits(
                    of: row, to: existing, isInserted: isInserted, usedKeywords: &usedKeywords,
                    in: db)
                {
                    state.leftClipIDs.insert(canonical)
                }
                if isAtRisk { state.atRiskClipIDs.append(existing.id) }
                let appliesCuration =
                    isInserted
                    || takesCuration(
                        of: row, local: existing, carryingAll: options.carriesAllCuration)
                // On another text they would mark something the person never chose.
                let isSameText = !options.carriesAllCuration || hasText(of: row, in: existing)
                if appliesCuration {
                    state.clipIDMap[row.id] = existing.id
                    state.clipIDMap[canonical] = existing.id
                } else if isSameText {
                    state.keptClipIDMap[row.id] = existing.id
                    state.keptClipIDMap[canonical] = existing.id
                }
                if !existing.isPinned, pinsAtRisk || (appliesCuration && row.isPinned) {
                    // The archive expires, so the pin has to survive until it uploads.
                    let holdsPin =
                        pinsAtRisk
                        || (options.carriesAllCuration && !isSameRecord(row, existing))
                    try pin(
                        existing.id, mark: holdsPin ? UploadMark.restoredPin : UploadMark.pending,
                        isInserted: isInserted, in: db)
                }
                continue
            }

            var fresh = try freshRow(for: row, usedKeywords: &usedKeywords, in: db)
            if !holdsEdits(of: row, in: fresh) { state.leftClipIDs.insert(canonical) }
            if pinsAtRisk { fresh.isPinned = true }
            try fresh.insert(db)
            if pinsAtRisk {
                try queueUpload(
                    fresh.id, mark: UploadMark.restoredPin, isInserted: true, in: db)
            }
            state.clipIDMap[row.id] = fresh.id
            state.clipIDMap[canonical] = fresh.id
            if isAtRisk { state.atRiskClipIDs.append(fresh.id) }
            state.insertedClipIDs.insert(fresh.id)
            state.inserted += 1
        }
        return state
    }

    /// Local boards that archived boards may join by name. The name must be unique
    /// on both sides, and the local board must not already match by ID.
    private static func nameMatches(
        for boards: [BoardArchiveRow], in preexisting: PreexistingBoards
    ) -> [String: String] {
        let claimed = Set(boards.compactMap { preexisting.match(for: $0.id) })
        let archivedNames = Dictionary(
            boards.filter { !$0.isSystem }.map { (foldedName($0.name), 1) },
            uniquingKeysWith: +)
        return preexisting.byFoldedName.compactMapValues { ids in
            guard ids.count == 1, let id = ids.first, !claimed.contains(canonicalID(id))
            else { return nil }
            return id
        }.filter { archivedNames[$0.key] == 1 }
    }

    /// Archived boards, by canonical ID, that have no counterpart here.
    static func createdBoardIDs(
        from boards: [BoardArchiveRow], in preexisting: PreexistingBoards
    ) -> Set<String> {
        let nameMatches = nameMatches(for: boards, in: preexisting)
        return Set(
            boards.filter {
                !$0.isSystem && canonicalID($0.id) != Pinboard.favoritesID.uuidString
                    && preexisting.match(for: $0.id) == nil
                    && nameMatches[foldedName($0.name)] == nil
            }.map { canonicalID($0.id) })
    }

    private static func foldedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func reconcileBoards(
        _ boards: [BoardArchiveRow],
        preexisting: PreexistingBoards,
        nextSortIndex: inout Int,
        boardsCreated: inout Int,
        in db: Database
    ) throws -> [String: String] {
        var boardIDMap: [String: String] = [:]
        let favoritesID = Pinboard.favoritesID.uuidString
        let nameMatches = nameMatches(for: boards, in: preexisting)

        for board in boards {
            try Task.checkCancellation()
            let canonical = UUID(uuidString: board.id)?.uuidString
            if canonical == favoritesID || board.isSystem {
                boardIDMap[board.id] = favoritesID
                if let canonical { boardIDMap[canonical] = favoritesID }
                continue
            }

            if let canonical, let match = preexisting.match(for: canonical) {
                // A sync stub takes the archived look; its upload flag stays
                // off, so the board's own record still wins when it arrives.
                try db.execute(
                    sql: """
                        UPDATE pinboard SET name = ?, sfSymbol = ?, colorHex = ?, emoji = ?
                        WHERE id = ? AND name = ''
                        """,
                    arguments: [
                        board.name, board.sfSymbol, board.colorHex, board.emoji, match
                    ])
                boardIDMap[board.id] = match
                boardIDMap[canonical] = match
                continue
            }
            if let canonical, let inserted = boardIDMap[canonical] {
                boardIDMap[board.id] = inserted
                continue
            }

            if let match = nameMatches[foldedName(board.name)] {
                boardIDMap[board.id] = match
                if let canonical { boardIDMap[canonical] = match }
                continue
            }

            var targetID = try insertionID(
                for: board.id, tombstones: "board_tombstone", in: db)
            if try targetID == favoritesID || PinboardRow.filter(key: targetID).fetchCount(db) > 0 {
                targetID = UUID().uuidString
            }
            try db.execute(
                sql: """
                    INSERT INTO pinboard
                        (id, name, sfSymbol, sortIndex, createdAt, isSystem,
                         colorHex, emoji, syncSystemFields, needsUpload)
                    VALUES (?, ?, ?, ?, ?, 0, ?, ?, NULL, 1)
                    """,
                arguments: [
                    targetID, board.name, board.sfSymbol, nextSortIndex,
                    board.createdAt, board.colorHex, board.emoji
                ])
            nextSortIndex += 1
            boardIDMap[board.id] = targetID
            if let canonical { boardIDMap[canonical] = targetID }
            boardsCreated += 1
        }
        return boardIDMap
    }

    private static func resolveProtectionBoardID(
        name: String?,
        hasAtRiskClips: Bool,
        nextSortIndex: inout Int,
        boardsCreated: inout Int,
        now: Date,
        in db: Database
    ) throws -> String? {
        guard hasAtRiskClips, let rawName = name else { return nil }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let existingBoards =
            try PinboardRow
            .filter(Column("isSystem") == false)
            .order(Column("sortIndex").asc, Column("createdAt").asc)
            .fetchAll(db)
        if let match = existingBoards.first(where: {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            return match.id
        }

        let targetID = UUID().uuidString
        try db.execute(
            sql: """
                INSERT INTO pinboard
                    (id, name, sfSymbol, sortIndex, createdAt, isSystem,
                     colorHex, emoji, syncSystemFields, needsUpload)
                VALUES (?, ?, 'arrow.counterclockwise', ?, ?, 0, NULL, NULL, NULL, 1)
                """,
            arguments: [targetID, trimmed, nextSortIndex, now])
        nextSortIndex += 1
        boardsCreated += 1
        return targetID
    }

    private static func applyMemberships(
        _ memberships: [BoardMembershipRow],
        clipState: ClipMergeState,
        boardIDMap: [String: String],
        protectionBoardID: String?,
        in db: Database
    ) throws -> Int {
        var added = 0
        func assign(_ clipID: String, to boardID: String) throws {
            try db.execute(
                sql:
                    "INSERT OR IGNORE INTO clip_board (clipID, boardID, isRestored) VALUES (?, ?, 1)",
                arguments: [clipID, boardID])
            guard db.changesCount > 0 else { return }
            added += 1
            try queueUpload(
                clipID, mark: UploadMark.restoredBoards,
                isInserted: clipState.insertedClipIDs.contains(clipID), in: db)
        }
        for membership in memberships {
            try Task.checkCancellation()
            // Nobody took a clip off a board that is only now coming back.
            let clipID = canonicalID(membership.clipID)
            let isNewBoard = clipState.createdBoardIDs.contains(canonicalID(membership.boardID))
            guard
                let targetClipID = clipState.clipIDMap[clipID]
                    ?? (isNewBoard ? clipState.keptClipIDMap[clipID] : nil),
                let targetBoardID = boardIDMap[membership.boardID]
                    ?? boardIDMap[canonicalID(membership.boardID)]
            else { continue }
            try assign(targetClipID, to: targetBoardID)
        }
        if let protectionBoardID {
            for clipID in clipState.atRiskClipIDs {
                try assign(clipID, to: protectionBoardID)
            }
        }
        return added
    }
}
