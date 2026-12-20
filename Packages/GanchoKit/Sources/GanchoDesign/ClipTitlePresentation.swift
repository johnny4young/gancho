import Foundation
import GanchoKit

/// Display-only helpers shared by macOS rows, iOS rows, and the macOS peek so
/// auto-generated titles never duplicate the clip text already on screen.
public enum ClipTitlePresentation {
    /// True when `title` adds no information beyond `headline` after normalizing
    /// case, whitespace, trailing ellipsis/punctuation, and URL scheme/`www.`.
    nonisolated public static func isRedundant(
        title: String, with headline: String, kind: ClipContentKind
    ) -> Bool {
        let normTitle = normalize(title, kind: kind, isTitle: true)
        guard !normTitle.isEmpty else { return true }
        let normHeadline = normalize(headline, kind: kind, isTitle: false)
        guard !normHeadline.isEmpty else { return false }

        if normTitle == normHeadline
            || normHeadline.hasPrefix(normTitle)
            || normTitle.hasPrefix(normHeadline)
        {
            return true
        }
        return normTitle.count >= 4 && normHeadline.contains(normTitle)
    }

    nonisolated private static func normalize(
        _ value: String, kind: ClipContentKind, isTitle: Bool
    ) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if isTitle, kind == .json, text.lowercased().hasPrefix("json · ") {
            text = String(text.dropFirst("json · ".count))
        }
        if kind == .url || looksLikeWebAddress(text) {
            text = stripURLPrefix(text)
        }
        if isTitle {
            while text.hasSuffix("…") || text.hasSuffix("...") {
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
        return
            text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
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

/// Parsed file-path segments for scannable display: filename bold + parent
/// directory dimmed and middle-truncated so near-identical paths stay distinct.
public struct ClipPathParts: Equatable, Sendable {
    public let parent: String
    public let filename: String

    public init(parent: String, filename: String) {
        self.parent = parent
        self.filename = filename
    }

    public init?(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4_000,
            !trimmed.contains(where: \.isNewline),
            !trimmed.contains(": ")
        else { return nil }

        let normalized: String
        if trimmed.lowercased().hasPrefix("file://") {
            guard let url = URL(string: trimmed), url.isFileURL else { return nil }
            normalized = url.path(percentEncoded: false)
        } else {
            normalized = trimmed
        }

        let prefixLength: Int
        if normalized.hasPrefix("~/") {
            prefixLength = 2
        } else if normalized.hasPrefix("./") {
            prefixLength = 2
        } else if normalized.hasPrefix("../") {
            prefixLength = 3
        } else if normalized.hasPrefix("/") && !normalized.hasPrefix("//") {
            prefixLength = 1
        } else {
            return nil
        }

        var cleaned = normalized
        while cleaned.count > prefixLength && cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }

        let remainder = cleaned.dropFirst(prefixLength)
        let components = remainder.split(separator: "/", omittingEmptySubsequences: true)
        // Require at least two segments (parent + leaf) for root-anchored `/` paths,
        // or at least one leaf under `~/`, `./`, `../`. Reject slash commands like
        // `/doctor prompt-audit` whose first component contains whitespace.
        let minComponents = prefixLength == 1 ? 2 : 1
        guard components.count >= minComponents,
            let firstComponent = components.first,
            !firstComponent.contains(where: \.isWhitespace),
            let lastSlash = cleaned.lastIndex(of: "/")
        else { return nil }

        let leaf = String(cleaned[cleaned.index(after: lastSlash)...])
        guard !leaf.isEmpty, leaf != ".", leaf != ".." else { return nil }

        let rawParent = String(cleaned[..<lastSlash])
        parent = rawParent.isEmpty ? "/" : rawParent
        filename = leaf
    }

    public var fullPath: String {
        parent == "/" ? "/\(filename)" : "\(parent)/\(filename)"
    }
}
