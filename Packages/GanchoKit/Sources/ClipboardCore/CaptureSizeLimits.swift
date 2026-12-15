import Foundation
import GanchoKit
import ImageIO
import UniformTypeIdentifiers

/// Content-free descriptor of a capture rejected by ``CaptureSizeLimits``.
/// Carries kind and byte counts only — never clipboard content.
public struct OversizedCapture: Error, Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case text
        case richText
        case image
    }

    public let kind: Kind
    public let byteCount: Int
    public let limitBytes: Int

    public init(kind: Kind, byteCount: Int, limitBytes: Int) {
        self.kind = kind
        self.byteCount = byteCount
        self.limitBytes = limitBytes
    }
}

/// Result of evaluating a pasteboard payload against ``CaptureSizeLimits``.
public enum CaptureSizeEvaluation: Sendable, Equatable {
    case accept(PasteboardCapture.Payload)
    case skipOversized(OversizedCapture)

    public var isAccepted: Bool {
        if case .accept = self { true } else { false }
    }
}

/// Per-type capture size caps preventing runaway memory spikes, SQLite bloat,
/// and unsyncable giant captures. Rich text / HTML payloads above
/// ``maxRichPayloadBytes`` degrade to their plain-text companion when that
/// companion fits within ``maxTextBytes`` before skipping.
public struct CaptureSizeLimits: Sendable, Equatable {
    public static let defaultMaxTextBytes = 2 * 1024 * 1024
    public static let defaultMaxRichPayloadBytes = 4 * 1024 * 1024
    public static let defaultMaxImageBytes = 50 * 1024 * 1024

    public var maxTextBytes: Int
    public var maxRichPayloadBytes: Int
    public var maxImageBytes: Int

    public static let `default` = CaptureSizeLimits()

    public init(
        maxTextBytes: Int = CaptureSizeLimits.defaultMaxTextBytes,
        maxRichPayloadBytes: Int = CaptureSizeLimits.defaultMaxRichPayloadBytes,
        maxImageBytes: Int = CaptureSizeLimits.defaultMaxImageBytes
    ) {
        self.maxTextBytes = max(0, maxTextBytes)
        self.maxRichPayloadBytes = max(0, maxRichPayloadBytes)
        self.maxImageBytes = max(0, maxImageBytes)
    }

    private static let blankCompanionCharacters =
        CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FFFC}"))

    /// Scans in place: trimming would copy a companion that may be hundreds of MB.
    private static func isBlank(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy(blankCompanionCharacters.contains)
    }

    /// With `convertsTIFF` false nothing is decoded: an oversized TIFF is
    /// accepted unchanged so a later evaluation can convert it.
    public func evaluate(
        _ payload: PasteboardCapture.Payload, convertsTIFF: Bool = true
    ) -> CaptureSizeEvaluation {
        switch payload {
        case .text(let text):
            let bytes = text.utf8.count
            return bytes <= maxTextBytes
                ? .accept(payload)
                : .skipOversized(
                    OversizedCapture(kind: .text, byteCount: bytes, limitBytes: maxTextBytes))
        case .richText(let rtf, let plain):
            return evaluateRich(
                richBytes: rtf.count, persistedText: plain, plainCompanion: plain,
                original: payload)
        case .html(let source, let plain):
            return evaluateRich(
                richBytes: source.utf8.count, persistedText: plain ?? source,
                plainCompanion: plain, original: payload)
        case .image(let data, let typeIdentifier):
            return evaluateImage(data, typeIdentifier: typeIdentifier, convertsTIFF: convertsTIFF)
        case .fileReferences:
            return .accept(payload)
        }
    }

    /// An uncompressed single-image TIFF over the cap is measured, and kept, as
    /// PNG. A multi-image TIFF is never cut down to its first image.
    private func evaluateImage(
        _ data: Data, typeIdentifier: String, convertsTIFF: Bool
    ) -> CaptureSizeEvaluation {
        let isTIFF = UTType(typeIdentifier)?.conforms(to: .tiff) == true
        if data.count <= maxImageBytes || (isTIFF && !convertsTIFF) {
            return .accept(.image(data: data, typeIdentifier: typeIdentifier))
        }
        var byteCount = data.count
        if isTIFF, Self.imageCount(of: data) == 1,
            let png = ClipImageInfo.pngData(from: data, typeIdentifier: typeIdentifier)
        {
            if png.count <= maxImageBytes {
                return .accept(.image(data: png, typeIdentifier: UTType.png.identifier))
            }
            byteCount = png.count
        }
        return .skipOversized(
            OversizedCapture(kind: .image, byteCount: byteCount, limitBytes: maxImageBytes))
    }

    private static func imageCount(of data: Data) -> Int {
        CGImageSourceCreateWithData(data as CFData, nil).map(CGImageSourceGetCount) ?? 0
    }

    private func evaluateRich(
        richBytes: Int,
        persistedText: String?,
        plainCompanion: String?,
        original: PasteboardCapture.Payload
    ) -> CaptureSizeEvaluation {
        if richBytes <= maxRichPayloadBytes {
            if let persistedText, persistedText.utf8.count > maxTextBytes {
                return .skipOversized(
                    OversizedCapture(
                        kind: .text, byteCount: persistedText.utf8.count,
                        limitBytes: maxTextBytes))
            }
            return .accept(original)
        }
        if let plain = plainCompanion, plain.utf8.count <= maxTextBytes, !Self.isBlank(plain) {
            return .accept(.text(plain))
        }
        return .skipOversized(
            OversizedCapture(
                kind: .richText, byteCount: richBytes, limitBytes: maxRichPayloadBytes))
    }
}
