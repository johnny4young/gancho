import Foundation

extension SensitiveDataDetector {
    /// Projects a stripped-pass match back onto `raw`. Returns `nil` when any
    /// raw-pass match in the same rule already covers the exact mapped span,
    /// avoiding duplicates and preserving allowlists on raw matches next to
    /// unrelated stripped scalars.
    static func strippedOnlyFragment(
        span: MatchedSpan,
        in raw: String,
        stripped: JoiningScalars.StrippedText,
        seenRawRanges: [Range<String.Index>]
    ) -> String? {
        let nsRange = NSRange(span.range, in: stripped.text)
        guard let exactRange = stripped.rawRange(for: nsRange) else { return nil }
        let coveredByRaw = seenRawRanges.contains {
            $0.lowerBound <= exactRange.lowerBound && exactRange.upperBound <= $0.upperBound
        }
        guard !coveredByRaw else { return nil }
        guard let absorbedRange = stripped.rawRangeAbsorbingTrailingStripped(for: nsRange) else {
            return nil
        }
        let rawFragment = JoiningScalars.slice(raw, range: absorbedRange)
        if let normalized = span.normalizedFragment {
            let strippedSlice = JoiningScalars.slice(stripped.text, range: span.range)
            // Keep raw bytes whenever a scalar was dropped so allowing a clean
            // card never unmasks an inline-obfuscated copy.
            if rawFragment == strippedSlice { return normalized }
        }
        return rawFragment
    }

    /// Trims leading and trailing Unicode scalars matching `set` without
    /// collapsing neighboring combining marks into a grapheme cluster.
    static func trimmedScalarRange(
        in text: String,
        range: Range<String.Index>,
        trimming set: CharacterSet
    ) -> Range<String.Index>? {
        let scalars = text.unicodeScalars
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper, set.contains(scalars[lower]) {
            lower = scalars.index(after: lower)
        }
        while upper > lower {
            let prev = scalars.index(before: upper)
            if set.contains(scalars[prev]) {
                upper = prev
            } else {
                break
            }
        }
        return lower < upper ? lower..<upper : nil
    }
}
