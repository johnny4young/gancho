import Foundation

/// Parsed file-path segments for scannable display and local-path eligibility:
/// filename bold + parent directory dimmed and middle-truncated so near-identical
/// paths stay distinct.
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
