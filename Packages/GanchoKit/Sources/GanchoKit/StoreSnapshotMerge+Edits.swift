import Foundation
import GRDB

extension StoreSnapshotMerge {
    /// `local` with the title and the snippet the archived clip adds. A value it
    /// already has stays, and a secret, another text or a newer local clip takes
    /// nothing. `usedKeywords` belong to other snippets already here.
    static func addingEdits(
        of archived: ClipRow, to local: ClipRow, isInserted: Bool,
        usedKeywords: Set<String> = []
    ) -> ClipRow {
        // Portable archives drop fractions of a second, so the same second is a tie.
        let localSecond = Date(
            timeIntervalSinceReferenceDate:
                local.updatedAt.timeIntervalSinceReferenceDate.rounded(.down))
        guard !archived.isSensitive, !local.isSensitive, hasText(of: archived, in: local),
            isInserted || localSecond <= archived.updatedAt
        else { return local }
        var merged = local
        if local.title.isEmpty { merged.title = archived.title }
        guard archived.isSnippet else { return merged }
        if !local.isSnippet || local.keyword == nil {
            merged.keyword = (local.keyword ?? archived.keyword).flatMap {
                usedKeywords.contains($0.lowercased()) ? nil : $0
            }
        }
        if !local.isSnippet {
            merged.isSnippet = true
            merged.isLiteralText = literalText(of: archived)
        }
        return merged
    }

    /// Whether `local` has the text and title of the archived clip and, for a
    /// snippet, its status and keyword. Nothing marks a generated title, so any
    /// other title counts as an edit.
    static func holdsEdits(of archived: ClipRow, in local: ClipRow) -> Bool {
        hasText(of: archived, in: local)
            && (archived.title.isEmpty || archived.title == local.title)
            && (!archived.isSnippet
                || local.isSnippet
                    && (archived.keyword?.isEmpty ?? true || archived.keyword == local.keyword))
    }

    /// Keywords of the snippets in the store, folded.
    static func usedKeywords(in db: Database) throws -> Set<String> {
        Set(
            try String.fetchAll(
                db, sql: "SELECT keyword FROM clip WHERE isSnippet = 1 AND keyword != ''"
            ).map { $0.lowercased() })
    }

    /// An older archive gets the default its own store got on upgrade.
    static func literalText(of row: ClipRow) -> Bool {
        row.isLiteralText
            ?? (row.isSnippet
                && GanchoDatabaseMigrator.predatesBraceEscapes(row.contentText ?? ""))
    }

    /// Editing a clip keeps its content hash, so the text decides. An image's text
    /// was only recognized in it.
    static func hasText(of archived: ClipRow, in local: ClipRow) -> Bool {
        archived.kind == ClipContentKind.image.rawValue
            || archived.contentText == nil || archived.contentText == local.contentText
    }

    /// Adds the archived edits to a clip already here. False when part of them
    /// stays only in the archive.
    static func addEdits(
        of archived: ClipRow, to local: ClipRow, isInserted: Bool,
        usedKeywords: inout Set<String>, in db: Database
    ) throws -> Bool {
        let merged = addingEdits(
            of: archived, to: local, isInserted: isInserted, usedKeywords: usedKeywords)
        if merged != local {
            try db.execute(
                sql: """
                    UPDATE clip SET isSnippet = ?, isLiteralText = ?, keyword = ?, title = ?,
                        isArchived = 0
                    WHERE id = ?
                    """,
                arguments: [
                    merged.isSnippet, merged.isLiteralText, merged.keyword, merged.title, local.id
                ])
            if merged.isSnippet, let keyword = merged.keyword, !keyword.isEmpty {
                usedKeywords.insert(keyword.lowercased())
            }
            // Only the title syncs.
            if merged.title != local.title {
                try queueUpload(
                    local.id, mark: UploadMark.pending, isInserted: isInserted, in: db)
            }
        }
        return holdsEdits(of: archived, in: merged)
    }
}
