import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import ClipboardCore
@testable import GanchoKit

@Suite("CaptureSizeLimits — per-type capture caps and rich-text fallback")
struct CaptureSizeLimitsTests {
    @Test(
        "Accepts payloads within limits and skips oversized text or images with content-free metadata"
    )
    func enforcesTextAndImageCaps() {
        let limits = CaptureSizeLimits(
            maxTextBytes: 16,
            maxRichPayloadBytes: 32,
            maxImageBytes: 64)

        #expect(limits.evaluate(.text("short")) == .accept(.text("short")))
        #expect(limits.evaluate(.text("short")).isAccepted)
        #expect(!limits.evaluate(.text(String(repeating: "a", count: 20))).isAccepted)
        let bigText = String(repeating: "a", count: 20)
        #expect(
            limits.evaluate(.text(bigText))
                == .skipOversized(OversizedCapture(kind: .text, byteCount: 20, limitBytes: 16)))

        let okImage = Data(repeating: 0x1, count: 64)
        #expect(
            limits.evaluate(.image(data: okImage, typeIdentifier: "public.png"))
                == .accept(.image(data: okImage, typeIdentifier: "public.png")))
        let bigImage = Data(repeating: 0x2, count: 65)
        #expect(
            limits.evaluate(.image(data: bigImage, typeIdentifier: "public.png"))
                == .skipOversized(OversizedCapture(kind: .image, byteCount: 65, limitBytes: 64)))
    }

    @Test("Oversized RTF or HTML degrades to plain text when plain companion fits")
    func richTextDegradesToPlainBeforeSkipping() {
        let limits = CaptureSizeLimits(
            maxTextBytes: 16,
            maxRichPayloadBytes: 32,
            maxImageBytes: 64)

        let hugeRTF = Data(repeating: 0x7B, count: 40)
        #expect(
            limits.evaluate(.richText(rtf: hugeRTF, plainText: "fits"))
                == .accept(.text("fits")))

        let hugePlain = String(repeating: "x", count: 20)
        #expect(
            limits.evaluate(.richText(rtf: hugeRTF, plainText: hugePlain))
                == .skipOversized(OversizedCapture(kind: .richText, byteCount: 40, limitBytes: 32)))

        let hugeHTML = String(repeating: "<b>a</b>", count: 6)
        #expect(
            limits.evaluate(.html(source: hugeHTML, plainText: "plain"))
                == .accept(.text("plain")))
        #expect(
            limits.evaluate(.html(source: hugeHTML, plainText: nil))
                == .skipOversized(
                    OversizedCapture(
                        kind: .richText, byteCount: hugeHTML.utf8.count, limitBytes: 32)))
    }

    @Test(
        "Rejects rich payloads whose plain companion exceeds maxTextBytes or is blank/attachment-only"
    )
    func enforcesPlainCompanionLimitsAndBlankChecks() {
        let limits = CaptureSizeLimits(
            maxTextBytes: 16,
            maxRichPayloadBytes: 64,
            maxImageBytes: 64)

        // HTML <= 64 bytes whose persisted text exceeds maxTextBytes (16) must skip.
        let htmlWithinRichCap = String(repeating: "a", count: 24)
        #expect(
            limits.evaluate(.html(source: htmlWithinRichCap, plainText: nil))
                == .skipOversized(OversizedCapture(kind: .text, byteCount: 24, limitBytes: 16)))

        // RTF <= 64 bytes whose plainText exceeds maxTextBytes (16) must skip.
        let smallRTF = Data(repeating: 0x7B, count: 20)
        let bigPlain = String(repeating: "b", count: 24)
        #expect(
            limits.evaluate(.richText(rtf: smallRTF, plainText: bigPlain))
                == .skipOversized(OversizedCapture(kind: .text, byteCount: 24, limitBytes: 16)))

        // Oversized RTF with whitespace/object-replacement plain companion must skip, not insert junk.
        let hugeRTF = Data(repeating: 0x7B, count: 80)
        #expect(
            limits.evaluate(.richText(rtf: hugeRTF, plainText: "  \n\u{FFFC} "))
                == .skipOversized(OversizedCapture(kind: .richText, byteCount: 80, limitBytes: 64)))
    }

    @Test("An uncompressed TIFF over the image cap is measured and kept as PNG")
    func oversizedTIFFIsKeptAsPNG() throws {
        let tiff = try Self.solidTIFF(side: 128, orientation: 6)
        let tiffType = UTType.tiff.identifier
        let limits = CaptureSizeLimits(maxImageBytes: tiff.count - 1)
        guard
            case .accept(.image(let png, let type)) = limits.evaluate(
                .image(data: tiff, typeIdentifier: tiffType))
        else {
            Issue.record("a TIFF whose PNG fits must be accepted")
            return
        }
        #expect(type == UTType.png.identifier)
        #expect(png.count < tiff.count)
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        #expect(properties?[kCGImagePropertyOrientation] as? Int == 6)

        // Measuring only never decodes: the TIFF passes through for a later conversion.
        #expect(
            limits.evaluate(.image(data: tiff, typeIdentifier: tiffType), convertsTIFF: false)
                == .accept(.image(data: tiff, typeIdentifier: tiffType)))
        let fits = CaptureSizeLimits(maxImageBytes: tiff.count)
        #expect(
            fits.evaluate(.image(data: tiff, typeIdentifier: tiffType))
                == .accept(.image(data: tiff, typeIdentifier: tiffType)))
    }

    @Test("A multi-image TIFF over the cap is skipped, never cut to its first image")
    func multiImageTIFFIsNotTruncated() throws {
        let tiff = try Self.solidTIFF(side: 128, frames: 2)
        let limits = CaptureSizeLimits(maxImageBytes: tiff.count - 1)
        #expect(
            limits.evaluate(.image(data: tiff, typeIdentifier: UTType.tiff.identifier))
                == .skipOversized(
                    OversizedCapture(
                        kind: .image, byteCount: tiff.count, limitBytes: tiff.count - 1)))
    }

    @Test("A multi-resolution TIFF of one image is kept as PNG of its largest representation")
    func multiResolutionTIFFKeepsTheLargestRepresentation() throws {
        let tiff = try Self.tiff(
            frames: [(side: 64, red: 0.2), (side: 128, red: 0.2)])
        let limits = CaptureSizeLimits(maxImageBytes: tiff.count - 1)
        guard
            case .accept(.image(let png, let type)) = limits.evaluate(
                .image(data: tiff, typeIdentifier: UTType.tiff.identifier))
        else {
            Issue.record("a 1x/2x TIFF whose largest PNG fits must be accepted")
            return
        }
        #expect(type == UTType.png.identifier)
        #expect(ClipImageInfo.pixelSize(of: png).map { [$0.width, $0.height] } == [128, 128])
    }

    @Test("Equal-size TIFF pages with different content are still skipped")
    func equalSizePagesAreNotMultiResolution() throws {
        let tiff = try Self.tiff(frames: [(side: 128, red: 0.2), (side: 128, red: 0.9)])
        let limits = CaptureSizeLimits(maxImageBytes: tiff.count - 1)
        #expect(
            limits.evaluate(.image(data: tiff, typeIdentifier: UTType.tiff.identifier))
                == .skipOversized(
                    OversizedCapture(
                        kind: .image, byteCount: tiff.count, limitBytes: tiff.count - 1)))
    }

    private static func solidTIFF(side: Int, frames: Int = 1, orientation: Int = 1) throws -> Data {
        try tiff(
            frames: Array(repeating: (side: side, red: 0.2), count: frames),
            orientation: orientation)
    }

    private static func tiff(
        frames: [(side: Int, red: CGFloat)], orientation: Int = 1
    ) throws -> Data {
        let output = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(
                output, UTType.tiff.identifier as CFString, frames.count, nil))
        let properties = [kCGImagePropertyOrientation: orientation] as CFDictionary
        for frame in frames {
            let context = try #require(
                CGContext(
                    data: nil, width: frame.side, height: frame.side, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(red: frame.red, green: 0.6, blue: 0.3, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: frame.side, height: frame.side))
            CGImageDestinationAddImage(
                destination, try #require(context.makeImage()), properties)
        }
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }
}
