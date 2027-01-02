import Foundation
import GRDB

extension StoreSnapshotMerge {
    /// Whether the archived pin and boards go to this clip already here. The store
    /// can't tell a clip copied again and never pinned from one whose pin was taken
    /// off. `carryingAll` adds them anyway when the clips are different records,
    /// since the archive expires and an unwanted pin is one click to undo. On the
    /// same record the newer side wins.
    static func takesCuration(
        of archived: ClipRow, local: ClipRow, carryingAll: Bool
    ) -> Bool {
        guard carryingAll else { return isNewer(archived, than: local) }
        return hasText(of: archived, in: local)
            && (isNewer(archived, than: local) || !isSameRecord(archived, local))
    }

    static func isSameRecord(_ archived: ClipRow, _ local: ClipRow) -> Bool {
        canonicalID(archived.id) == canonicalID(local.id)
            || restoredIDs(for: archived.id).contains(local.id)
    }

    /// Archived clips, by canonical ID, whose pin or board stayed out because the
    /// clip here kept its own. Read after the merge wrote everything else.
    static func clipsMissingCuration(
        _ clips: [ClipRow], memberships: [BoardMembershipRow], keptClipIDMap: [String: String],
        boardIDMap: [String: String], in db: Database
    ) throws -> Set<String> {
        var missing: Set<String> = []
        for row in clips where row.isPinned {
            let clipID = canonicalID(row.id)
            guard let local = keptClipIDMap[clipID] else { continue }
            let isPinned = try Bool.fetchOne(
                db, sql: "SELECT isPinned FROM clip WHERE id = ?", arguments: [local])
            if isPinned != true { missing.insert(clipID) }
        }
        for membership in memberships {
            let clipID = canonicalID(membership.clipID)
            guard let local = keptClipIDMap[clipID],
                let board = boardIDMap[canonicalID(membership.boardID)]
            else { continue }
            let isMember =
                try Bool.fetchOne(
                    db,
                    sql:
                        "SELECT EXISTS (SELECT 1 FROM clip_board WHERE clipID = ? AND boardID = ?)",
                    arguments: [local, board]) ?? false
            if !isMember { missing.insert(clipID) }
        }
        return missing
    }
}
