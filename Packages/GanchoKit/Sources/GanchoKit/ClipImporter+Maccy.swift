import Foundation
import GRDB

extension ClipImporter {
    private static let maccyFileOrImageTypes: Set<String> = [
        "public.file-url",
        "public.tiff",
        "public.png",
        "public.jpeg",
        "public.image",
        "public.heic"
    ]

    static func readMaccyDocument(from database: Database, now: Date = .now) throws -> Document {
        let itemColumns = try tableColumns("ZHISTORYITEM", in: database)
        let contentColumns = try tableColumns("ZHISTORYITEMCONTENT", in: database)

        if itemColumns.contains("Z_PK"),
            contentColumns.contains("ZITEM"),
            contentColumns.contains("ZTYPE"),
            contentColumns.contains("ZVALUE")
        {
            return try readJoinedMaccy(
                from: database,
                itemColumns: itemColumns,
                contentColumns: contentColumns,
                now: now)
        }
        return try readLegacyMaccy(from: database)
    }

    private static func tableColumns(_ table: String, in database: Database) throws -> Set<String> {
        let names = try String.fetchAll(
            database,
            sql: "SELECT name FROM pragma_table_info('\(table)')")
        return Set(names.map { $0.uppercased() })
    }

    private struct MaccyJoinedSchema {
        let hasPin: Bool
        let hasTitle: Bool
        let hasLastCopiedAt: Bool
        let hasFirstCopiedAt: Bool
        let contentHasPK: Bool

        init(itemColumns: Set<String>, contentColumns: Set<String>) {
            hasPin = itemColumns.contains("ZPIN")
            hasTitle = itemColumns.contains("ZTITLE")
            hasLastCopiedAt = itemColumns.contains("ZLASTCOPIEDAT")
            hasFirstCopiedAt = itemColumns.contains("ZFIRSTCOPIEDAT")
            contentHasPK = contentColumns.contains("Z_PK")
        }
    }

    private static func readJoinedMaccy(
        from database: Database,
        itemColumns: Set<String>,
        contentColumns: Set<String>,
        now: Date
    ) throws -> Document {
        let schema = MaccyJoinedSchema(itemColumns: itemColumns, contentColumns: contentColumns)
        let sql = joinedMaccySQL(schema: schema)

        var candidates: [Candidate] = []
        var unsupportedCount = 0
        var current: MaccyItemAccumulator?

        func flushCurrent() {
            guard let item = current else { return }
            if let candidate = item.makeCandidate() {
                candidates.append(candidate)
            } else {
                unsupportedCount += 1
            }
            current = nil
        }

        let cursor = try Row.fetchCursor(database, sql: sql)
        while let row = try cursor.next() {
            try Task.checkCancellation()
            let itemPK: Int64 = row["item_pk"]
            if current?.pk != itemPK {
                flushCurrent()
                current = makeAccumulator(pk: itemPK, row: row, schema: schema, now: now)
            }
            let contentType: String? = row["content_type"]
            current?.observe(contentType: contentType, plainValue: row["plain_value"])
        }
        flushCurrent()

        return Document(candidates: candidates, unsupportedCount: unsupportedCount)
    }

    private static func joinedMaccySQL(schema: MaccyJoinedSchema) -> String {
        // Gate ZVALUE behind a CASE expression so large image/RTF blobs are
        // never pulled from SQLite just to inspect content types.
        var selectColumns = [
            "h.Z_PK AS item_pk",
            "c.ZTYPE AS content_type",
            "CASE WHEN c.ZTYPE = 'public.utf8-plain-text' THEN c.ZVALUE END AS plain_value"
        ]
        if schema.hasPin { selectColumns.append("h.ZPIN AS item_pin") }
        if schema.hasTitle { selectColumns.append("h.ZTITLE AS item_title") }
        if schema.hasLastCopiedAt { selectColumns.append("h.ZLASTCOPIEDAT AS item_last_copied_at") }
        if schema.hasFirstCopiedAt {
            selectColumns.append("h.ZFIRSTCOPIEDAT AS item_first_copied_at")
        }

        var orderColumns: [String] = []
        if schema.hasLastCopiedAt, schema.hasFirstCopiedAt {
            orderColumns.append("COALESCE(h.ZLASTCOPIEDAT, h.ZFIRSTCOPIEDAT) DESC")
        } else if schema.hasLastCopiedAt {
            orderColumns.append("h.ZLASTCOPIEDAT DESC")
        } else if schema.hasFirstCopiedAt {
            orderColumns.append("h.ZFIRSTCOPIEDAT DESC")
        }
        orderColumns.append("h.Z_PK DESC")
        orderColumns.append(schema.contentHasPK ? "c.Z_PK ASC" : "c.rowid ASC")

        return """
            SELECT \(selectColumns.joined(separator: ", "))
            FROM ZHISTORYITEM h
            LEFT JOIN ZHISTORYITEMCONTENT c ON c.ZITEM = h.Z_PK
            ORDER BY \(orderColumns.joined(separator: ", "))
            """
    }

    private static func makeAccumulator(
        pk: Int64,
        row: Row,
        schema: MaccyJoinedSchema,
        now: Date
    ) -> MaccyItemAccumulator {
        let isPinned = schema.hasPin ? decodeMaccyPin(row["item_pin"]) : false
        let rawTitle: String? = schema.hasTitle ? row["item_title"] : nil
        let lastDate =
            schema.hasLastCopiedAt ? decodeMaccyDate(row["item_last_copied_at"], now: now) : nil
        let firstDate =
            schema.hasFirstCopiedAt ? decodeMaccyDate(row["item_first_copied_at"], now: now) : nil
        return MaccyItemAccumulator(
            pk: pk,
            isPinned: isPinned,
            rawTitle: rawTitle,
            copiedAt: lastDate ?? firstDate)
    }

    private static func readLegacyMaccy(from database: Database) throws -> Document {
        let total =
            try Int.fetchOne(
                database,
                sql: "SELECT COUNT(*) FROM ZHISTORYITEMCONTENT WHERE ZVALUE IS NOT NULL"
            ) ?? 0
        var candidates: [Candidate] = []
        let cursor = try Row.fetchCursor(
            database,
            sql: """
                SELECT ZVALUE AS plain_value FROM ZHISTORYITEMCONTENT
                WHERE ZTYPE = 'public.utf8-plain-text' AND ZVALUE IS NOT NULL
                """)
        while let row = try cursor.next() {
            try Task.checkCancellation()
            if let text = decodeMaccyPlainText(row["plain_value"]) {
                candidates.append(Candidate(text: text))
            }
        }
        return Document(
            candidates: candidates,
            unsupportedCount: max(0, total - candidates.count))
    }

    fileprivate static func decodeMaccyPlainText(_ value: DatabaseValue) -> String? {
        let decoded: String
        switch value.storage {
        case .blob(let data):
            guard !data.isEmpty, !data.contains(0),
                let text = String(data: data, encoding: .utf8)
            else { return nil }
            decoded = text
        case .string(let text):
            guard !text.isEmpty, !text.utf8.contains(0) else { return nil }
            decoded = text
        default:
            return nil
        }
        guard !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return decoded
    }

    private static func decodeMaccyPin(_ value: DatabaseValue) -> Bool {
        switch value.storage {
        case .string(let text):
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .int64(let number):
            number != 0
        case .double(let number):
            number.isFinite && number != 0
        default:
            false
        }
    }

    private static func decodeMaccyDate(_ value: DatabaseValue, now: Date) -> Date? {
        let raw: Double
        switch value.storage {
        case .double(let number): raw = number
        case .int64(let number): raw = Double(number)
        default: return nil
        }
        guard raw.isFinite else { return nil }
        let date = Date(timeIntervalSinceReferenceDate: raw)
        guard date >= minValidCopiedAt, date <= now else { return nil }
        return date
    }

    fileprivate static func resolveMaccyTitle(
        rawTitle: String?,
        plainText: String,
        hasFileOrImageContent: Bool
    ) -> String? {
        // Maccy auto-populates ZTITLE from file paths or image OCR text when an
        // item carries file-URL or image flavors; do not import those as custom titles.
        guard !hasFileOrImageContent, let rawTitle else { return nil }
        let trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return nil }
        if matchesMaccyAutoGeneratedTitle(
            rawTitle: rawTitle, trimmedTitle: trimmedTitle, plainText: plainText)
        {
            return nil
        }
        return trimmedTitle
    }

    private static func matchesMaccyAutoGeneratedTitle(
        rawTitle: String,
        trimmedTitle: String,
        plainText: String
    ) -> Bool {
        if trimmedTitle == plainText.trimmingCharacters(in: .whitespacesAndNewlines) {
            return true
        }
        let shortened = String(plainText.prefix(1_000))
        let sanitized = removingScalarsUnsafeForTitleLayout(shortened)
        var bases = [shortened]
        if sanitized != shortened { bases.append(sanitized) }
        if plainText.count > 1_000 {
            bases.append(plainText)
            let sanitizedFull = removingScalarsUnsafeForTitleLayout(plainText)
            if sanitizedFull != plainText { bases.append(sanitizedFull) }
        }
        for base in bases {
            if trimmedTitle == base.trimmingCharacters(in: .whitespacesAndNewlines) {
                return true
            }
            let special = maccySpecialSymbolTitle(base)
            if rawTitle == special
                || trimmedTitle == special.trimmingCharacters(in: .whitespacesAndNewlines)
            {
                return true
            }
        }
        return false
    }

    private static func removingScalarsUnsafeForTitleLayout(_ text: String) -> String {
        guard text.unicodeScalars.contains("\u{FFFC}") else { return text }
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where scalar != "\u{FFFC}" {
            scalars.append(scalar)
        }
        return String(scalars)
    }

    private static func maccySpecialSymbolTitle(_ text: String) -> String {
        var result = text
        let leadingSpaces = result.prefix { $0 == " " }.count
        if leadingSpaces > 0 {
            result = String(repeating: "·", count: leadingSpaces) + result.dropFirst(leadingSpaces)
        }
        let trailingSpaces = result.reversed().prefix { $0 == " " }.count
        if trailingSpaces > 0 {
            result =
                String(result.dropLast(trailingSpaces))
                + String(repeating: "·", count: trailingSpaces)
        }
        return
            result
            .replacingOccurrences(of: "\n", with: "⏎")
            .replacingOccurrences(of: "\t", with: "⇥")
    }

    private struct MaccyItemAccumulator {
        let pk: Int64
        let isPinned: Bool
        let rawTitle: String?
        let copiedAt: Date?
        var plainText: String?
        var hasFileOrImageContent = false

        mutating func observe(contentType: String?, plainValue: DatabaseValue) {
            guard let contentType else { return }
            if ClipImporter.maccyFileOrImageTypes.contains(contentType) {
                hasFileOrImageContent = true
            }
            if contentType == "public.utf8-plain-text", plainText == nil {
                plainText = ClipImporter.decodeMaccyPlainText(plainValue)
            }
        }

        func makeCandidate() -> Candidate? {
            guard let plainText else { return nil }
            let title = ClipImporter.resolveMaccyTitle(
                rawTitle: rawTitle,
                plainText: plainText,
                hasFileOrImageContent: hasFileOrImageContent)
            return Candidate(
                text: plainText,
                title: title,
                isPinned: isPinned,
                copiedAt: copiedAt)
        }
    }
}
