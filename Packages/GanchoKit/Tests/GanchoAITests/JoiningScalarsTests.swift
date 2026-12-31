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

    @Test("Maps UTF-16 ranges accurately around emoji, ZWJ sequences, and combining marks")
    func mapsUTF16RangesAccurately() throws {
        let raw = "👨‍👩‍👧‍👦 AKIA\u{200B}IOSFODNN7EXAMPLE 😀"
        let stripped = try #require(JoiningScalars.strip(from: raw))
        let matchRange = try #require(stripped.text.range(of: "AKIAIOSFODNN7EXAMPLE"))
        let nsRange = NSRange(matchRange, in: stripped.text)

        let rawRange = try #require(stripped.rawRange(for: nsRange))
        #expect(JoiningScalars.slice(raw, range: rawRange) == "AKIA\u{200B}IOSFODNN7EXAMPLE")
    }

    @Test("Absorbs surrounding non-combining stripped scalars without stealing preceding marks")
    func absorbsSurroundingWithoutStealingPrecedingMarks() throws {
        let trailing = "AKIA\u{200B}IOSFODNN7EXAMPLE\u{200D} ok"
        let strippedTrailing = try #require(JoiningScalars.strip(from: trailing))
        let keyRange = try #require(strippedTrailing.text.range(of: "AKIAIOSFODNN7EXAMPLE"))
        let absorbed = try #require(
            strippedTrailing.rawRangeAbsorbingSurroundingStripped(
                for: NSRange(keyRange, in: strippedTrailing.text), in: trailing))
        #expect(
            JoiningScalars.slice(trailing, range: absorbed)
                == "AKIA\u{200B}IOSFODNN7EXAMPLE\u{200D}"
        )

        let leading = "\u{0301}AKIAIOSFODNN7EXAMPLE"
        let strippedLeading = try #require(JoiningScalars.strip(from: leading))
        let leadingKey = try #require(strippedLeading.text.range(of: "AKIAIOSFODNN7EXAMPLE"))
        let absorbedLeading = try #require(
            strippedLeading.rawRangeAbsorbingSurroundingStripped(
                for: NSRange(leadingKey, in: strippedLeading.text), in: leading))
        #expect(JoiningScalars.slice(leading, range: absorbedLeading) == leading)

        let leadingFiller = " \u{3164}AKIAIOSFODNN7EXAMPLE"
        let strippedFiller = try #require(JoiningScalars.strip(from: leadingFiller))
        let fillerKey = try #require(strippedFiller.text.range(of: "AKIAIOSFODNN7EXAMPLE"))
        let absorbedFiller = try #require(
            strippedFiller.rawRangeAbsorbingSurroundingStripped(
                for: NSRange(fillerKey, in: strippedFiller.text), in: leadingFiller))
        #expect(
            JoiningScalars.slice(leadingFiller, range: absorbedFiller)
                == "\u{3164}AKIAIOSFODNN7EXAMPLE")

        let precededByMark = "cafe\u{0301}4111\u{200B}111111111111"
        let strippedMark = try #require(JoiningScalars.strip(from: precededByMark))
        let cardRange = try #require(strippedMark.text.range(of: "4111111111111111"))
        let absorbedCard = try #require(
            strippedMark.rawRangeAbsorbingSurroundingStripped(
                for: NSRange(cardRange, in: strippedMark.text), in: precededByMark))
        #expect(
            JoiningScalars.slice(precededByMark, range: absorbedCard) == "4111\u{200B}111111111111")

        let markThenZWSP = "cafe\u{0301}\u{200B}4111\u{200B}111111111111"
        let strippedBoth = try #require(JoiningScalars.strip(from: markThenZWSP))
        let bothCardRange = try #require(strippedBoth.text.range(of: "4111111111111111"))
        let absorbedBoth = try #require(
            strippedBoth.rawRangeAbsorbingSurroundingStripped(
                for: NSRange(bothCardRange, in: strippedBoth.text), in: markThenZWSP))
        #expect(
            JoiningScalars.slice(markThenZWSP, range: absorbedBoth)
                == "\u{200B}4111\u{200B}111111111111")
    }

    @Test("Handles 64K combining-mark storm, Hangul, surrogate pairs, and ZWJ emoji")
    func handlesLargeUnicodeInputs() {
        let combiningStorm = String(repeating: "a\u{0301}\u{200B}", count: 16_000)
        #expect(JoiningScalars.strip(from: combiningStorm)?.text.count == 16_000)

        let hangul = String(repeating: "한글\u{3164}", count: 4_000)
        #expect(JoiningScalars.strip(from: hangul)?.text.count == 8_000)

        let emoji = String(repeating: "👨‍👩‍👧‍👦😀", count: 2_000)
        let strippedEmoji = JoiningScalars.strip(from: emoji)
        #expect(strippedEmoji != nil)
        #expect(strippedEmoji?.utf16RawStarts.count == strippedEmoji?.text.utf16.count)
    }
}
