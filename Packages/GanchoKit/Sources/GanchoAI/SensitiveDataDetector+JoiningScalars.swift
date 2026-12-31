import Foundation

extension SensitiveDataDetector {
    /// Keeps only outer raw ranges sorted by ascending `lowerBound` and strictly
    /// ascending `upperBound` so containment queries run in O(log M).
    static func outerSortedRanges(
        _ rawRanges: [Range<String.Index>]
    ) -> [Range<String.Index>] {
        guard rawRanges.count > 1 else { return rawRanges }
        let sorted = rawRanges.sorted { lhs, rhs in
            if lhs.lowerBound != rhs.lowerBound { return lhs.lowerBound < rhs.lowerBound }
            return lhs.upperBound > rhs.upperBound
        }
        var outer: [Range<String.Index>] = []
        outer.reserveCapacity(sorted.count)
        for range in sorted {
            if let last = outer.last, range.upperBound <= last.upperBound { continue }
            outer.append(range)
        }
        return outer
    }

    /// Binary searches `outerRanges` (built by `outerSortedRanges`) for a range
    /// covering `target`.
    static func isCovered(
        _ target: Range<String.Index>,
        by outerRanges: [Range<String.Index>]
    ) -> Bool {
        guard !outerRanges.isEmpty else { return false }
        var low = 0
        var high = outerRanges.count
        while low < high {
            let mid = low + (high - low) / 2
            if outerRanges[mid].lowerBound <= target.lowerBound {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low > 0 else { return false }
        return target.upperBound <= outerRanges[low - 1].upperBound
    }

    /// Projects a stripped-pass match back onto `raw`. Returns `nil` when any
    /// raw-pass match in the same rule already covers the exact mapped span,
    /// avoiding duplicates and preserving allowlists on raw matches next to
    /// unrelated stripped scalars.
    static func strippedOnlyFragment(
        span: MatchedSpan,
        in raw: String,
        stripped: JoiningScalars.StrippedText,
        outerRawRanges: [Range<String.Index>]
    ) -> String? {
        let nsRange = NSRange(span.range, in: stripped.text)
        guard let exactRange = stripped.rawRange(for: nsRange) else { return nil }
        guard !isCovered(exactRange, by: outerRawRanges) else { return nil }
        guard
            let absorbedRange = stripped.rawRangeAbsorbingSurroundingStripped(
                for: nsRange, in: raw)
        else { return nil }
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
