import Foundation
import GanchoKit

#if canImport(AppKit)
    import AppKit
#elseif canImport(UIKit)
    import UIKit
#endif

/// Reads the words out of a stored rich-text payload. A rich copy is kept as
/// its RTF bytes, so every place that needs text (plain paste, transforms,
/// merging, a keyboard that can only type) decodes it here.
public enum RichText {
    public static let typeIdentifier = "public.rtf"

    /// The RTF's text without the paragraph break that closes the document,
    /// or nil when the bytes do not parse or hold no text.
    public static func plainText(ofRTF data: Data) -> String? {
        let text = try? NSAttributedString(
            data: data, options: [.documentType: NSAttributedString.DocumentType.rtf],
            documentAttributes: nil
        ).string.trimmingCharacters(in: .newlines)
        return text?.isEmpty == false ? text : nil
    }
}

extension ClipContent {
    /// The text a person reads in this content: plain text as stored, rich
    /// text decoded. Nil for images and file references.
    public var plainText: String? {
        switch self {
        case .text(let text): text
        case .binary(let data, RichText.typeIdentifier): RichText.plainText(ofRTF: data)
        case .binary, .fileReferences: nil
        }
    }
}

#if canImport(UIKit) && !os(watchOS)
    extension UIPasteboard {
        /// Writes a stored clip for pasting elsewhere. Rich text goes out with
        /// its plain words beside the RTF, so a plain field can paste it too.
        public func setClip(_ content: ClipContent) {
            switch content {
            case .text(let text):
                string = text
            case .fileReferences(let paths):
                string = paths.joined(separator: "\n")
            case .binary(let data, let typeIdentifier):
                if typeIdentifier == RichText.typeIdentifier {
                    var item: [String: Any] = [typeIdentifier: data]
                    if let plain = content.plainText { item["public.utf8-plain-text"] = plain }
                    setItems([item])
                } else if let uiImage = UIImage(data: data) {
                    // Expose standard iOS image representations for synced TIFF/HEIC captures.
                    image = uiImage
                } else {
                    setItems([[typeIdentifier: data]])
                }
            }
        }
    }
#endif
