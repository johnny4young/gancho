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

    /// With `convertsTIFF` false nothing is decoded: TIFFs up to
    /// `maxUnconvertedTIFFBytes` (defaulting to ``maxImageBytes``) pass through
    /// unchanged, and larger TIFFs are skipped without decoding.
    public func evaluate(
        _ payload: PasteboardCapture.Payload,
        convertsTIFF: Bool = true,
        maxUnconvertedTIFFBytes: Int? = nil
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
            return evaluateImage(
                data, typeIdentifier: typeIdentifier, convertsTIFF: convertsTIFF,
                maxUnconvertedTIFFBytes: maxUnconvertedTIFFBytes)
        case .fileReferences:
            return .accept(payload)
        }
    }

    /// An uncompressed TIFF over the cap is measured, and kept, as PNG: a single
    /// image, or one image stored at several resolutions (its largest). A
    /// multi-page TIFF is never cut down to its first page.
    private func evaluateImage(
        _ data: Data,
        typeIdentifier: String,
        convertsTIFF: Bool,
        maxUnconvertedTIFFBytes: Int?
    ) -> CaptureSizeEvaluation {
        let isTIFF = UTType(typeIdentifier)?.conforms(to: .tiff) == true
        if data.count <= maxImageBytes {
            return .accept(.image(data: data, typeIdentifier: typeIdentifier))
        }
        if isTIFF && !convertsTIFF {
            let ceiling = max(maxImageBytes, maxUnconvertedTIFFBytes ?? maxImageBytes)
            if data.count <= ceiling {
                return .accept(.image(data: data, typeIdentifier: typeIdentifier))
            }
            return .skipOversized(
                OversizedCapture(kind: .image, byteCount: data.count, limitBytes: ceiling))
        }
        var byteCount = data.count
        if isTIFF, let index = Self.representativeIndex(of: data),
            let png = ClipImageInfo.pngData(
                from: data, typeIdentifier: typeIdentifier, index: index)
        {
            if png.count <= maxImageBytes {
                return .accept(.image(data: png, typeIdentifier: UTType.png.identifier))
            }
            byteCount = png.count
        }
        return .skipOversized(
            OversizedCapture(kind: .image, byteCount: byteCount, limitBytes: maxImageBytes))
    }

    /// The only image, or the largest of several that share one aspect ratio at
    /// distinct whole-number scales and look the same when shrunk (1x/2x copies
    /// of a single image; scanned pages at mixed DPI are fractional or differ). Nil for
    /// anything else.
    private static func representativeIndex(of data: Data) -> Int? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
        let count = CGImageSourceGetCount(source)
        let sizes = (0..<count).compactMap { index -> (width: Int, height: Int)? in
            guard
                let properties = CGImageSourceCopyPropertiesAtIndex(source, index, options)
                    as? [CFString: Any],
                let width = properties[kCGImagePropertyPixelWidth] as? Int,
                let height = properties[kCGImagePropertyPixelHeight] as? Int,
                width > 0, height > 0
            else { return nil }
            return (width, height)
        }
        guard sizes.count == count, count > 0 else { return nil }
        if count == 1 { return 0 }
        let ratios = sizes.map { Double($0.width) / Double($0.height) }
        let sameAspect = ratios.allSatisfy { abs($0 / ratios[0] - 1) < 0.01 }
        guard sameAspect, Set(sizes.map(\.width)).count == count else { return nil }
        guard let smallest = sizes.indices.min(by: { sizes[$0].width < sizes[$1].width }),
            let largest = sizes.indices.max(by: { sizes[$0].width < sizes[$1].width }),
            let reference = miniature(source, index: largest)
        else { return nil }
        let sameContent = sizes.indices.allSatisfy {
            isIntegerMultiple(sizes[$0], of: sizes[smallest])
                && (miniature(source, index: $0).map { distance($0, reference) < 8 } ?? false)
        }
        return sameContent ? largest : nil
    }

    /// 1x/2x/3x copies are whole-number multiples of the smallest representation, within a pixel of rounding.
    private static func isIntegerMultiple(
        _ size: (width: Int, height: Int), of base: (width: Int, height: Int)
    ) -> Bool {
        let scale = max(1, Int((Double(size.width) / Double(base.width)).rounded()))
        return abs(size.width - scale * base.width) <= 1
            && abs(size.height - scale * base.height) <= 1
    }

    private static let miniatureSide = 32

    /// A tiny RGBA rendering used only to tell whether two images show the same content.
    private static func miniature(_ source: CGImageSource, index: Int) -> [UInt8]? {
        let options =
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: miniatureSide
            ] as CFDictionary
        let side = miniatureSide
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, options)
        else { return nil }
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                    bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(thumbnail, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? pixels : nil
    }

    /// Mean absolute difference per byte, on a 0...255 scale.
    private static func distance(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        zip(lhs, rhs).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(lhs.count)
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
