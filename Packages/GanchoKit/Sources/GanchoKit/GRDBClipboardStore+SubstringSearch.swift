import Foundation
import GRDB

extension GRDBClipboardStore {
    /// A mid-word scan considers only this many of the newest clips in the whole
    /// history, whatever the filters, so a narrow filter cannot walk all of it.
    static let substringRecentLimit = 10_000

    /// It reads the text of at most this many of those that pass the filters.
    static let substringScanCeiling = 2_000

    /// Text bytes one scan may match against before it stops.
    static let substringScanByteBudget = 1_000_000

    /// Characters of `contentText` matched per clip.
    static let substringHaystackLimit = 100_000

    /// Clips holding every token of a fuzzy query anywhere in their words, newest
    /// first, without the ones `match` already finds. Best effort, like regex
    /// search. Protected clips never qualify: part of a secret must not reveal it.
    static func substringMatches(
        _ query: ClipSearchQuery, excluding match: String, limit: Int, in db: Database
    ) throws -> [ClipItem] {
        guard limit > 0, let tokens = query.substringTokens else { return [] }
        var scoped = query
        scoped.excludesSensitive = true
        let unmasked = ClipContentKind.unmaskedKinds
        scoped.kinds =
            query.kinds.flatMap { $0.isEmpty ? nil : $0.intersection(unmasked) } ?? unmasked
        guard scoped.kinds?.isEmpty == false else { return [] }

        // Ids first: sorting a large board together with its bodies reads them all.
        var sql = """
            SELECT clip.rowid
            FROM (SELECT rowid AS id FROM clip ORDER BY createdAt DESC LIMIT ?) AS recent
            CROSS JOIN clip ON clip.rowid = recent.id
            WHERE clip.isArchived = 0
            AND clip.rowid NOT IN (SELECT rowid FROM clip_fts WHERE clip_fts MATCH ?)
            """
        var arguments: [any DatabaseValueConvertible] = [substringRecentLimit, match]
        appendFilters(for: scoped, to: &sql, arguments: &arguments)
        sql += " ORDER BY clip.createdAt DESC LIMIT ?"
        arguments.append(substringScanCeiling)
        let rowIDs = try Int64.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))

        let body =
            query.metadataOnly
            ? "NULL" : "substr(clip.contentText, 1, \(substringHaystackLimit))"
        let statement = try db.makeStatement(
            sql: "SELECT \(ClipRow.metadataSelectionSQL), \(body) AS body FROM clip WHERE rowid = ?"
        )
        var matches: [ClipItem] = []
        var scannedBytes = 0
        for rowID in rowIDs {
            guard matches.count < limit, scannedBytes < substringScanByteBudget else { break }
            guard let row = try Row.fetchOne(statement, arguments: [rowID]) else { continue }
            let metadata: [String] = query.bodyOnly ? [] : [row["title"], row["preview"]]
            let fields = metadata + [row["body"] ?? ""]
            scannedBytes += fields.reduce(0) { $0 + $1.utf8.count }
            // NSString's search is over 20 times faster than String's here.
            let haystacks = fields.map { $0 as NSString }
            let matchesAll = tokens.allSatisfy { token in
                haystacks.contains {
                    $0.range(of: token, options: [.caseInsensitive, .diacriticInsensitive])
                        .location != NSNotFound
                }
            }
            if matchesAll { matches.append(try ClipRow(row: row).item) }
        }
        return matches
    }
}
