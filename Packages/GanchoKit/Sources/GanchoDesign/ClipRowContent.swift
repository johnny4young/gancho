import Foundation
import GanchoKit

/// What a row says about a clip: the content in its native form, then a quiet
/// description. Built only from what the row already holds (kind, title, the
/// stored preview, image header facts); nothing is fetched or guessed.
public struct ClipRowContent: Equatable, Sendable {
    /// How much of the clip a row may show.
    public enum Masking: Sendable {
        case none
        /// A protected clip: its stored mask and kind, never its content.
        case storedMask
        /// Private Mode: the kind's glyph and nothing else.
        case hidden

        /// Hidden previews win over a clip's own protection.
        public static func `for`(_ item: ClipItem, previewsHidden: Bool) -> Masking {
            if previewsHidden { return .hidden }
            return ClipSafePresentation.requiresMasking(item) ? .storedMask : .none
        }
    }

    public enum Headline: Equatable, Sendable {
        case text(String)
        /// A literal value: a colour, an identifier, a masked token.
        case value(String)
        case code(String)
        /// Host first, then what follows it; no scheme and no `www.`.
        case link(host: String, path: String?)
        /// File path: filename leads bold, parent directory middle-truncates below.
        case path(parent: String, filename: String)
        /// An untitled image has no name of its own.
        case kindName(ClipContentKind)
    }

    public enum Detail: Equatable, Sendable {
        case verbatim(String)
        case lines(Int)
        case kindName(ClipContentKind)
    }

    /// Capture stores at most this much of a text clip; a shorter preview is
    /// the whole clip, so only then can its lines be counted.
    public static let storedPreviewLimit = 120

    public let headline: Headline
    public let details: [Detail]

    public init(item: ClipItem, masking: Masking = .none) {
        switch masking {
        case .hidden:
            headline = .text(ClipSafePresentation.masked)
            details = []
        case .storedMask:
            headline = .value(ClipSafePresentation.maskedTail(for: item))
            details = [.kindName(item.kind)]
        case .none:
            (headline, details) = Self.plain(item)
        }
    }

    private static func plain(_ item: ClipItem) -> (Headline, [Detail]) {
        let lines = item.preview.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let first = lines.first ?? ""
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let counted = lineCount(of: item.preview).map { [Detail.lines($0)] } ?? []
        // A cut preview would hand its cut tail to the path as the filename.
        let wholePath = item.preview.count < storedPreviewLimit

        switch item.kind {
        case .url:
            guard let link = ClipLinkParts(text: item.preview) else {
                return (.text(first), nonRedundantTitle(title, headline: first, kind: .url))
            }
            let linkHeadline = link.host + (link.path ?? "")
            return (
                .link(host: link.host, path: link.path),
                nonRedundantTitle(title, headline: linkHeadline, kind: .url)
            )
        case .color:
            return (
                .value(first),
                nonRedundantTitle(title, headline: first, kind: .color) + colorDetail(for: first)
            )
        case .code, .json:
            return (
                .code(first),
                nonRedundantTitle(title, headline: first, kind: item.kind) + counted
            )
        case .image:
            let facts = imageFacts(for: item).map(Detail.verbatim)
            return (title.isEmpty ? .kindName(.image) : .text(title), facts)
        case .fileReference:
            return plainFileReference(first: first, title: title, wholePath: wholePath)
        case .text, .richText:
            return plainText(
                lines: lines, title: title, kind: item.kind, counted: counted,
                wholePath: wholePath)
        case .uuid:
            let titled = nonRedundantTitle(title, headline: first, kind: .uuid)
            return (.value(first), titled.isEmpty ? [.kindName(item.kind)] : titled)
        default:
            let titled = nonRedundantTitle(title, headline: first, kind: item.kind)
            return (.text(first), titled.isEmpty ? [.kindName(item.kind)] : titled)
        }
    }

    private static func plainFileReference(
        first: String, title: String, wholePath: Bool
    ) -> (Headline, [Detail]) {
        if wholePath, let path = ClipPathParts(text: first) {
            let titled = nonRedundantTitle(title, headline: first, kind: .fileReference)
            let parentDetail = titled.isEmpty ? [Detail.verbatim(path.parent)] : titled
            return (
                .path(parent: path.parent, filename: path.filename),
                parentDetail
                    + [fileType(of: path.filename)].compactMap(\.self).map(Detail.verbatim)
            )
        }
        return (
            .text(first),
            nonRedundantTitle(title, headline: first, kind: .fileReference)
                + [fileType(of: first)].compactMap(\.self).map(Detail.verbatim)
        )
    }

    private static func plainText(
        lines: [String], title: String, kind: ClipContentKind, counted: [Detail],
        wholePath: Bool
    ) -> (Headline, [Detail]) {
        let first = lines.first ?? ""
        if !ClipTitlePresentation.isRedundant(title: title, with: first, kind: kind) {
            return (.text(title), [lines.first].compactMap(\.self).map(Detail.verbatim) + counted)
        }
        if wholePath, lines.count == 1, let path = ClipPathParts(text: first) {
            return (.path(parent: path.parent, filename: path.filename), [.verbatim(path.parent)])
        }
        return (
            .text(first),
            [lines.dropFirst().first].compactMap(\.self).map(Detail.verbatim) + counted
        )
    }

    private static func nonRedundantTitle(
        _ title: String, headline: String, kind: ClipContentKind
    ) -> [Detail] {
        ClipTitlePresentation.isRedundant(title: title, with: headline, kind: kind)
            ? [] : [.verbatim(title)]
    }

    /// The number of lines, from two up, when the preview is the whole clip.
    static func lineCount(of preview: String) -> Int? {
        guard preview.count < storedPreviewLimit else { return nil }
        let count = trimmedLineCount(of: preview)
        return count > 1 ? count : nil
    }

    /// Lines once outer whitespace is trimmed, so the row and the peek agree.
    static func trimmedLineCount(of text: String) -> Int {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
    }

    /// "rgb 255 107 74" under a hex value; the hex under any other notation.
    static func colorDetail(for text: String) -> [Detail] {
        guard let value = ColorValue.parse(text) else { return [] }
        guard text.hasPrefix("#") else { return [.verbatim(value.hex)] }
        return [.verbatim("rgb \(value.red) \(value.green) \(value.blue)")]
    }

    /// "PNG", "2400 × 1350", "1.8 MB": whichever of them the clip recorded.
    static func imageFacts(for item: ClipItem) -> [String] {
        var facts: [String] = []
        if let info = item.imageInfo {
            facts += [info.formatName, "\(info.width) × \(info.height)"].compactMap(\.self)
        }
        // Capture stores the byte size as the image's preview: "Image (1.8 MB)".
        let preview = ByteSize.humanizedPreview(item.preview)
        if preview.hasPrefix("Image ("), preview.hasSuffix(")") {
            // Never split on ",": it is the decimal separator in many locales.
            let size = preview.dropFirst("Image (".count).dropLast()
                .trimmingCharacters(in: .whitespaces)
            if !size.isEmpty { facts.append(size) }
        }
        return facts
    }

    /// The upper-cased extension of a single file name ("PDF"); nil for a
    /// name without one or a list of names.
    static func fileType(of name: String) -> String? {
        guard !name.contains(", ") else { return nil }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty || ext.count > 8 ? nil : ext.uppercased()
    }
}

extension ClipRowContent.Headline {
    /// For surfaces that float over other apps: a link's query and fragment can carry tokens.
    public var withoutLinkQuery: Self {
        guard case .link(let host, let path) = self, let path else { return self }
        let kept = path.prefix { $0 != "?" && $0 != "#" }
        return .link(host: host, path: kept.isEmpty || kept == "/" ? nil : String(kept))
    }
}
