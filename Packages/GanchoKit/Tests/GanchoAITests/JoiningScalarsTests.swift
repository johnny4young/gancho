import Foundation
import Testing

@testable import GanchoAI

@Suite("JoiningScalars — invisible and joining scalar stripping")
struct JoiningScalarsTests {
    private static let targetScalars: [Unicode.Scalar] = [
        "\u{00AD}", "\u{0301}", "\u{034F}", "\u{0600}", "\u{0605}", "\u{061C}",
        "\u{115F}", "\u{1160}", "\u{180E}", "\u{200B}", "\u{200C}", "\u{200D}",
        "\u{202E}", "\u{2060}", "\u{20E3}", "\u{2800}", "\u{3164}", "\u{FE0F}", "\u{FEFF}",
        "\u{FFA0}", "\u{1F3FD}"
    ]

    @Test("Pure ASCII, clean Spanish prose, and all-invisible inputs return nil")
    func returnsNilWhenUnchangedOrEmpty() {
        #expect(JoiningScalars.strip(from: "") == nil)
        #expect(JoiningScalars.strip(from: "AKIAIOSFODNN7EXAMPLE") == nil)
        #expect(JoiningScalars.strip(from: "La reunión se movió para el jueves") == nil)
        #expect(JoiningScalars.strip(from: "\u{200B}\u{200D}\u{FEFF}") == nil)
    }

    @Test("All target invisible, combining, filler, and modifier scalars are stripped")
    func stripsAllTargetScalars() {
        for scalar in Self.targetScalars {
            let raw = "a\(scalar)b"
            let stripped = JoiningScalars.strip(from: raw)
            #expect(stripped?.text == "ab", "failed to strip U+\(String(scalar.value, radix: 16))")
        }
    }

    @Test("Control characters are stripped, line breaks and tabs are not")
    func controls() {
        for scalar in ["\u{00}", "\u{08}", "\u{1F}", "\u{7F}", "\u{9F}"] {
            #expect(JoiningScalars.strip(from: "a\(scalar)b")?.text == "ab")
        }
        for scalar in ["\t", "\n", "\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}"] {
            #expect(JoiningScalars.strip(from: "a\(scalar)b") == nil)
        }
    }

    @Test("Maps a match back to its raw span past emoji, ZWJ sequences and marks")
    func mapsRawRanges() throws {
        let raw = "👨‍👩‍👧‍👦 cafe\u{0301} AKIA\u{200B}IOSFODNN7EXAMPLE\u{0301} 😀"
        let stripped = try #require(JoiningScalars.strip(from: raw))
        let key = (stripped.text as NSString).range(of: "AKIAIOSFODNN7EXAMPLE")
        let emoji = (stripped.text as NSString).range(of: "😀")
        let source = raw as NSString
        #expect(
            source.substring(with: stripped.rawRange(for: key)) == "AKIA\u{200B}IOSFODNN7EXAMPLE")
        #expect(source.substring(with: stripped.rawRange(for: emoji)) == "😀")
    }
}
