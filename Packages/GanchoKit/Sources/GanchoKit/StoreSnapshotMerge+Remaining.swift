import Foundation
import GRDB

extension StoreSnapshotMerge {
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
            if try !isMember(local, of: board, in: db) { missing.insert(clipID) }
        }
        return missing
    }

    /// Whether merging this archive would change `store`, without writing. Each
    /// clip is compared alone: until one adds something, the store stays as it is.
    /// A doubt counts as yes, so only a fully examined archive answers no.
    static func addsAnything(
        clips: [ClipRow], boards: [BoardArchiveRow], memberships: [BoardMembershipRow],
        definitions: SavedDefinitions, to store: GRDBClipboardStore
    ) async throws -> Bool {
        let sharedBlobs = try await store.writer.read { db -> Set<String>? in
            let preexisting = try PreexistingBoards(in: db)
            let matchedBoards = matchedBoardIDs(for: boards, in: preexisting)
            guard boards.allSatisfy({ matchedBoards[canonicalID($0.id)] != nil }),
                !namesAStub(boards, matchedBoards: matchedBoards, in: preexisting),
                try lacksNothing(of: definitions, movingBoards: matchedBoards, in: db)
            else { return nil }

            let usedKeywords = try usedKeywords(in: db)
            var curated: [String: String] = [:]
            var blobs: Set<String> = []
            for row in clips {
                try Task.checkCancellation()
                guard let local = try findExistingDuplicate(for: row, in: db),
                    missingBlob(of: local, from: row) == nil,
                    addingEdits(
                        of: row, to: local, isInserted: false, usedKeywords: usedKeywords) == local
                else { return nil }
                if let hash = row.contentBlobHash, hash == local.contentBlobHash {
                    blobs.insert(hash)
                }
                guard takesCuration(of: row, local: local, carryingAll: true) else { continue }
                if row.isPinned, !local.isPinned { return nil }
                curated[canonicalID(row.id)] = local.id
            }
            for membership in memberships {
                guard let local = curated[canonicalID(membership.clipID)],
                    let board = matchedBoards[canonicalID(membership.boardID)]
                else { continue }
                if try !isMember(local, of: board, in: db) { return nil }
            }
            return blobs
        }
        guard let sharedBlobs else { return true }
        // Merging also replaces an image here that no longer opens.
        let target = store.blobsForMaintenance
        for hash in sharedBlobs {
            try Task.checkCancellation()
            if target.verifiedPlaintext(for: hash) == nil { return true }
        }
        return false
    }

    private static func isMember(
        _ clipID: String, of boardID: String, in db: Database
    ) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM clip_board WHERE clipID = ? AND boardID = ?)",
            arguments: [clipID, boardID]) ?? false
    }

    /// Whether an unnamed board here would take an archived look.
    private static func namesAStub(
        _ boards: [BoardArchiveRow], matchedBoards: [String: String],
        in preexisting: PreexistingBoards
    ) -> Bool {
        boards.contains { board in
            guard let match = matchedBoards[canonicalID(board.id)],
                let local = preexisting.byID[canonicalID(match)], local.name.isEmpty
            else { return false }
            return board.name != local.name || board.sfSymbol != local.sfSymbol
                || board.colorHex != local.colorHex || board.emoji != local.emoji
        }
    }

    private static func lacksNothing(
        of definitions: SavedDefinitions, movingBoards boards: [String: String], in db: Database
    ) throws -> Bool {
        try definitions.filters(movingBoards: boards).allSatisfy {
            try unsaved($0, in: "saved_filter", of: db) == nil
        }
            && definitions.recipes.allSatisfy {
                try unsaved($0, in: "text_recipe", of: db) == nil
            }
    }
}
