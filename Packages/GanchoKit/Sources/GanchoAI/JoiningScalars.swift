import Foundation

/// A second reading of text without its invisible, combining and joining
/// scalars, so one of them inside a secret cannot hide it from a pattern.
enum JoiningScalars {
    struct Reading {
        let text: String
        let raw: String
        /// Raw UTF-16 offset of each UTF-16 unit in `text`; nil for the raw reading.
        fileprivate let rawOffsets: [Int]?

        var isStripped: Bool { rawOffsets != nil }

        /// True when stripping turned a decomposed accented letter into a plain
        /// one, so an ordinary word can read as random ASCII.
        var droppedAccents: Bool {
            isStripped
                && raw.precomposedStringWithCanonicalMapping.unicodeScalars.contains {
                    !$0.isASCII && $0.properties.isAlphabetic && !JoiningScalars.shouldStrip($0)
                }
        }

        /// The raw span behind a non-empty match in `text`.
        func rawRange(for range: NSRange) -> NSRange {
            guard let rawOffsets else { return range }
            let start = rawOffsets[range.location]
            let last = rawOffsets[range.location + range.length - 1]
            return NSRange(location: start, length: last + 1 - start)
        }

        /// Ordered, non-overlapping matches. A dropped scalar counts as a token
        /// edge, since stripping glues the secret to the text beyond it.
        func matches(of pattern: TokenPattern) -> [NSTextCheckingResult] {
            let source = text as NSString
            let full = NSRange(location: 0, length: source.length)
            let bounded = pattern.bounded.matches(in: text, range: full)
            guard let rawOffsets, let unbounded = pattern.unbounded else { return bounded }

            func isEdge(_ index: Int) -> Bool {
                guard index > 0, index < source.length else { return true }
                return rawOffsets[index] - rawOffsets[index - 1] > 1
                    || !isWord(source.character(at: index - 1))
                    || !isWord(source.character(at: index))
            }
            let glued = unbounded.matches(in: text, range: full).filter {
                isEdge($0.range.location) && isEdge(NSMaxRange($0.range))
            }
            var end = 0
            return (bounded + glued)
                .sorted {
                    ($0.range.location, -$0.range.length) < ($1.range.location, -$1.range.length)
                }
                .filter {
                    guard $0.range.location >= end else { return false }
                    end = NSMaxRange($0.range)
                    return true
                }
        }

        private func isWord(_ unit: unichar) -> Bool {
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x5F, 0x61...0x7A: true
            default: false
            }
        }
    }

    /// The raw text and, when it differs, the text without joining scalars.
    static func readings(of raw: String) -> [Reading] {
        [Reading(text: raw, raw: raw, rawOffsets: nil)] + (strip(from: raw).map { [$0] } ?? [])
    }

    /// Nil when nothing was dropped or nothing would be left.
    static func strip(from raw: String) -> Reading? {
        guard raw.unicodeScalars.contains(where: shouldStrip) else { return nil }
        var kept = String.UnicodeScalarView()
        var rawOffsets: [Int] = []
        var offset = 0
        for scalar in raw.unicodeScalars {
            let width = UTF16.width(scalar)
            if !shouldStrip(scalar) {
                kept.append(scalar)
                rawOffsets.append(contentsOf: offset..<(offset + width))
            }
            offset += width
        }
        guard !kept.isEmpty else { return nil }
        return Reading(text: String(kept), raw: raw, rawOffsets: rawOffsets)
    }

    static func shouldStrip(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        // Controls other than tab, line breaks and the C1 next line.
        case 0x00...0x08, 0x0E...0x1F, 0x7F...0x84, 0x86...0x9F:
            return true
        // Blocks with nothing to strip, skipped before the slow property lookups.
        case ..<0x00AD, 0x00AE..<0x0300, 0x2100..<0x2800, 0x2801..<0x2C00, 0x3400..<0xA000,
            0xAC00..<0xD7B0:
            return false
        // Braille blank, skin tones, and letters that join the next character.
        case 0x2800, 0x1F3FB...0x1F3FF, 0x0D4E, 0x111C2, 0x111C3, 0x113D1, 0x1193F, 0x11941,
            0x11A3A, 0x11A84...0x11A89, 0x11D46, 0x11F02:
            return true
        default:
            let properties = scalar.properties
            return properties.isGraphemeExtend || properties.isDefaultIgnorableCodePoint
                || properties.generalCategory == .format
                || properties.generalCategory == .spacingMark
        }
    }
}

/// A token regex whose outer `\b` means an ASCII word edge: ICU's own sees no
/// edge between a secret and an invisible scalar, accent or ideograph.
struct TokenPattern {
    let bounded: NSRegularExpression
    /// The same token without the edges; nil when the pattern has none.
    let unbounded: NSRegularExpression?

    init(_ pattern: String, options: NSRegularExpression.Options = []) {
        let edge = #"\b"#
        let hasStart = pattern.hasPrefix(edge)
        let hasEnd = pattern.hasSuffix(edge)
        let token = pattern.dropFirst(hasStart ? 2 : 0).dropLast(hasEnd ? 2 : 0)
        let start = hasStart ? "(?<![A-Za-z0-9_])" : ""
        let lastIsWord = hasEnd ? "(?<=[A-Za-z0-9_])" : ""
        let end = hasEnd ? lastIsWord + "(?![A-Za-z0-9_])" : ""
        bounded = Self.compile("\(start)(?:\(token))\(end)", options)
        unbounded =
            hasStart || hasEnd ? Self.compile("(?:\(token))\(lastIsWord)", options) : nil
    }

    private static func compile(
        _ pattern: String, _ options: NSRegularExpression.Options
    ) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: options)
    }
}
