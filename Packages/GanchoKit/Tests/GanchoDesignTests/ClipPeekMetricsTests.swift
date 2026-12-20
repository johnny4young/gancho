import Foundation
import GanchoKit
import Testing

@testable import GanchoDesign

@Suite("Peek Information metrics")
struct ClipPeekMetricsTests {
    @Test("Text clips report character and line counts")
    func textCountsSingleAndMultiLine() {
        let single = counts("Xcode source sample", kind: .code)
        #expect(single == ClipPeekMetrics.TextCounts(characters: 19, lines: 1))

        let multi = counts("line 1\nline 2\nline 3")
        #expect(multi == ClipPeekMetrics.TextCounts(characters: 20, lines: 3))

        // Counts lines like the row does, so a trailing newline adds none.
        #expect(counts("line 1\nline 2\n")?.lines == 2)

        #expect(counts("") == nil)
        #expect(counts("PNG · 100 × 100", kind: .image) == nil)
    }

    @Test("A cut stored preview or a file path is not counted as the clip")
    func textCountsSkipTextThatIsNotTheBody() {
        let cut = String(repeating: "a", count: ClipRowContent.storedPreviewLimit)
        let longClip = ClipItem(kind: .text, preview: cut)
        #expect(ClipPeekMetrics.textCounts(for: cut, of: longClip) == nil)
        #expect(ClipPeekMetrics.textCounts(for: cut + "b", of: longClip)?.characters == 121)

        let file = ClipItem(kind: .fileReference, preview: "/Users/me/report.pdf")
        #expect(ClipPeekMetrics.textCounts(for: file.preview, of: file) == nil)
    }

    private func counts(
        _ text: String, kind: ClipContentKind = .text
    ) -> ClipPeekMetrics.TextCounts? {
        ClipPeekMetrics.textCounts(for: text, of: ClipItem(kind: kind, preview: text))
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
