import Foundation

/// A history search request. `text` is raw user input — sanitization is the
/// store's job, never the caller's (reliability rule: no input may break
/// the query).
public struct ClipSearchQuery: Sendable, Equatable {
    public enum Mode: String, Sendable, Equatable, Codable, CaseIterable {
        /// Whole input as one phrase, in order.
        case exact
        /// Every token prefix-matches (type-to-search from the 1st key); a page
        /// with room left adds recent clips holding the tokens mid-word.
        case fuzzy
        /// Regular expression over content/preview (scan, not FTS).
        case regex
    }

    /// Callers that rerank or merge results ask for each group on its own, so a
    /// mid-word match never goes above a ranked one.
    public enum WordMatching: Sendable, Equatable {
        /// Ranked word starts, then mid-word matches in the room left.
        case startsThenInside
        case starts
        /// Only the clips that `starts` does not find.
        case inside
    }

    public var text: String
    public var mode: Mode
    /// Restrict to these kinds (nil = all).
    public var kinds: Set<ClipContentKind>?
    /// Restrict to one source app (bundle ID).
    public var sourceAppBundleID: String?
    /// Restrict by creation date.
    public var dateRange: ClosedRange<Date>?
    /// Restrict to clips created strictly before this instant.
    public var createdBefore: Date?
    /// Restrict to clips copied on this device (its stored name).
    public var deviceName: String?
    /// Restrict to clips that belong to this board (nil = any board).
    public var boardID: UUID?
    /// Restrict to pinned clips, independently of board membership.
    public var pinnedOnly: Bool
    /// Restrict to user-marked clips: pinned or assigned to at least one board.
    public var markedOnly: Bool
    /// Restrict to an explicit local id set (nil = any id). Used by curated
    /// context packs so unauthorized rows cannot consume the result limit.
    public var includedIDs: Set<UUID>?
    /// Veto detector-flagged rows in SQL rather than filtering them after the
    /// limit. Normal history search keeps its existing inclusive default.
    public var excludesSensitive: Bool
    /// Match only title and preview, never the stored body.
    public var metadataOnly: Bool
    /// Match only the stored body, never title or preview. Combined with
    /// `metadataOnly`, no field can match.
    public var bodyOnly: Bool
    /// Where in a word a fuzzy search may match.
    public var wordMatching: WordMatching

    public init(
        text: String,
        mode: Mode = .fuzzy,
        kinds: Set<ClipContentKind>? = nil,
        sourceAppBundleID: String? = nil,
        dateRange: ClosedRange<Date>? = nil,
        createdBefore: Date? = nil,
        deviceName: String? = nil,
        boardID: UUID? = nil,
        markedOnly: Bool = false,
        pinnedOnly: Bool = false,
        includedIDs: Set<UUID>? = nil,
        excludesSensitive: Bool = false,
        metadataOnly: Bool = false,
        bodyOnly: Bool = false,
        wordMatching: WordMatching = .startsThenInside
    ) {
        self.text = text
        self.mode = mode
        self.kinds = kinds
        self.sourceAppBundleID = sourceAppBundleID
        self.dateRange = dateRange
        self.createdBefore = createdBefore
        self.deviceName = deviceName
        self.boardID = boardID
        self.pinnedOnly = pinnedOnly
        self.markedOnly = markedOnly
        self.includedIDs = includedIDs
        self.excludesSensitive = excludesSensitive
        self.metadataOnly = metadataOnly
        self.bodyOnly = bodyOnly
        self.wordMatching = wordMatching
    }

    /// Builds the FTS5 MATCH expression. Every token is double-quoted (with
    /// internal quotes doubled), which neutralizes ALL FTS5 operators —
    /// `AND`, `OR`, `*`, `(`, `^`, column filters — so arbitrary input can
    /// never break or subvert the query. Fuzzy adds the prefix star OUTSIDE
    /// the quotes, the only place FTS5 honors it.
    func ftsMatchExpression() -> String? {
        guard let expression = unscopedMatchExpression() else { return nil }
        if bodyOnly { return "{contentText} : (\(expression))" }
        return metadataOnly ? "{title preview} : (\(expression))" : expression
    }

    /// Whether mid-word matches are possible for this query.
    public var searchesInsideWords: Bool { substringTokens != nil }

    /// The words a mid-word scan looks for, or nil when it must not run: one
    /// letter or bare punctuation is in almost every clip, unless the letter is
    /// an ideograph, and a pasted page would make each row expensive.
    var substringTokens: [String]? {
        guard mode == .fuzzy, wordMatching != .starts, text.utf8.count <= 1_024 else { return nil }
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let isSelective = tokens.contains { token in
            token.contains { $0.isLetter || $0.isNumber }
                && (token.count > 1
                    || token.unicodeScalars.contains(where: \.properties.isIdeographic))
        }
        return isSelective ? tokens : nil
    }

    private func unscopedMatchExpression() -> String? {
        let tokens = text.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return nil }

        switch mode {
        case .exact:
            let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(phrase)\""
        case .fuzzy:
            return
                tokens
                .map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"*" }
                .joined(separator: " ")
        case .regex:
            return nil
        }
    }
}

public enum ClipSearchError: Error, Sendable, Equatable {
    /// The regex mode received an invalid pattern.
    case invalidRegularExpression
    /// A read failed without exposing storage diagnostics or clipboard data.
    case readFailed
}
