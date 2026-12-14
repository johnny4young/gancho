import Foundation
import Testing

@testable import ClipboardCore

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

    @Test("Unlimited limits accept arbitrarily large payloads")
    func unlimitedAcceptsAll() {
        let bigText = String(repeating: "z", count: CaptureSizeLimits.defaultMaxTextBytes + 100)
        #expect(CaptureSizeLimits.unlimited.evaluate(.text(bigText)) == .accept(.text(bigText)))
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
}
