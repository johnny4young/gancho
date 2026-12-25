import Foundation
import GRDB

extension StoreSnapshotMerge {
    /// `local` with what the archived snippet adds. A value it already has stays,
    /// and a secret, another body or a newer local clip takes nothing.
    static func addingSnippet(
        _ archived: ClipRow, to local: ClipRow, isInserted: Bool
    ) -> ClipRow {
        // Portable archives drop fractions of a second, so the same second is a tie.
        let localSecond = Date(
            timeIntervalSinceReferenceDate:
                local.updatedAt.timeIntervalSinceReferenceDate.rounded(.down))
        guard archived.isSnippet, !archived.isSensitive, !local.isSensitive,
            hasSameBody(archived, local), isInserted || localSecond <= archived.updatedAt
        else { return local }
        var merged = local
        if !local.isSnippet {
            merged.isSnippet = true
            merged.isLiteralText = literalText(of: archived)
        }
        merged.keyword = local.keyword ?? archived.keyword
        if local.title.isEmpty { merged.title = archived.title }
        return merged
    }

    /// Whether `local` has everything that makes the archived clip a snippet.
    static func holdsSnippet(_ archived: ClipRow, in local: ClipRow) -> Bool {
        guard archived.isSnippet else { return true }
        return local.isSnippet && hasSameBody(archived, local)
            && (archived.keyword == nil || archived.keyword == local.keyword)
            && (archived.title.isEmpty || archived.title == local.title)
    }

    /// An older archive gets the default its own store got on upgrade.
    static func literalText(of row: ClipRow) -> Bool {
        row.isLiteralText
            ?? (row.isSnippet
                && GanchoDatabaseMigrator.predatesBraceEscapes(row.contentText ?? ""))
    }

    /// Editing a snippet keeps its content hash, so the text decides. An image's
    /// text was only recognized in it.
    private static func hasSameBody(_ archived: ClipRow, _ local: ClipRow) -> Bool {
        archived.kind == local.kind
            && (archived.kind == ClipContentKind.image.rawValue
                || archived.contentText == local.contentText)
    }

    /// Adds the archived snippet to a clip already here. False when part of it
    /// stays only in the archive.
    static func addSnippet(
        _ archived: ClipRow, to local: ClipRow, isInserted: Bool, in db: Database
    ) throws -> Bool {
        let merged = addingSnippet(archived, to: local, isInserted: isInserted)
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
            // Only the title syncs.
            if merged.title != local.title {
                try queueUpload(
                    local.id, mark: UploadMark.pending, isInserted: isInserted, in: db)
            }
        }
        return holdsSnippet(archived, in: merged)
    }
}
