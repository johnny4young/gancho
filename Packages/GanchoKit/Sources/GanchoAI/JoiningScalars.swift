import Foundation

/// A second reading of text without its invisible, combining and joining
/// scalars, so one of them inside a secret cannot hide it from a pattern.
enum JoiningScalars {
    struct StrippedText {
        let text: String
        /// Raw UTF-16 offset of each UTF-16 unit in `text`.
        fileprivate let rawOffsets: [Int]

        /// The raw span behind a non-empty match in `text`.
        func rawRange(for range: NSRange) -> NSRange {
            let start = rawOffsets[range.location]
            let last = rawOffsets[range.location + range.length - 1]
            return NSRange(location: start, length: last + 1 - start)
        }
    }

    /// Nil when nothing was dropped or nothing would be left.
    static func strip(from raw: String) -> StrippedText? {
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
        return StrippedText(text: String(kept), rawOffsets: rawOffsets)
    }

    static func shouldStrip(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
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
