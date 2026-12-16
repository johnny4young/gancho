#if os(macOS)
    import AppKit
    import Foundation
    import Testing

    @testable import ClipboardCore

    /// The format-negotiation order in `NSPasteboardReader.selectPayload` is a
    /// correctness contract: file refs > image (png > tiff) > RTF > HTML > text.
    /// A rich payload carries the pasteboard's plain string as-is — including
    /// `nil`/empty when none was offered; downstream reads that companion
    /// (never the RTF/HTML source), falling back to empty text. These pin both
    /// the order and the plain-companion pass-through so a regression fails here.
    @Suite("Pasteboard fidelity negotiation")
    struct PasteboardFidelityTests {
        private let png = Data([0x89, 0x50, 0x4E, 0x47])
        private let tiff = Data([0x49, 0x49, 0x2A])
        private let rtf = Data([0x7B, 0x5C])  // "{\"

        @Test("File references win over every other representation")
        func fileReferencesWin() {
            // A non-image path stays a reference; it must beat a co-present image.
            let url = URL(fileURLWithPath: "/tmp/doc.txt")
            let payload = NSPasteboardReader.selectPayload(
                fileURLs: [url], png: png, tiff: tiff, rtf: rtf, html: "<b>x</b>", plain: "x")
            #expect(payload == .fileReferences([url]))
        }

        @Test("PNG beats TIFF and every text form")
        func pngWins() {
            let payload = NSPasteboardReader.selectPayload(
                fileURLs: [], png: png, tiff: tiff, rtf: rtf, html: "<b>x</b>", plain: "x")
            #expect(payload == .image(data: png, typeIdentifier: "public.png"))
        }

        @Test("TIFF wins when there is no PNG")
        func tiffWins() {
            let payload = NSPasteboardReader.selectPayload(
                fileURLs: [], png: nil, tiff: tiff, rtf: rtf, html: "<b>x</b>", plain: "x")
            #expect(payload == .image(data: tiff, typeIdentifier: "public.tiff"))
        }

        @Test("RTF wins over HTML and text, and carries the plain companion")
        func rtfWinsWithPlain() {
            let payload = NSPasteboardReader.selectPayload(
                fileURLs: [], png: nil, tiff: nil, rtf: rtf, html: "<b>hi</b>", plain: "hi")
            #expect(payload == .richText(rtf: rtf, plainText: "hi"))
        }

        @Test("HTML wins over text, and carries the plain companion")
        func htmlWinsWithPlain() {
            let payload = NSPasteboardReader.selectPayload(
                fileURLs: [], png: nil, tiff: nil, rtf: nil, html: "<b>hi</b>", plain: "hi")
            #expect(payload == .html(source: "<b>hi</b>", plainText: "hi"))
        }

        @Test("A rich payload still wins with no plain companion — carried through as nil/empty")
        func richWithoutPlainCompanion() {
            // RTF/HTML present but the pasteboard offered no plain string, or an
            // empty one. The rich format still wins (it beats the absent text),
            // and the companion is passed through verbatim (nil stays nil, ""
            // stays "") — never synthesized by parsing the rich source.
            // Downstream (ClipItemFactory) reads `plainText ?? ""`, so nil and ""
            // are equivalent there; these pin that the reader doesn't drop or
            // fabricate the companion.
            #expect(
                NSPasteboardReader.selectPayload(
                    fileURLs: [], png: nil, tiff: nil, rtf: rtf, html: nil, plain: nil)
                    == .richText(rtf: rtf, plainText: nil))
            #expect(
                NSPasteboardReader.selectPayload(
                    fileURLs: [], png: nil, tiff: nil, rtf: rtf, html: nil, plain: "")
                    == .richText(rtf: rtf, plainText: ""))
            #expect(
                NSPasteboardReader.selectPayload(
                    fileURLs: [], png: nil, tiff: nil, rtf: nil, html: "<b>x</b>", plain: nil)
                    == .html(source: "<b>x</b>", plainText: nil))
            #expect(
                NSPasteboardReader.selectPayload(
                    fileURLs: [], png: nil, tiff: nil, rtf: nil, html: "<b>x</b>", plain: "")
                    == .html(source: "<b>x</b>", plainText: ""))
        }

        @Test("Plain text alone becomes a text payload")
        func plainTextAlone() {
            let payload = NSPasteboardReader.selectPayload(
                fileURLs: [], png: nil, tiff: nil, rtf: nil, html: nil, plain: "just text")
            #expect(payload == .text("just text"))
        }

        @Test("Nothing usable — empty plain and no rich forms — yields nil, not empty text")
        func emptyYieldsNil() {
            #expect(
                NSPasteboardReader.selectPayload(
                    fileURLs: [], png: nil, tiff: nil, rtf: nil, html: nil, plain: "") == nil)
            #expect(
                NSPasteboardReader.selectPayload(
                    fileURLs: [], png: nil, tiff: nil, rtf: nil, html: nil, plain: nil) == nil)
        }

        @Test("Lazy read materializes only the winning representation (plus plain text for rich)")
        func lazyReadOnlyMaterializesWinningRepresentation() {
            let pngBytes = Data([0x89, 0x50, 0x4E, 0x47])
            let tiffBytes = Data([0x49, 0x49, 0x2A, 0x00])
            let rtfBytes = Data(#"{\rtf1 hi}"#.utf8)

            // When PNG + TIFF + RTF + HTML + string are all offered, only PNG is read.
            let imageSource = CountingPasteboardSource(
                types: [.png, .tiff, .rtf, .html, .string],
                dataByType: [.png: pngBytes, .tiff: tiffBytes, .rtf: rtfBytes],
                stringByType: [.html: "<b>hi</b>", .string: "hi"])
            let imagePayload = NSPasteboardReader.readPayload(from: imageSource)
            #expect(imagePayload == .image(data: pngBytes, typeIdentifier: "public.png"))
            #expect(imageSource.readTypes == [.png])

            // When RTF + HTML + string are offered, only RTF and plain text are read (not HTML).
            let richSource = CountingPasteboardSource(
                types: [.rtf, .html, .string],
                dataByType: [.rtf: rtfBytes],
                stringByType: [.html: "<b>hi</b>", .string: "hi"])
            let richPayload = NSPasteboardReader.readPayload(from: richSource)
            #expect(richPayload == .richText(rtf: rtfBytes, plainText: "hi"))
            #expect(richSource.readTypes == [.rtf, .string])
        }

        @Test("Lazy read falls through when a higher-priority type yields nil or empty data")
        func lazyReadFallsThroughOnEmptyOrNilRepresentation() {
            let tiffBytes = Data([0x49, 0x49, 0x2A, 0x00])
            let emptyPNGSource = CountingPasteboardSource(
                types: [.png, .tiff, .string],
                dataByType: [.png: Data(), .tiff: tiffBytes],
                stringByType: [.string: "fallback"])
            #expect(
                NSPasteboardReader.readPayload(from: emptyPNGSource)
                    == .image(data: tiffBytes, typeIdentifier: "public.tiff"))

            let emptyRTFSource = CountingPasteboardSource(
                types: [.rtf, .html, .string],
                dataByType: [.rtf: Data()],
                stringByType: [.html: "<b>ok</b>", .string: "ok"])
            #expect(
                NSPasteboardReader.readPayload(from: emptyRTFSource)
                    == .html(source: "<b>ok</b>", plainText: "ok"))
        }

        @Test("Notch-shelf accepted JPEG, HEIC, and URL-only sources read valid payloads")
        func readsJPEGHEICAndURLPayloads() {
            let jpegType = NSPasteboard.PasteboardType("public.jpeg")
            let heicType = NSPasteboard.PasteboardType("public.heic")
            let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0])
            let heicBytes = Data([0x00, 0x00, 0x00, 0x18])

            let jpegSource = CountingPasteboardSource(
                types: [jpegType],
                dataByType: [jpegType: jpegBytes])
            #expect(
                NSPasteboardReader.readPayload(from: jpegSource)
                    == .image(data: jpegBytes, typeIdentifier: "public.jpeg"))

            let heicSource = CountingPasteboardSource(
                types: [heicType],
                dataByType: [heicType: heicBytes])
            #expect(
                NSPasteboardReader.readPayload(from: heicSource)
                    == .image(data: heicBytes, typeIdentifier: "public.heic"))

            let urlSource = CountingPasteboardSource(
                types: [.URL],
                stringByType: [.URL: "https://gancho.app"])
            #expect(
                NSPasteboardReader.readPayload(from: urlSource)
                    == .text("https://gancho.app"))
        }

        @Test("allTypes unions types across every pasteboard item")
        func allTypesUnionsMultiItemPasteboard() {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            let first = NSPasteboardItem()
            first.setString("plain", forType: .string)
            let second = NSPasteboardItem()
            second.setString(
                "1", forType: NSPasteboard.PasteboardType(SensitivePasteboardTypes.concealed))
            pasteboard.writeObjects([first, second])

            let types = NSPasteboardReader.allTypes(on: pasteboard)
            #expect(types.contains("public.utf8-plain-text"))
            #expect(types.contains(SensitivePasteboardTypes.concealed))
        }
    }

    private final class CountingPasteboardSource: PasteboardRepresentationSource {
        let availableTypes: Set<NSPasteboard.PasteboardType>
        let urls: [URL]
        let dataByType: [NSPasteboard.PasteboardType: Data]
        let stringByType: [NSPasteboard.PasteboardType: String]
        private(set) var readTypes: [NSPasteboard.PasteboardType] = []

        init(
            types: Set<NSPasteboard.PasteboardType>,
            urls: [URL] = [],
            dataByType: [NSPasteboard.PasteboardType: Data] = [:],
            stringByType: [NSPasteboard.PasteboardType: String] = [:]
        ) {
            self.availableTypes = types
            self.urls = urls
            self.dataByType = dataByType
            self.stringByType = stringByType
        }

        func fileURLs() -> [URL] {
            readTypes.append(.fileURL)
            return urls
        }

        func data(forType type: NSPasteboard.PasteboardType) -> Data? {
            readTypes.append(type)
            return dataByType[type]
        }

        func string(forType type: NSPasteboard.PasteboardType) -> String? {
            readTypes.append(type)
            return stringByType[type]
        }
    }
#endif
