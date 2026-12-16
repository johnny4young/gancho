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

        // Measuring only never decodes: over the default ceiling it skips without decoding,
        // while an explicit raw ceiling allows pass-through for later conversion.
        #expect(
            limits.evaluate(.image(data: tiff, typeIdentifier: tiffType), convertsTIFF: false)
                == .skipOversized(
                    OversizedCapture(
                        kind: .image, byteCount: tiff.count, limitBytes: tiff.count - 1)))
        #expect(
            limits.evaluate(
                .image(data: tiff, typeIdentifier: tiffType), convertsTIFF: false,
                maxUnconvertedTIFFBytes: tiff.count)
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
            frames: [
                Frame(width: 150, height: 200, stripes: .vertical, dpi: 72),
                Frame(width: 300, height: 400, stripes: .vertical, dpi: 144)
            ])
        let limits = CaptureSizeLimits(maxImageBytes: tiff.count - 1)
        guard
            case .accept(.image(let png, let type)) = limits.evaluate(
                .image(data: tiff, typeIdentifier: UTType.tiff.identifier))
        else {
            Issue.record("a 1x/2x TIFF whose largest PNG fits must be accepted")
            return
        }
        #expect(type == UTType.png.identifier)
        #expect(ClipImageInfo.pixelSize(of: png).map { [$0.width, $0.height] } == [300, 400])
    }

    @Test("Equal-size TIFF pages with different content are still skipped")
    func equalSizePagesAreNotMultiResolution() throws {
        let tiff = try Self.tiff(
            frames: [Frame(width: 128, height: 128), Frame(width: 128, height: 128, red: 0.9)])
        #expect(Self.isSkipped(tiff))
    }

    @Test("Pages of one sheet at different DPI are not mistaken for resolutions of one image")
    func mixedDPIPagesAreSkipped() throws {
        let tiff = try Self.tiff(
            frames: [
                Frame(width: 300, height: 400, stripes: .vertical, dpi: 300),
                Frame(width: 150, height: 200, stripes: .horizontal, dpi: 150)
            ])
        #expect(Self.isSkipped(tiff))
    }

    @Test("A 1x/2x/3x Retina multi-resolution TIFF converts its 3x representation to PNG")
    func threeScaleRetinaTIFFKeepsLargestRepresentation() throws {
        let tiff = try Self.tiff(
            frames: [
                Frame(width: 100, height: 150, stripes: .vertical, dpi: 72),
                Frame(width: 200, height: 300, stripes: .vertical, dpi: 144),
                Frame(width: 300, height: 450, stripes: .vertical, dpi: 216)
            ])
        let limits = CaptureSizeLimits(maxImageBytes: tiff.count - 1)
        guard
            case .accept(.image(let png, let type)) = limits.evaluate(
                .image(data: tiff, typeIdentifier: UTType.tiff.identifier))
        else {
            Issue.record("a 1x/2x/3x TIFF whose largest PNG fits must be accepted")
            return
        }
        #expect(type == UTType.png.identifier)
        #expect(ClipImageInfo.pixelSize(of: png).map { [$0.width, $0.height] } == [300, 450])
    }

    @Test("Look-alike pages at a fractional scale are not resolutions of one image")
    func fractionalScalePagesAreSkipped() throws {
        let tiff = try Self.tiff(
            frames: [
                Frame(width: 300, height: 450, stripes: .vertical, dpi: 300),
                Frame(width: 200, height: 300, stripes: .vertical, dpi: 200)
            ])
        #expect(Self.isSkipped(tiff))
    }

    private static func isSkipped(_ tiff: Data) -> Bool {
        let limits = CaptureSizeLimits(maxImageBytes: tiff.count - 1)
        return limits.evaluate(.image(data: tiff, typeIdentifier: UTType.tiff.identifier))
            == .skipOversized(
                OversizedCapture(kind: .image, byteCount: tiff.count, limitBytes: tiff.count - 1))
    }

    private enum Stripes { case none, vertical, horizontal }

    private struct Frame {
        var width: Int
        var height: Int
        var red: CGFloat = 0.2
        var stripes: Stripes = .none
        var dpi: Int?
    }

    private static func solidTIFF(side: Int, frames: Int = 1, orientation: Int = 1) throws -> Data {
        try tiff(
            frames: Array(repeating: Frame(width: side, height: side), count: frames),
            orientation: orientation)
    }

    private static func tiff(frames: [Frame], orientation: Int = 1) throws -> Data {
        let output = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(
                output, UTType.tiff.identifier as CFString, frames.count, nil))
        for frame in frames {
            let context = try #require(
                CGContext(
                    data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let bounds = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
            context.setFillColor(red: frame.red, green: 0.6, blue: 0.3, alpha: 1)
            context.fill(bounds)
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            for band in stride(from: 0, to: 8, by: 2) {
                let step = CGFloat(band) / 8
                switch frame.stripes {
                case .none: break
                case .vertical:
                    context.fill(
                        CGRect(
                            x: step * bounds.width, y: 0, width: bounds.width / 8,
                            height: bounds.height))
                case .horizontal:
                    context.fill(
                        CGRect(
                            x: 0, y: step * bounds.height, width: bounds.width,
                            height: bounds.height / 8))
                }
            }
            var properties: [CFString: Any] = [kCGImagePropertyOrientation: orientation]
            if let dpi = frame.dpi {
                properties[kCGImagePropertyDPIWidth] = dpi
                properties[kCGImagePropertyDPIHeight] = dpi
            }
            CGImageDestinationAddImage(
                destination, try #require(context.makeImage()), properties as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }
}
