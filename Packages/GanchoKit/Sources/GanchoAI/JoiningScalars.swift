import Foundation

/// A second reading of text without its invisible, combining and joining
/// scalars, so one of them inside a secret cannot hide it from a pattern.
enum JoiningScalars {
    struct Reading {
        let text: String
        let raw: String
        /// Raw UTF-16 offset of each UTF-16 unit in `text`; nil for the raw reading.
        fileprivate let rawOffsets: [Int]?
        /// Offsets in `text` where an invisible scalar was dropped.
        fileprivate var gaps: Set<Int> = []
        /// The gaps that glue an ASCII letter or digit to a word before it.
        fileprivate var gluedStarts: [Int] = []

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

        /// True where a dropped invisible scalar stood between two kept ones.
        func isGap(_ offset: Int) -> Bool { gaps.contains(offset) }

        /// True between two adjacent keycap emoji, such as `1️⃣2️⃣`.
        func isBetweenKeycaps(_ offset: Int) -> Bool {
            guard let rawOffsets, offset > 0, offset < rawOffsets.count else { return false }
            let source = raw as NSString
            let first = rawOffsets[offset - 1]
            let second = rawOffsets[offset]
            return second == first + 3 && second + 2 < source.length
                && [first, second].allSatisfy {
                    source.character(at: $0 + 1) == 0xFE0F && source.character(at: $0 + 2) == 0x20E3
                }
        }

        /// Ordered, non-overlapping matches that `accept` approves. Stripping glues a
        /// secret to the text past an invisible scalar, so a gap is a token edge too.
        func matches(
            of pattern: TokenPattern, where accept: (NSTextCheckingResult) -> Bool = { _ in true }
        ) -> [NSTextCheckingResult] {
            let full = NSRange(location: 0, length: text.utf16.count)
            var found = pattern.bounded.matches(in: text, range: full)
            guard !gaps.isEmpty else { return found.filter(accept) }

            func endsAtGap(_ match: NSTextCheckingResult) -> Bool { isGap(NSMaxRange(match.range)) }
            found += pattern.openEnd?.matches(in: text, range: full).filter(endsAtGap) ?? []
            // Anchored in a window: scanning for an edgeless token is quadratic.
            let window = 4_096
            var covered = 0
            for start in gluedStarts where start >= covered {
                let rest = full.length - start
                for regex in [pattern.openStart, pattern.open].compactMap({ $0 }) {
                    func match(_ length: Int) -> NSTextCheckingResult? {
                        regex.firstMatch(
                            in: text, options: .anchored,
                            range: NSRange(location: start, length: min(length, rest)))
                    }
                    guard var token = match(window), accept(token) else { continue }
                    if token.range.length == window { token = match(rest) ?? token }
                    guard regex === pattern.openStart || endsAtGap(token) else { continue }
                    found.append(token)
                    covered = max(covered, NSMaxRange(token.range))
                }
            }
            var end = 0
            // Validated first, so a longer match that fails never hides a real one.
            return
                found.filter(accept)
                .sorted {
                    ($0.range.location, -$0.range.length) < ($1.range.location, -$1.range.length)
                }
                .filter {
                    guard $0.range.location >= end else { return false }
                    end = NSMaxRange($0.range)
                    return true
                }
        }
    }

    /// The raw text and, when it differs, the text without joining scalars.
    static func readings(of raw: String) -> [Reading] {
        [Reading(text: raw, raw: raw, rawOffsets: nil)] + (strip(from: raw).map { [$0] } ?? [])
    }

    static func stripped(_ raw: String) -> String { strip(from: raw)?.text ?? raw }

    /// Nil when nothing was dropped or nothing would be left.
    static func strip(from raw: String) -> Reading? {
        guard raw.unicodeScalars.contains(where: shouldStrip) else { return nil }
        var kept = String.UnicodeScalarView()
        var rawOffsets: [Int] = []
        var gaps: Set<Int> = []
        var gluedStarts: [Int] = []
        var followsGap = false
        var offset = 0
        for scalar in raw.unicodeScalars {
            let width = UTF16.width(scalar)
            if shouldStrip(scalar) {
                followsGap = followsGap || separatesWords(scalar)
            } else {
                if followsGap {
                    gaps.insert(rawOffsets.count)
                    if isASCIIWord(scalar), let last = kept.last, !last.isASCII || isASCIIWord(last)
                    {
                        gluedStarts.append(rawOffsets.count)
                    }
                    followsGap = false
                }
                kept.append(scalar)
                rawOffsets.append(contentsOf: offset..<(offset + width))
            }
            offset += width
        }
        guard !kept.isEmpty else { return nil }
        return Reading(
            text: String(kept), raw: raw, rawOffsets: rawOffsets, gaps: gaps,
            gluedStarts: gluedStarts)
    }

    private static func isASCIIWord(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && (scalar.properties.isAlphabetic || scalar.properties.numericType != nil)
            || scalar == "_"
    }

    /// Accents and soft hyphens belong to the word around them.
    private static func separatesWords(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        switch properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return properties.isDefaultIgnorableCodePoint
        default:
            return scalar.value != 0x00AD
        }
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

/// A token regex whose outer `\b` can also be a dropped scalar or an ideograph,
/// which is written next to a key without a space. Pass `start` for a token with
/// its own rule about what may come before it.
struct TokenPattern {
    let bounded: NSRegularExpression
    /// The same token without its end, its start, or both; nil when it has no such edge.
    let openEnd: NSRegularExpression?
    let openStart: NSRegularExpression?
    let open: NSRegularExpression?

    init(
        _ pattern: String, start customStart: String? = nil,
        options: NSRegularExpression.Options = []
    ) {
        let edge = #"\b"#
        let ideograph = #"[\p{Ideographic}\p{Hiragana}\p{Katakana}]"#
        let hasStart = pattern.hasPrefix(edge)
        let hasEnd = pattern.hasSuffix(edge)
        let token = "(?:\(pattern.dropFirst(hasStart ? 2 : 0).dropLast(hasEnd ? 2 : 0)))"
        let start = customStart ?? (hasStart ? #"(?:\b|(?<=\#(ideograph)))"# : "")
        let end = hasEnd ? #"(?:\b|(?<=[A-Za-z0-9_])(?=\#(ideograph)))"# : ""

        func compile(_ pattern: String) -> NSRegularExpression {
            // swiftlint:disable:next force_try
            try! NSRegularExpression(pattern: pattern, options: options)
        }
        bounded = compile(start + token + end)
        openEnd = end.isEmpty ? nil : compile(start + token)
        openStart = start.isEmpty ? nil : compile(token + end)
        open = start.isEmpty || end.isEmpty ? nil : compile(token)
    }
}
