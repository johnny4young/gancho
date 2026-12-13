import Foundation
import GanchoKit
import Testing

@testable import ClipboardCore

#if canImport(AppKit)
    import AppKit
#elseif canImport(UIKit)
    import UIKit
#endif

@Suite("Rich text — the words inside stored RTF")
struct RichTextTests {
    private func rtf(_ text: String) throws -> Data {
        let attributed = NSAttributedString(string: text)
        return try attributed.data(
            from: NSRange(location: 0, length: attributed.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    }

    @Test("RTF decodes to its words, never to its markup")
    func decodesWords() throws {
        let data = try rtf("Hola, señor 🪝\nsecond line")

        let plain = try #require(RichText.plainText(ofRTF: data))
        #expect(plain == "Hola, señor 🪝\nsecond line")
        #expect(!plain.contains("\\rtf"))
    }

    @Test("The paragraph break that closes a document is not part of the text")
    func dropsClosingBreak() throws {
        #expect(RichText.plainText(ofRTF: try rtf("one line\n")) == "one line")
    }

    @Test("Bytes that are not RTF, or hold no text, have no plain form")
    func rejectsNonText() throws {
        #expect(RichText.plainText(ofRTF: Data([0x89, 0x50, 0x4E, 0x47])) == nil)
        #expect(RichText.plainText(ofRTF: try rtf("\n")) == nil)
    }

    @Test("Content exposes text for plain and rich clips only")
    func contentPlainText() throws {
        #expect(ClipContent.text("plain").plainText == "plain")
        #expect(
            ClipContent.binary(data: try rtf("rich"), typeIdentifier: "public.rtf").plainText
                == "rich")
        #expect(
            ClipContent.binary(data: Data([1, 2, 3]), typeIdentifier: "public.png").plainText
                == nil)
        #expect(ClipContent.fileReferences(["/tmp/a.txt"]).plainText == nil)
    }
}
