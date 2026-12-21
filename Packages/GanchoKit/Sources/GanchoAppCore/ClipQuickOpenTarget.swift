import Foundation
import GanchoKit

/// Pure, I/O-free resolution of quick-open targets ("Open in browser" and
/// "Reveal in Finder"). Menu eligibility checks metadata lexically without disk
/// access; execution always resolves against the full `ClipContent`.
public enum ClipQuickOpenTarget: Equatable, Sendable {
    case url(URL)
    case localPaths([URL])

    /// Synchronous UI eligibility for "Open in browser" without disk I/O.
    public static func canOfferOpenURL(item: ClipItem, previewsHidden: Bool) -> Bool {
        guard !previewsHidden, !ClipSafePresentation.requiresMasking(item),
            item.kind == .url
        else { return false }
        return hasHTTPPrefixWithHost(item.preview)
    }

    /// Synchronous UI eligibility for "Reveal in Finder" without disk I/O.
    public static func canOfferRevealInFinder(item: ClipItem, previewsHidden: Bool) -> Bool {
        guard !previewsHidden, !ClipSafePresentation.requiresMasking(item) else { return false }
        if item.kind == .fileReference { return true }
        return localPathURL(from: item.preview, homeDirectory: NSHomeDirectory()) != nil
    }

    /// Resolves the actionable target from the clip's full stored content.
    public static func resolve(
        item: ClipItem,
        content: ClipContent,
        previewsHidden: Bool,
        homeDirectory: String = NSHomeDirectory()
    ) -> Self? {
        guard !previewsHidden, !ClipSafePresentation.requiresMasking(item) else { return nil }
        switch content {
        case .fileReferences(let paths):
            var seen = Set<URL>()
            let urls = paths.compactMap { raw -> URL? in
                guard let url = fileReferenceURL(from: raw, homeDirectory: homeDirectory),
                    seen.insert(url).inserted
                else { return nil }
                return url
            }
            return urls.isEmpty ? nil : .localPaths(urls)
        case .text(let text):
            return resolveText(text, kind: item.kind, homeDirectory: homeDirectory)
        case .binary:
            return nil
        }
    }

    /// What a quick-open load found, so a caller can tell the user the truth.
    public enum LoadOutcome: Equatable, Sendable {
        case target(ClipQuickOpenTarget)
        /// Unreadable, deleted, expired, edited or made sensitive during the read.
        case unavailable
        /// Readable, but the content holds no URL or local path to act on.
        case notActionable
    }

    /// Reads the clip through `ClipSafeDelivery`, so a clip edited, deleted or
    /// made sensitive during the content read is `.unavailable`, then resolves
    /// the target from the re-read item. Callers still re-check `previewsHidden`.
    public static func load(
        id: UUID,
        metadata: @Sendable (UUID) async throws -> ClipItem?,
        content: @Sendable (UUID) async throws -> ClipContent?,
        homeDirectory: String = NSHomeDirectory()
    ) async -> LoadOutcome {
        guard
            let payload = await ClipSafeDelivery.load(id: id, metadata: metadata, content: content)
        else { return .unavailable }
        guard
            let target = resolve(
                item: payload.item, content: payload.content, previewsHidden: false,
                homeDirectory: homeDirectory)
        else { return .notActionable }
        return .target(target)
    }

    /// Strict `http`/`https` URL parser rejecting non-web schemes and hostless URLs.
    public static func webURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            !trimmed.unicodeScalars.contains(where: { $0.value == 0 }),
            !trimmed.contains(where: \.isNewline),
            !trimmed.contains(where: \.isWhitespace),
            let components = URLComponents(string: trimmed),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = components.host, !host.isEmpty,
            let url = components.url
        else { return nil }
        return url
    }

    /// Parses a single-line local file path (`/…`, `~/…`, or local `file://…`)
    /// into a standardized file URL, rejecting relative paths, `//`, NUL, and `~user`.
    public static func localPathURL(
        from text: String, homeDirectory: String = NSHomeDirectory()
    ) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            !trimmed.unicodeScalars.contains(where: { $0.value == 0 }),
            !trimmed.contains(where: \.isNewline)
        else { return nil }

        // Reject relative paths, UNC/scheme-relative `//`, and non-standard `~user`.
        if trimmed.hasPrefix("./") || trimmed.hasPrefix("../") || trimmed.hasPrefix("//") {
            return nil
        }
        if trimmed.hasPrefix("~") && !trimmed.hasPrefix("~/") {
            return nil
        }
        if trimmed.lowercased().hasPrefix("file://") {
            guard let url = URL(string: trimmed), url.isFileURL else { return nil }
            if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" {
                return nil
            }
        }

        guard let parts = ClipPathParts(text: trimmed) else { return nil }
        let full = parts.fullPath
        guard !full.hasPrefix("./"), !full.hasPrefix("../") else { return nil }
        return standardizedLocalURL(from: full, homeDirectory: homeDirectory)
    }

    private static func resolveText(
        _ text: String, kind: ClipContentKind, homeDirectory: String
    ) -> Self? {
        if kind == .url, let url = webURL(from: text) {
            return .url(url)
        }
        if let local = localPathURL(from: text, homeDirectory: homeDirectory) {
            return .localPaths([local])
        }
        return nil
    }

    private static func fileReferenceURL(from raw: String, homeDirectory: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            !trimmed.unicodeScalars.contains(where: { $0.value == 0 }),
            !trimmed.contains(where: \.isNewline)
        else { return nil }
        if trimmed.lowercased().hasPrefix("file://") {
            guard let url = URL(string: trimmed), url.isFileURL else { return nil }
            if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" {
                return nil
            }
            let path = url.path(percentEncoded: false)
            guard path.hasPrefix("/"), !path.hasPrefix("//"), path != "/" else { return nil }
            return standardizedLocalURL(from: path, homeDirectory: homeDirectory)
        }
        if trimmed.hasPrefix("~/") {
            guard trimmed.count > 2 else { return nil }
            return standardizedLocalURL(from: trimmed, homeDirectory: homeDirectory)
        }
        guard trimmed.hasPrefix("/"), !trimmed.hasPrefix("//"), trimmed != "/" else {
            return nil
        }
        return standardizedLocalURL(from: trimmed, homeDirectory: homeDirectory)
    }

    private static func standardizedLocalURL(from path: String, homeDirectory: String) -> URL? {
        let expanded: String
        if path.hasPrefix("~/") {
            let trimmedHome =
                homeDirectory.hasSuffix("/") ? String(homeDirectory.dropLast()) : homeDirectory
            guard trimmedHome.hasPrefix("/"), !trimmedHome.isEmpty else { return nil }
            expanded = trimmedHome + String(path.dropFirst())
        } else if path.hasPrefix("/"), !path.hasPrefix("//") {
            expanded = path
        } else {
            return nil
        }
        // Checked after percent-decoding: `file:///a%0Ab` decodes to a newline.
        guard
            !expanded.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
            !expanded.contains(where: \.isNewline)
        else { return nil }
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    private static func hasHTTPPrefixWithHost(_ preview: String) -> Bool {
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            !trimmed.unicodeScalars.contains(where: { $0.value == 0 }),
            !trimmed.contains(where: \.isNewline),
            !trimmed.contains(where: \.isWhitespace)
        else { return false }
        let lower = trimmed.lowercased()
        let remainder: Substring
        if lower.hasPrefix("https://") {
            remainder = trimmed.dropFirst("https://".count)
        } else if lower.hasPrefix("http://") {
            remainder = trimmed.dropFirst("http://".count)
        } else {
            return false
        }
        // Extract host portion up to the first path/query/fragment delimiter;
        // tolerate preview truncation at 120 chars while rejecting hostless strings.
        let hostPrefix = remainder.prefix { !"/#?".contains($0) }
        return !hostPrefix.isEmpty
    }
}
