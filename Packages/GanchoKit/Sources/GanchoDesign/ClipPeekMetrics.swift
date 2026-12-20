import Foundation
import GanchoKit

/// Pure metadata formatting helpers for the Peek Information block.
public enum ClipPeekMetrics: Sendable {
    public struct TextCounts: Equatable, Sendable {
        public let characters: Int
        public let lines: Int

        public init(characters: Int, lines: Int) {
            self.characters = characters
            self.lines = lines
        }
    }

    /// Counts once `text` is the clip's whole body: nil for images, file
    /// references, and a cut stored preview the full body has not replaced yet.
    public static func textCounts(for text: String, of item: ClipItem) -> TextCounts? {
        guard item.kind != .image, item.kind != .fileReference, !text.isEmpty else { return nil }
        let isCutPreview =
            item.preview.count >= ClipRowContent.storedPreviewLimit && text == item.preview
        guard !isCutPreview else { return nil }
        return TextCounts(
            characters: text.count, lines: max(1, ClipRowContent.trimmedLineCount(of: text)))
    }

    /// Pixel dimensions and optional format for image clips (e.g. "1280 × 720 · PNG").
    public static func imageDimensions(for item: ClipItem) -> String? {
        guard item.kind == .image, let info = item.imageInfo else { return nil }
        return info.rowDetail(titled: false)
    }
}
