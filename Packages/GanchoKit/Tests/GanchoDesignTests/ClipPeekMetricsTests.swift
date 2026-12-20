import Foundation
import GanchoKit
import Testing

@testable import GanchoDesign

@Suite("Peek Information metrics")
struct ClipPeekMetricsTests {
    @Test("Text clips report character and line counts")
    func textCountsSingleAndMultiLine() {
        let single = ClipPeekMetrics.textCounts(for: "Xcode source sample", kind: .code)
        #expect(single == ClipPeekMetrics.TextCounts(characters: 19, lines: 1))

        let multi = ClipPeekMetrics.textCounts(for: "line 1\nline 2\nline 3", kind: .text)
        #expect(multi == ClipPeekMetrics.TextCounts(characters: 20, lines: 3))

        // Counts lines like the row does, so a trailing newline adds none.
        #expect(ClipPeekMetrics.textCounts(for: "line 1\nline 2\n", kind: .text)?.lines == 2)

        #expect(ClipPeekMetrics.textCounts(for: "", kind: .text) == nil)
        #expect(ClipPeekMetrics.textCounts(for: "PNG · 100 × 100", kind: .image) == nil)
    }

    @Test("Image clips report pixel dimensions and format")
    func imageDimensionsFormatting() {
        let png = ClipItem(
            kind: .image,
            imageInfo: ClipImageInfo(width: 1280, height: 720, typeIdentifier: "public.png"))
        #expect(ClipPeekMetrics.imageDimensions(for: png) == "1280 × 720 · PNG")

        let raw = ClipItem(
            kind: .image,
            imageInfo: ClipImageInfo(width: 640, height: 480, typeIdentifier: nil))
        #expect(ClipPeekMetrics.imageDimensions(for: raw) == "640 × 480")

        let text = ClipItem(kind: .text, preview: "hello")
        #expect(ClipPeekMetrics.imageDimensions(for: text) == nil)
    }
}
