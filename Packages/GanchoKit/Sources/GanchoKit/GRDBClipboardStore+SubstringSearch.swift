import Foundation
import GRDB

extension GRDBClipboardStore {
    /// Caps how many filtered recent rows a sparse fuzzy search scans for
    /// mid-word matches so worst-case latency stays bounded on encrypted stores.
    static let substringScanCeiling = 500

    /// Caps characters of `contentText` copied from SQLite per scanned row.
    static let substringHaystackLimit = 100_000

    private static let hydrationChunkSize = 500

    private struct SearchToken {
        let raw: String
        /// Lowercased ASCII bytes when `raw` is pure ASCII; nil otherwise.
        let lowerASCIIBytes: [UInt8]?

        init(_ raw: String) {
            self.raw = raw
            if raw.utf8.allSatisfy({ $0 < 0x80 }) {
                self.lowerASCIIBytes = raw.utf8.map(foldASCII)
            } else {
                self.lowerASCIIBytes = nil
            }
        }
    }

    static func ftsSearch(
        _ query: ClipSearchQuery, match: String, limit: Int, in db: Database
    ) throws -> [ClipItem] {
        var sql = """
            SELECT \(ClipRow.metadataSelectionSQL) FROM clip
            JOIN clip_fts ON clip_fts.rowid = clip.rowid
            WHERE clip_fts MATCH ? AND clip.isArchived = 0
            """
        var arguments: [any DatabaseValueConvertible] = [match]
        appendFilters(for: query, to: &sql, arguments: &arguments)
        sql += " ORDER BY bm25(clip_fts) LIMIT ?"
        arguments.append(limit)
        let ftsRows = try ClipRow.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
        var items = ftsRows.map(\.item)
        if query.mode == .fuzzy, query.allowsSubstringFallback, ftsRows.count < limit {
            items += try substringFallback(
                query, excluding: Set(ftsRows.map(\.id)), limit: limit - ftsRows.count, in: db)
        }
        return items
    }

    static func substringFallback(
        _ query: ClipSearchQuery,
        excluding excludedIDs: Set<String>,
        limit: Int,
        in db: Database
    ) throws -> [ClipItem] {
        let rawTokens = query.searchTokens()
        guard limit > 0, query.mode == .fuzzy, query.allowsSubstringFallback,
            query.shouldRunSubstringFallback(tokens: rawTokens)
        else { return [] }

        let tokens = rawTokens.map(SearchToken.init)
        let (sql, arguments) = substringScanSQL(for: query)
        var matchedIDs: [String] = []
        let cursor = try Row.fetchCursor(db, sql: sql, arguments: arguments)
        while let row = try cursor.next(), matchedIDs.count < limit {
            let rowID: String = row["id"]
            if excludedIDs.contains(rowID) { continue }
            if matchesAllTokens(tokens, row: row, query: query) {
                matchedIDs.append(rowID)
            }
        }
        return try hydrateClips(ids: matchedIDs, in: db)
    }

    static func substringFallbackCount(
        for query: ClipSearchQuery, ftsMatch: String, in db: Database
    ) throws -> Int {
        let rawTokens = query.searchTokens()
        guard query.mode == .fuzzy, query.allowsSubstringFallback,
            query.shouldRunSubstringFallback(tokens: rawTokens)
        else { return 0 }

        let tokens = rawTokens.map(SearchToken.init)
        let (sql, arguments) = substringCountSQL(for: query, ftsMatch: ftsMatch)
        var total = 0
        let cursor = try Row.fetchCursor(db, sql: sql, arguments: arguments)
        while let row = try cursor.next() {
            if matchesAllTokens(tokens, row: row, query: query) {
                total += 1
            }
        }
        return total
    }

    private static func substringScanSQL(
        for query: ClipSearchQuery
    ) -> (String, StatementArguments) {
        var arguments: [any DatabaseValueConvertible] = []
        let projection: String
        if query.metadataOnly {
            projection = "clip.id, clip.title, clip.preview"
        } else if query.bodyOnly {
            projection = "clip.id, substr(clip.contentText, 1, ?) AS bodyPrefix"
            arguments.append(substringHaystackLimit)
        } else {
            projection =
                "clip.id, clip.title, clip.preview, substr(clip.contentText, 1, ?) AS bodyPrefix"
            arguments.append(substringHaystackLimit)
        }

        // Unary `+` keeps SQLite from picking a partial `isArchived = 0` index
        // with a temp B-tree sort instead of walking `createdAt` newest-first.
        var sql = "SELECT \(projection) FROM clip WHERE +clip.isArchived = 0"
        appendFilters(for: query, to: &sql, arguments: &arguments)
        sql += " ORDER BY clip.createdAt DESC, clip.id DESC LIMIT ?"
        arguments.append(substringScanCeiling)
        return (sql, StatementArguments(arguments))
    }

    private static func substringCountSQL(
        for query: ClipSearchQuery, ftsMatch: String
    ) -> (String, StatementArguments) {
        var arguments: [any DatabaseValueConvertible] = []
        let inner: String
        let outer: String
        if query.metadataOnly {
            inner = "clip.rowid AS clipRowID, clip.title AS title, clip.preview AS preview"
            outer = "title, preview"
        } else if query.bodyOnly {
            inner = "clip.rowid AS clipRowID, substr(clip.contentText, 1, ?) AS bodyPrefix"
            outer = "bodyPrefix"
            arguments.append(substringHaystackLimit)
        } else {
            inner =
                "clip.rowid AS clipRowID, clip.title AS title, clip.preview AS preview, "
                + "substr(clip.contentText, 1, ?) AS bodyPrefix"
            outer = "title, preview, bodyPrefix"
            arguments.append(substringHaystackLimit)
        }

        var innerWhere = "+clip.isArchived = 0"
        appendFilters(for: query, to: &innerWhere, arguments: &arguments)
        arguments.append(substringScanCeiling)
        arguments.append(ftsMatch)

        let sql = """
            SELECT \(outer)
            FROM (
                SELECT \(inner)
                FROM clip
                WHERE \(innerWhere)
                ORDER BY clip.createdAt DESC, clip.id DESC
                LIMIT ?
            )
            WHERE clipRowID NOT IN (SELECT rowid FROM clip_fts WHERE clip_fts MATCH ?)
            """
        return (sql, StatementArguments(arguments))
    }

    private static func matchesAllTokens(
        _ tokens: [SearchToken], row: Row, query: ClipSearchQuery
    ) -> Bool {
        let title: String? = query.bodyOnly ? nil : row["title"]
        let preview: String? = query.bodyOnly ? nil : row["preview"]
        var loadedBody = false
        var bodyPrefix: String?
        for token in tokens {
            if let title, tokenMatches(token, in: title) { continue }
            if let preview, tokenMatches(token, in: preview) { continue }
            guard !query.metadataOnly else { return false }
            if !loadedBody {
                bodyPrefix = row["bodyPrefix"]
                loadedBody = true
            }
            guard let bodyPrefix, tokenMatches(token, in: bodyPrefix) else { return false }
        }
        return true
    }

    private static func tokenMatches(_ token: SearchToken, in text: String) -> Bool {
        if let needle = token.lowerASCIIBytes,
            let fast = pureASCIICaseInsensitiveContains(text, needle: needle)
        {
            return fast
        }
        return text.range(of: token.raw, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Exact match for `[.caseInsensitive, .diacriticInsensitive]` when both
    /// token and haystack are pure ASCII; returns `nil` if any non-ASCII byte
    /// is present so the caller falls back to Foundation's Unicode folding.
    /// Uses plain index loops so Debug builds stay responsive on large scans.
    private static func pureASCIICaseInsensitiveContains(
        _ haystack: String, needle: [UInt8]
    ) -> Bool? {
        guard !needle.isEmpty else { return true }
        return haystack.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let count = buf.count
            let needleCount = needle.count
            var idx = 0
            while idx < count {
                if buf[idx] >= 0x80 { return nil }
                idx &+= 1
            }
            guard needleCount <= count else { return false }
            return containsLowerASCIINeedle(buf, count: count, needle: needle)
        }.flatMap { $0 }
    }

    private static func containsLowerASCIINeedle(
        _ buf: UnsafeBufferPointer<UInt8>, count: Int, needle: [UInt8]
    ) -> Bool {
        let needleCount = needle.count
        let first = needle[0]
        let limit = count &- needleCount
        var start = 0
        while start <= limit {
            let byte = buf[start]
            let folded = (byte >= 65 && byte <= 90) ? byte &+ 32 : byte
            if folded == first {
                var offset = 1
                while offset < needleCount {
                    let next = buf[start &+ offset]
                    let nextFolded = (next >= 65 && next <= 90) ? next &+ 32 : next
                    if nextFolded != needle[offset] { break }
                    offset &+= 1
                }
                if offset == needleCount { return true }
            }
            start &+= 1
        }
        return false
    }

    private static func foldASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 65 && byte <= 90) ? byte &+ 32 : byte
    }

    private static func hydrateClips(ids: [String], in db: Database) throws -> [ClipItem] {
        guard !ids.isEmpty else { return [] }
        var hydrated: [String: ClipRow] = [:]
        hydrated.reserveCapacity(ids.count)
        for start in stride(from: 0, to: ids.count, by: hydrationChunkSize) {
            let chunk = Array(ids[start..<min(start + hydrationChunkSize, ids.count)])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let sql =
                "SELECT \(ClipRow.metadataSelectionSQL) FROM clip "
                + "WHERE clip.id IN (\(placeholders))"
            for row in try ClipRow.fetchAll(db, sql: sql, arguments: StatementArguments(chunk)) {
                hydrated[row.id] = row
            }
        }
        return ids.compactMap { hydrated[$0]?.item }
    }
}
