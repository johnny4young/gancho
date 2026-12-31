import Foundation

/// Strips invisible, combining, joining, format, spacing-mark, and
/// default-ignorable Unicode scalars so pattern checks see obfuscated secrets
/// while projecting match spans back onto the original raw text.
enum JoiningScalars: Sendable {
    struct StrippedText: Sendable {
        let text: String
        let utf16RawStarts: [String.Index]
        let utf16RawEnds: [String.Index]
        let rawStartIndex: String.Index
        let rawEndIndex: String.Index

        /// Exact raw span for a UTF-16 `NSRange` inside `text`.
        func rawRange(for nsRange: NSRange) -> Range<String.Index>? {
            guard nsRange.location != NSNotFound, nsRange.length > 0 else { return nil }
            let start = nsRange.location
            let end = start + nsRange.length
            guard start >= 0, end <= utf16RawStarts.count else { return nil }
            return utf16RawStarts[start]..<utf16RawEnds[end - 1]
        }

        /// Raw span extended over any immediately trailing stripped scalars
        /// and any preceding stripped scalars that are not combining/modifier
        /// marks owned by a preceding attachable base (never stealing `cafe\u{0301}`).
        func rawRangeAbsorbingSurroundingStripped(
            for nsRange: NSRange, in raw: String
        ) -> Range<String.Index>? {
            guard nsRange.location != NSNotFound, nsRange.length > 0 else { return nil }
            let start = nsRange.location
            let end = start + nsRange.length
            guard start >= 0, end <= utf16RawStarts.count else { return nil }
            let lower: String.Index
            if start == 0 {
                lower = rawStartIndex
            } else {
                lower = JoiningScalars.leadingBoundary(
                    in: raw,
                    afterKeptStart: utf16RawStarts[start - 1],
                    afterKeptEnd: utf16RawEnds[start - 1],
                    matchStart: utf16RawStarts[start]
                )
            }
            let upper = end < utf16RawStarts.count ? utf16RawStarts[end] : rawEndIndex
            return lower..<upper
        }
    }

    /// Returns `nil` when no scalar was dropped or stripping leaves no scalars.
    static func strip(from raw: String) -> StrippedText? {
        let hasCandidateByte =
            raw.utf8.withContiguousStorageIfAvailable {
                $0.contains { $0 >= 0xC2 }
            } ?? raw.utf8.contains { $0 >= 0xC2 }
        guard hasCandidateByte else { return nil }

        let scalars = raw.unicodeScalars
        guard scalars.contains(where: shouldStrip) else { return nil }

        var keptScalars = String.UnicodeScalarView()
        var starts: [String.Index] = []
        var ends: [String.Index] = []

        var index = scalars.startIndex
        while index < scalars.endIndex {
            let next = scalars.index(after: index)
            let scalar = scalars[index]
            if !shouldStrip(scalar) {
                keptScalars.append(scalar)
                let unitCount = scalar.utf16.count
                for _ in 0..<unitCount {
                    starts.append(index)
                    ends.append(next)
                }
            }
            index = next
        }

        guard !keptScalars.isEmpty else { return nil }
        return StrippedText(
            text: String(keptScalars),
            utf16RawStarts: starts,
            utf16RawEnds: ends,
            rawStartIndex: scalars.startIndex,
            rawEndIndex: scalars.endIndex
        )
    }

    /// Exact scalar-boundary slice (safe inside grapheme clusters).
    static func slice(_ raw: String, range: Range<String.Index>) -> String {
        String(raw.unicodeScalars[range])
    }

    static func shouldStrip(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        // Braille Pattern Blank renders empty and sits inside the fast-reject block below.
        if value == 0x2800 { return true }
        // Fast-reject safe BMP blocks; Hangul Syllables stops before PUA.
        if value < 0x00AD
            || (0x00AE..<0x0300).contains(value)
            || (0x2100..<0x2C00).contains(value)
            || (0x3400..<0xA000).contains(value)
            || (0xAC00..<0xD7B0).contains(value)
        {
            return false
        }
        switch value {
        case 0x0600...0x0605, 0x06DD, 0x070F, 0x0890, 0x0891, 0x08E2, 0x0D4E,
            0x110BD, 0x110CD, 0x111C2, 0x111C3, 0x113D1, 0x1193F, 0x11941,
            0x11A3A, 0x11A84...0x11A89, 0x11D46, 0x11F02, 0x1F3FB...0x1F3FF:
            return true
        default:
            break
        }
        let properties = scalar.properties
        return properties.isGraphemeExtend
            || properties.isDefaultIgnorableCodePoint
            || properties.generalCategory == .format
            || properties.generalCategory == .spacingMark
    }

    private static func leadingBoundary(
        in raw: String,
        afterKeptStart: String.Index,
        afterKeptEnd: String.Index,
        matchStart: String.Index
    ) -> String.Index {
        guard afterKeptEnd < matchStart else { return matchStart }
        let scalars = raw.unicodeScalars
        guard isAttachableBase(scalars[afterKeptStart]) else { return afterKeptEnd }
        var cursor = afterKeptEnd
        while cursor < matchStart, isOwnedLeadingMark(scalars[cursor]) {
            cursor = scalars.index(after: cursor)
        }
        return cursor
    }

    private static func isAttachableBase(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .decimalNumber, .letterNumber, .otherNumber, .otherSymbol, .mathSymbol,
            .currencySymbol, .modifierSymbol:
            true
        default:
            false
        }
    }

    private static func isOwnedLeadingMark(_ scalar: Unicode.Scalar) -> Bool {
        let category = scalar.properties.generalCategory
        return category == .nonspacingMark || category == .spacingMark
            || category == .enclosingMark || (0x1F3FB...0x1F3FF).contains(scalar.value)
    }
}
