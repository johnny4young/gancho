import Foundation
import GanchoKit

/// Display-only helpers shared by macOS rows, iOS rows, and the macOS peek so
/// auto-generated titles never duplicate the clip text already on screen.
public enum ClipTitlePresentation {
    /// True when `title` adds no information beyond `headline` after normalizing
    /// case, whitespace, trailing ellipsis/punctuation, and URL scheme/`www.`.
    /// Matches fall on whole words unless an ellipsis marks the title as cut, and
    /// titles under four characters count only when equal.
    nonisolated public static func isRedundant(
        title: String, with headline: String, kind: ClipContentKind
    ) -> Bool {
        let (normTitle, isCut) = normalize(title, kind: kind, isTitle: true)
        guard !normTitle.isEmpty else { return true }
        let normHeadline = normalize(headline, kind: kind, isTitle: false).text
        guard !normHeadline.isEmpty else { return false }
        if normTitle == normHeadline { return true }
        if normHeadline.count >= 4,
            occurs(normHeadline, in: normTitle, anchored: true, openEnd: false)
        {
            return true
        }
        guard normTitle.count >= 4 || isCut else { return false }
        return occurs(normTitle, in: normHeadline, anchored: false, openEnd: isCut)
    }

    /// What a header shows in place of a title that repeats the body: the
    /// body's first line, or a path's filename; nil keeps the title.
    nonisolated public static func standIn(
        forTitle title: String, firstLine: String, kind: ClipContentKind
    ) -> String? {
        guard !title.isEmpty, isRedundant(title: title, with: firstLine, kind: kind) else {
            return nil
        }
        return ClipPathParts(text: firstLine)?.filename ?? firstLine
    }

    /// The first non-blank line, read from a bounded prefix so a huge clip costs
    /// no more than a short one.
    nonisolated public static func firstLine(of text: String) -> String {
        var rest = text.prefix(4_000)
        while !rest.isEmpty {
            let end = rest.firstIndex(where: \.isNewline) ?? rest.endIndex
            let line = rest[..<end].trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { return line }
            rest = end == rest.endIndex ? "" : rest[rest.index(after: end)...]
        }
        return ""
    }

    /// Whether `needle` sits in `haystack` as whole words; `openEnd` lets a cut
    /// title stop mid-word.
    nonisolated private static func occurs(
        _ needle: String, in haystack: String, anchored: Bool, openEnd: Bool
    ) -> Bool {
        func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber }
        let startsWord = needle.first.map(isWord) ?? false
        let endsWord = needle.last.map(isWord) ?? false
        var start = haystack.startIndex
        while let range = haystack.range(
            of: needle, options: anchored ? .anchored : [], range: start..<haystack.endIndex)
        {
            let opens =
                range.lowerBound == haystack.startIndex || !startsWord
                || !isWord(haystack[haystack.index(before: range.lowerBound)])
            let closes =
                openEnd || range.upperBound == haystack.endIndex || !endsWord
                || !isWord(haystack[range.upperBound])
            if opens && closes { return true }
            if anchored { return false }
            start = haystack.index(after: range.lowerBound)
        }
        return false
    }

    nonisolated private static func normalize(
        _ value: String, kind: ClipContentKind, isTitle: Bool
    ) -> (text: String, isCut: Bool) {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var isCut = false
        if isTitle, kind == .json, text.lowercased().hasPrefix("json · ") {
            text = String(text.dropFirst("json · ".count))
        }
        if kind == .url || looksLikeWebAddress(text) {
            text = stripURLPrefix(text)
        }
        if isTitle {
            while text.hasSuffix("…") || text.hasSuffix("...") {
                isCut = true
                if text.hasSuffix("…") {
                    text.removeLast()
                } else {
                    text.removeLast(3)
                }
            }
            while let last = text.last, last == "." || last == "/" || last == ":" {
                text.removeLast()
            }
        } else {
            while text.hasSuffix("/") { text.removeLast() }
        }
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (collapsed.lowercased(), isCut)
    }

    nonisolated private static func looksLikeWebAddress(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("www.")
    }

    nonisolated private static func stripURLPrefix(_ text: String) -> String {
        var result = text
        let lower = result.lowercased()
        if lower.hasPrefix("https://") {
            result = String(result.dropFirst("https://".count))
        } else if lower.hasPrefix("http://") {
            result = String(result.dropFirst("http://".count))
        }
        if result.lowercased().hasPrefix("www.") {
            result = String(result.dropFirst("www.".count))
        }
        return result
    }
}
