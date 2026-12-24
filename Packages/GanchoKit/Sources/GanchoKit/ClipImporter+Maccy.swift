import Foundation
import GRDB

extension ClipImporter {
    private static let maccyPlainTextType = "public.utf8-plain-text"
    private static let maccyFileOrImageTypes: Set<String> = [
        "public.file-url", "public.tiff", "public.png", "public.jpeg", "public.heic"
    ]
    /// How many characters of a clip Maccy keeps in a generated title; up to 2.7.0 it kept 1,001.
    private static let maccyGeneratedTitleLengths = [1_000, 1_001]

    static func readMaccyDocument(from database: Database) throws -> Document {
        let itemColumns = try maccyColumns(of: "ZHISTORYITEM", in: database)
        let contentColumns = try maccyColumns(of: "ZHISTORYITEMCONTENT", in: database)
        guard itemColumns.contains("Z_PK"), contentColumns.contains("ZITEM") else {
            return try readMaccyContentOnly(from: database)
        }
        return try readMaccyItems(from: database, itemColumns: itemColumns)
    }

    private static func maccyColumns(
        of table: String, in database: Database
    ) throws -> Set<String> {
        try String.fetchSet(
            database, sql: "SELECT UPPER(name) FROM pragma_table_info(?)", arguments: [table])
    }

    private static func readMaccyItems(
        from database: Database, itemColumns: Set<String>
    ) throws -> Document {
        // A column missing from this Maccy version only loses its own metadata.
        func column(_ name: String) -> String {
            itemColumns.contains(name) ? "h.\(name)" : "NULL"
        }
        // The CASE keeps image and RTF blobs out of memory. Pins come first so a
        // newer unpinned copy of the same text is the one dropped as a duplicate.
        // Undated items stay oldest first, the order importing gives them dates in.
        let rows = try Row.fetchCursor(
            database,
            sql: """
                SELECT h.Z_PK AS item_pk,
                    COALESCE(\(column("ZPIN")), '') <> '' AS is_pinned,
                    \(column("ZTITLE")) AS title,
                    COALESCE(\(column("ZLASTCOPIEDAT")), \(column("ZFIRSTCOPIEDAT"))) AS copied_at,
                    c.ZTYPE AS type,
                    CASE WHEN c.ZTYPE = ? THEN c.ZVALUE END AS plain_text
                FROM ZHISTORYITEM h
                LEFT JOIN ZHISTORYITEMCONTENT c ON c.ZITEM = h.Z_PK
                ORDER BY is_pinned DESC, copied_at DESC, item_pk, c.rowid
                """,
            arguments: [maccyPlainTextType])

        var document = Document(candidates: [])
        var current: MaccyItem?
        while let row = try rows.next() {
            try Task.checkCancellation()
            let key: DatabaseValue = row["item_pk"]
            if current?.key != key {
                current?.append(to: &document)
                current = MaccyItem(key: key, row: row)
            }
            current?.readContent(row)
        }
        current?.append(to: &document)
        return document
    }

    /// Databases without the item table carry text but no pins, titles or dates.
    private static func readMaccyContentOnly(from database: Database) throws -> Document {
        let total =
            try Int.fetchOne(
                database,
                sql: "SELECT COUNT(*) FROM ZHISTORYITEMCONTENT WHERE ZVALUE IS NOT NULL"
            ) ?? 0
        let values = try DatabaseValue.fetchAll(
            database,
            sql: "SELECT ZVALUE FROM ZHISTORYITEMCONTENT WHERE ZTYPE = ? AND ZVALUE IS NOT NULL",
            arguments: [maccyPlainTextType])
        let candidates = values.compactMap(maccyText).map { Candidate(text: $0) }
        return Document(
            candidates: candidates,
            unsupportedCount: max(0, total - candidates.count))
    }

    private static func maccyText(_ value: DatabaseValue) -> String? {
        guard var text = String.fromDatabaseValue(value) else { return nil }
        // Some apps copy the C string terminator along with the text.
        while text.unicodeScalars.last == "\0" { text.unicodeScalars.removeLast() }
        guard !text.utf8.contains(0),
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    /// Maccy fills every title from the clip itself; only one the user typed is worth keeping.
    private static func maccyCustomTitle(_ title: String?, for texts: [String]) -> String? {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        let comparable = comparableMaccyTitle(title)
        let isGenerated = texts.contains { text in
            comparable == comparableMaccyTitle(text)
                || maccyGeneratedTitleLengths.contains {
                    comparable == comparableMaccyTitle(String(text.prefix($0)))
                }
        }
        return comparable.isEmpty || isGenerated ? nil : title
    }

    /// Undoes Maccy's "show special symbols" substitutions so both sides compare equal.
    private static func comparableMaccyTitle(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\u{FFFC}": continue
            case "·": scalars.append(" ")
            case "⏎": scalars.append("\n")
            case "⇥": scalars.append("\t")
            default: scalars.append(scalar)
            }
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct MaccyItem {
        let key: DatabaseValue
        private let isPinned: Bool
        private let title: String?
        private let copiedAt: Date?
        /// Maccy merges a copy of several pasteboard items into one, with a row for each text.
        private var texts: [String] = []
        private var hasFileOrImage = false

        init(key: DatabaseValue, row: Row) {
            self.key = key
            isPinned = row["is_pinned"]
            title = String.fromDatabaseValue(row["title"])
            copiedAt = Double.fromDatabaseValue(row["copied_at"])
                .flatMap { $0 > 0 ? Date(timeIntervalSinceReferenceDate: $0) : nil }
        }

        mutating func readContent(_ row: Row) {
            guard let type = String.fromDatabaseValue(row["type"]) else { return }
            if maccyFileOrImageTypes.contains(type) { hasFileOrImage = true }
            if let text = maccyText(row["plain_text"]), !texts.contains(text) { texts.append(text) }
        }

        func append(to document: inout Document) {
            guard !texts.isEmpty else {
                document.unsupportedCount += 1
                return
            }
            // File and image clips are titled with their path or recognized text.
            let title = hasFileOrImage ? nil : maccyCustomTitle(title, for: texts)
            document.candidates += texts.map {
                Candidate(text: $0, title: title, isPinned: isPinned, copiedAt: copiedAt)
            }
        }
    }
}
