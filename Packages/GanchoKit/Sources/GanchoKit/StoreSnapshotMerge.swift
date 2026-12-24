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

/// Transactional clip + board + membership merge engine shared across portable
/// archive restores and archived-store recovery merges.
enum StoreSnapshotMerge {
    struct Options: Sendable, Equatable {
        var protectionBoardName: String?
        var pinAtRiskClipIDs: Set<String>
        var atRiskClipIDs: Set<String>

        init(
            protectionBoardName: String? = nil,
            pinAtRiskClipIDs: Set<String> = [],
            atRiskClipIDs: Set<String> = []
        ) {
            self.protectionBoardName = protectionBoardName
            self.pinAtRiskClipIDs = pinAtRiskClipIDs
            self.atRiskClipIDs = atRiskClipIDs
        }
    }

    struct Summary: Sendable, Equatable {
        var inserted: Int
        var skippedDuplicates: Int
        var boardsCreated: Int
        var membershipsAdded: Int
    }

    struct InspectionResult: Sendable, Equatable {
        var inspection: GanchoArchive.RestoreInspection
        var protectableAtRiskClipIDs: Set<String>
    }

    private struct CopyKey: Hashable {
        let contentHash: String
        let sourceDeviceName: String?
    }

    private struct SimulatedNewClip {
        let row: ClipRow
        var effectivePinned: Bool
    }

    private struct PreexistingBoards {
        let byID: [String: PinboardRow]
        let byFoldedName: [String: [String]]

        init(rows: [PinboardRow]) {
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
    }

    private struct ClipMergeState {
        var clipIDMap: [String: String] = [:]
        var insertedAtRiskClipIDs: [String] = []
        var inserted = 0
        var skippedDuplicates = 0
    }

    // swiftlint:disable function_parameter_count
    /// Read-only simulation of `merge` against `store`, predicting duplicates
    /// and which newly inserted clips `RetentionEngine.runPurge` would delete.
    static func inspect(
        clips: [ClipRow],
        boards: [BoardArchiveRow],
        memberships: [BoardMembershipRow],
        archiveVersion: Int,
        into store: GRDBClipboardStore,
        policy: RetentionPolicy,
        now: Date
    ) async throws -> InspectionResult {
        // swiftlint:enable function_parameter_count
        try await store.writer.read { db in
            var newClips: [SimulatedNewClip] = []
            var duplicateCount = 0
            var seenNewByID: [String: Int] = [:]
            var seenNewBlankHashByID: [String: Int] = [:]
            var seenNewByCopy: [CopyKey: Int] = [:]
            var clipToNewIndex: [String: Int] = [:]

            for row in clips {
                try Task.checkCancellation()
                let canonical = canonicalID(row.id)
                if let matchedIndex = findIntraArchiveDuplicate(
                    for: row, canonical: canonical, seenByID: seenNewByID,
                    seenByCopy: seenNewByCopy, seenBlankByID: seenNewBlankHashByID)
                {
                    duplicateCount += 1
                    clipToNewIndex[row.id] = matchedIndex
                    clipToNewIndex[canonical] = matchedIndex
                    if row.isPinned { newClips[matchedIndex].effectivePinned = true }
                    continue
                }
                if try findExistingDuplicate(for: row, in: db) != nil {
                    duplicateCount += 1
                    continue
                }
                let index = newClips.count
                newClips.append(SimulatedNewClip(row: row, effectivePinned: row.isPinned))
                clipToNewIndex[row.id] = index
                clipToNewIndex[canonical] = index
                if seenNewByID[canonical] == nil { seenNewByID[canonical] = index }
                if row.contentHash.isEmpty {
                    if seenNewBlankHashByID[canonical] == nil {
                        seenNewBlankHashByID[canonical] = index
                    }
                } else {
                    let key = CopyKey(
                        contentHash: row.contentHash, sourceDeviceName: row.sourceDeviceName)
                    if seenNewByCopy[key] == nil { seenNewByCopy[key] = index }
                }
            }

            let validBoardIDs = validBoardIdentifierSet(from: boards)
            var newIndicesInBoard: Set<Int> = []
            for membership in memberships {
                let boardMatches =
                    validBoardIDs.contains(membership.boardID)
                    || validBoardIDs.contains(canonicalID(membership.boardID))
                guard boardMatches else { continue }
                if let index = clipToNewIndex[membership.clipID]
                    ?? clipToNewIndex[canonicalID(membership.clipID)]
                {
                    newIndicesInBoard.insert(index)
                }
            }

            return buildInspectionResult(
                newClips: newClips, totalClips: clips.count, duplicateCount: duplicateCount,
                boardsInArchive: boards.count, archiveVersion: archiveVersion,
                newIndicesInBoard: newIndicesInBoard, policy: policy, now: now)
        }
    }

    /// Merges clips, boards, and memberships in one atomic write transaction.
    /// Free-tier limits are intentionally bypassed during restore/merge so
    /// backed-up curation and the protection board are never dropped.
    static func merge(
        clips: [ClipRow],
        boards: [BoardArchiveRow],
        memberships: [BoardMembershipRow],
        into store: GRDBClipboardStore,
        options: Options = Options(),
        now: Date = .now
    ) async throws -> Summary {
        try await store.writer.write { db in
            let preexisting = PreexistingBoards(
                rows: try PinboardRow.filter(Column("isSystem") == false).fetchAll(db))
            let clipState = try mergeClips(clips, options: options, now: now, in: db)
            var nextSortIndex =
                (try Int.fetchOne(db, sql: "SELECT MAX(sortIndex) FROM pinboard") ?? -1) + 1
            var boardsCreated = 0
            let boardIDMap = try reconcileBoards(
                boards, preexisting: preexisting, nextSortIndex: &nextSortIndex,
                boardsCreated: &boardsCreated, in: db)
            let protectionBoardID = try resolveProtectionBoardID(
                name: options.protectionBoardName,
                hasAtRiskInserts: !clipState.insertedAtRiskClipIDs.isEmpty,
                nextSortIndex: &nextSortIndex, boardsCreated: &boardsCreated, now: now, in: db)
            let membershipsAdded = try applyMemberships(
                memberships, clipState: clipState, boardIDMap: boardIDMap,
                protectionBoardID: protectionBoardID, now: now, in: db)
            return Summary(
                inserted: clipState.inserted,
                skippedDuplicates: clipState.skippedDuplicates,
                boardsCreated: boardsCreated,
                membershipsAdded: membershipsAdded)
        }
    }
}

extension StoreSnapshotMerge {
    // MARK: - Helpers

    static func canonicalID(_ raw: String) -> String {
        UUID(uuidString: raw)?.uuidString ?? raw
    }

    private static func findIntraArchiveDuplicate(
        for row: ClipRow,
        canonical: String,
        seenByID: [String: Int],
        seenByCopy: [CopyKey: Int],
        seenBlankByID: [String: Int]
    ) -> Int? {
        if row.contentHash.isEmpty {
            return seenByID[canonical]
        }
        let copyKey = CopyKey(
            contentHash: row.contentHash, sourceDeviceName: row.sourceDeviceName)
        if let match = seenByCopy[copyKey] { return match }
        return seenBlankByID[canonical]
    }

    private static func findExistingDuplicate(
        for row: ClipRow, in db: Database
    ) throws -> ClipRow? {
        let canonical = canonicalID(row.id)
        let sameID = ClipRow.filter(key: canonical)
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

    private static func validBoardIdentifierSet(from boards: [BoardArchiveRow]) -> Set<String> {
        var result: Set<String> = []
        result.reserveCapacity(boards.count * 2)
        for board in boards {
            result.insert(board.id)
            result.insert(canonicalID(board.id))
        }
        return result
    }

    // swiftlint:disable:next function_parameter_count
    private static func buildInspectionResult(
        newClips: [SimulatedNewClip],
        totalClips: Int,
        duplicateCount: Int,
        boardsInArchive: Int,
        archiveVersion: Int,
        newIndicesInBoard: Set<Int>,
        policy: RetentionPolicy,
        now: Date
    ) -> InspectionResult {
        var atRiskByWindow = 0
        var atRiskByExplicitExpiry = 0
        var atRiskBySensitive = 0
        var protectableIDs: Set<String> = []

        for (index, entry) in newClips.enumerated() {
            let reason = policy.purgeReason(
                kind: ClipContentKind(rawValue: entry.row.kind),
                createdAt: entry.row.createdAt,
                expiresAt: entry.row.expiresAt,
                isPinned: entry.effectivePinned,
                isSnippet: entry.row.isSnippet,
                isSensitive: entry.row.isSensitive,
                isInBoard: newIndicesInBoard.contains(index),
                now: now)
            switch reason {
            case .window:
                atRiskByWindow += 1
                protectableIDs.insert(entry.row.id)
                protectableIDs.insert(canonicalID(entry.row.id))
            case .explicitExpiry:
                atRiskByExplicitExpiry += 1
                protectableIDs.insert(entry.row.id)
                protectableIDs.insert(canonicalID(entry.row.id))
            case .sensitive:
                atRiskBySensitive += 1
            case nil:
                break
            }
        }

        let inspection = GanchoArchive.RestoreInspection(
            archiveVersion: archiveVersion,
            totalClips: totalClips,
            newClips: newClips.count,
            duplicateClips: duplicateCount,
            boardsInArchive: boardsInArchive,
            atRiskByWindow: atRiskByWindow,
            atRiskByExplicitExpiry: atRiskByExplicitExpiry,
            atRiskBySensitive: atRiskBySensitive)
        return InspectionResult(
            inspection: inspection, protectableAtRiskClipIDs: protectableIDs)
    }

    private static func mergeClips(
        _ clips: [ClipRow], options: Options, now: Date, in db: Database
    ) throws -> ClipMergeState {
        var state = ClipMergeState()
        for row in clips {
            try Task.checkCancellation()
            let canonical = canonicalID(row.id)
            if let existing = try findExistingDuplicate(for: row, in: db) {
                state.clipIDMap[row.id] = existing.id
                state.clipIDMap[canonical] = existing.id
                state.skippedDuplicates += 1
                if row.isPinned, !existing.isPinned {
                    try db.execute(
                        sql: """
                            UPDATE clip
                            SET isPinned = 1, isArchived = 0,
                                needsUpload = CASE WHEN isSensitive = 0 THEN 1 ELSE 0 END,
                                updatedAt = ?
                            WHERE id = ?
                            """,
                        arguments: [now, existing.id])
                }
                continue
            }

            var fresh = row
            // Paste times belong to the device that pasted.
            fresh.lastPastedAt = nil
            // An older archive gets the default its own store got on upgrade.
            fresh.isLiteralText =
                row.isLiteralText
                ?? (row.isSnippet
                    && GanchoDatabaseMigrator.predatesBraceEscapes(row.contentText ?? ""))
            // Reset Free-tier archival so restored clips stay visible on the
            // target device until its own TierEnforcement runs.
            fresh.isArchived = false
            fresh.id = UUID(uuidString: row.id)?.uuidString ?? UUID().uuidString
            if try ClipRow.filter(key: fresh.id).fetchCount(db) > 0 {
                fresh.id = UUID().uuidString
            }
            if options.pinAtRiskClipIDs.contains(row.id)
                || options.pinAtRiskClipIDs.contains(canonical)
            {
                fresh.isPinned = true
                // Without a newer stamp, the iCloud copy would undo the pin.
                fresh.updatedAt = now
            }
            try fresh.insert(db)
            // Clear any tombstone for a previously purged synced clip so the
            // next sync pass uploads the restored copy instead of deleting it.
            // A secret keeps its tombstone: that is what removes it from iCloud.
            if !fresh.isSensitive {
                try db.execute(
                    sql: "DELETE FROM sync_tombstone WHERE recordID = ?",
                    arguments: [fresh.id])
            }
            state.clipIDMap[row.id] = fresh.id
            state.clipIDMap[canonical] = fresh.id
            if options.atRiskClipIDs.contains(row.id) || options.atRiskClipIDs.contains(canonical) {
                state.insertedAtRiskClipIDs.append(fresh.id)
            }
            state.inserted += 1
        }
        return state
    }

    /// Local boards that archived boards may join by name. The name must be unique
    /// on both sides, and the local board must not already match an archived ID.
    private static func nameMatches(
        for boards: [BoardArchiveRow], in preexisting: PreexistingBoards
    ) -> [String: String] {
        let archivedIDs = Set(boards.map { canonicalID($0.id) })
        let archivedNames = Dictionary(
            boards.filter { !$0.isSystem }.map { (foldedName($0.name), 1) },
            uniquingKeysWith: +)
        return preexisting.byFoldedName.compactMapValues { ids in
            guard ids.count == 1, let id = ids.first, !archivedIDs.contains(canonicalID(id))
            else { return nil }
            return id
        }.filter { archivedNames[$0.key] == 1 }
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
        var insertedBoardIDs: Set<String> = []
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

            if let canonical, preexisting.byID[canonical] != nil {
                // A sync stub takes the archived look; its upload flag stays
                // off, so the board's own record still wins when it arrives.
                try db.execute(
                    sql: """
                        UPDATE pinboard SET name = ?, sfSymbol = ?, colorHex = ?, emoji = ?
                        WHERE id = ? AND name = ''
                        """,
                    arguments: [
                        board.name, board.sfSymbol, board.colorHex, board.emoji, canonical
                    ])
                boardIDMap[board.id] = canonical
                boardIDMap[canonical] = canonical
                continue
            }
            if let canonical, insertedBoardIDs.contains(canonical) {
                boardIDMap[board.id] = canonical
                boardIDMap[canonical] = canonical
                continue
            }

            if let match = nameMatches[foldedName(board.name)] {
                boardIDMap[board.id] = match
                if let canonical { boardIDMap[canonical] = match }
                continue
            }

            var targetID = canonical ?? UUID().uuidString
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
            try db.execute(
                sql: "DELETE FROM board_tombstone WHERE recordID = ?",
                arguments: [targetID])
            nextSortIndex += 1
            insertedBoardIDs.insert(targetID)
            boardIDMap[board.id] = targetID
            if let canonical { boardIDMap[canonical] = targetID }
            boardsCreated += 1
        }
        return boardIDMap
    }

    private static func resolveProtectionBoardID(
        name: String?,
        hasAtRiskInserts: Bool,
        nextSortIndex: inout Int,
        boardsCreated: inout Int,
        now: Date,
        in db: Database
    ) throws -> String? {
        guard hasAtRiskInserts, let rawName = name else { return nil }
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
        now: Date,
        in db: Database
    ) throws -> Int {
        var added = 0
        func assign(_ clipID: String, to boardID: String) throws {
            try db.execute(
                sql: "INSERT OR IGNORE INTO clip_board (clipID, boardID) VALUES (?, ?)",
                arguments: [clipID, boardID])
            guard db.changesCount > 0 else { return }
            added += 1
            // The newer stamp keeps the iCloud copy from undoing the membership.
            try db.execute(
                sql: """
                    UPDATE clip
                    SET isArchived = 0,
                        needsUpload = CASE WHEN isSensitive = 0 THEN 1 ELSE 0 END,
                        updatedAt = ?
                    WHERE id = ?
                    """,
                arguments: [now, clipID])
        }
        for membership in memberships {
            try Task.checkCancellation()
            guard
                let targetClipID = clipState.clipIDMap[membership.clipID]
                    ?? clipState.clipIDMap[canonicalID(membership.clipID)],
                let targetBoardID = boardIDMap[membership.boardID]
                    ?? boardIDMap[canonicalID(membership.boardID)]
            else { continue }
            try assign(targetClipID, to: targetBoardID)
        }
        if let protectionBoardID {
            for clipID in clipState.insertedAtRiskClipIDs {
                try assign(clipID, to: protectionBoardID)
            }
        }
        return added
    }
}
