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
        /// KMP longest-prefix-suffix table precomputed once per ASCII token.
        let lps: [Int]

        init(_ raw: String) {
            self.raw = raw
            if raw.utf8.allSatisfy({ $0 < 0x80 }) {
                let bytes = raw.utf8.map(foldASCII)
                self.lowerASCIIBytes = bytes
                self.lps = computeKMPPrefixTable(bytes)
            } else {
                self.lowerASCIIBytes = nil
                self.lps = []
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
        let (sql, arguments) = substringScanSQL(for: query, idColumn: "clip.id AS id")
        var matchedIDs: [String] = []
        let cursor = try Row.fetchCursor(db, sql: sql, arguments: arguments)
        while matchedIDs.count < limit, let row = try cursor.next() {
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
        let (sql, arguments) = substringScanSQL(for: query, idColumn: "clip.rowid AS clipRowID")
        var matchedRowIDs: [Int64] = []
        var minRowID = Int64.max
        var maxRowID = Int64.min
        let cursor = try Row.fetchCursor(db, sql: sql, arguments: arguments)
        while let row = try cursor.next() {
            if matchesAllTokens(tokens, row: row, query: query) {
                let rowID: Int64 = row["clipRowID"]
                matchedRowIDs.append(rowID)
                if rowID < minRowID { minRowID = rowID }
                if rowID > maxRowID { maxRowID = rowID }
            }
        }
        guard !matchedRowIDs.isEmpty else { return 0 }

        // Bound FTS5 exclusion to the matched rowid span instead of materializing
        // every FTS hit with NOT IN or re-running FTS5 per row with NOT EXISTS.
        let ftsRowIDs = try Set(
            Int64.fetchAll(
                db,
                sql: """
                    SELECT rowid FROM clip_fts
                    WHERE clip_fts MATCH ? AND rowid >= ? AND rowid <= ?
                    """,
                arguments: [ftsMatch, minRowID, maxRowID]))
        return matchedRowIDs.reduce(into: 0) { count, rowID in
            if !ftsRowIDs.contains(rowID) { count += 1 }
        }
    }

    static func substringScanSQL(
        for query: ClipSearchQuery, idColumn: String
    ) -> (String, StatementArguments) {
        var arguments: [any DatabaseValueConvertible] = []
        let projection: String
        if query.metadataOnly {
            projection = "\(idColumn), clip.title, clip.preview"
        } else if query.bodyOnly {
            projection = "\(idColumn), substr(clip.contentText, 1, ?) AS bodyPrefix"
            arguments.append(substringHaystackLimit)
        } else {
            projection =
                "\(idColumn), clip.title, clip.preview, "
                + "substr(clip.contentText, 1, ?) AS bodyPrefix"
            arguments.append(substringHaystackLimit)
        }

        // Unary `+` keeps SQLite from picking a partial `isArchived = 0` index
        // with a temp B-tree sort when walking `createdAt`; omit it when
        // `sourceAppBundleID` can target `idx_clip_source_app`.
        let archivedPredicate =
            query.sourceAppBundleID == nil ? "+clip.isArchived = 0" : "clip.isArchived = 0"
        var sql = "SELECT \(projection) FROM clip WHERE \(archivedPredicate)"
        appendFilters(for: query, to: &sql, arguments: &arguments)
        sql += " ORDER BY clip.createdAt DESC, clip.id DESC LIMIT ?"
        arguments.append(substringScanCeiling)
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
            let fast = pureASCIICaseInsensitiveContains(text, needle: needle, lps: token.lps)
        {
            return fast
        }
        return text.range(of: token.raw, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Exact match for `[.caseInsensitive, .diacriticInsensitive]` when both
    /// token and haystack are pure ASCII; returns `nil` if any non-ASCII byte
    /// is present so the caller falls back to Foundation's Unicode folding.
    private static func pureASCIICaseInsensitiveContains(
        _ haystack: String, needle: [UInt8], lps: [Int]
    ) -> Bool? {
        guard !needle.isEmpty else { return true }
        return haystack.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let count = buf.count
            var idx = 0
            while idx < count {
                if buf[idx] >= 0x80 { return nil }
                idx &+= 1
            }
            return containsLowerASCIINeedle(buf, count: count, needle: needle, lps: lps)
        }.flatMap { $0 }
    }

    static func computeKMPPrefixTable(_ needle: [UInt8]) -> [Int] {
        var lps = Array(repeating: 0, count: needle.count)
        var length = 0
        var idx = 1
        while idx < needle.count {
            if needle[idx] == needle[length] {
                length &+= 1
                lps[idx] = length
                idx &+= 1
            } else if length > 0 {
                length = lps[length &- 1]
            } else {
                idx &+= 1
            }
        }
        return lps
    }

    static func containsLowerASCIINeedle(
        _ buf: UnsafeBufferPointer<UInt8>, count: Int, needle: [UInt8], lps: [Int]
    ) -> Bool {
        let needleCount = needle.count
        guard needleCount > 0, needleCount <= count else { return false }
        let firstLower = needle[0]
        let firstUpper = foldASCIIUpper(firstLower)
        var hayIdx = 0
        var patIdx = 0
        while hayIdx < count {
            if patIdx == 0 {
                guard
                    let match = findFirstASCII(
                        buf, from: hayIdx, count: count, lower: firstLower, upper: firstUpper)
                else { return false }
                hayIdx = match &+ 1
                patIdx = 1
                if needleCount == 1 { return true }
                continue
            }
            if foldASCII(buf[hayIdx]) == needle[patIdx] {
                hayIdx &+= 1
                patIdx &+= 1
                if patIdx == needleCount { return true }
            } else {
                patIdx = lps[patIdx &- 1]
            }
        }
        return false
    }

    private static func findFirstASCII(
        _ buf: UnsafeBufferPointer<UInt8>, from start: Int, count: Int, lower: UInt8, upper: UInt8
    ) -> Int? {
        var idx = start
        while idx < count {
            let raw = buf[idx]
            if raw == lower || raw == upper { return idx }
            idx &+= 1
        }
        return nil
    }

    private static func foldASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 65 && byte <= 90) ? byte &+ 32 : byte
    }

    private static func foldASCIIUpper(_ byte: UInt8) -> UInt8 {
        (byte >= 97 && byte <= 122) ? byte &- 32 : byte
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
