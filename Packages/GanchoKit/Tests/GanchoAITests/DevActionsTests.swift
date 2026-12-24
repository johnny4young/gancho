import Foundation
import GanchoKit
import Testing

@testable import GanchoAI

@Suite("Dev actions — offline transforms")
struct DevActionsTests {
    @Test("JWT decode prints header, claims, and readable expiry")
    func jwtDecode() throws {
        // {"alg":"HS256"} . {"sub":"1","exp":1500000000} . sig — exp in 2017.
        let jwt =
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIiwiZXhwIjoxNTAwMDAwMDAwfQ.c2ln"
        let output = try DevActions.run(.decodeJWT, on: jwt)
        #expect(output.contains("HS256"))
        #expect(output.contains("\"sub\" : \"1\""))
        #expect(output.contains("2017"))
        #expect(output.contains("EXPIRED"))
    }

    @Test("Invalid JWT throws notApplicable, never garbage")
    func jwtInvalid() {
        #expect(throws: DevActions.ActionError.self) {
            _ = try DevActions.run(.decodeJWT, on: "1.2.3")
        }
    }

    @Test("JSON pretty and minify round-trip while preserving key order")
    func jsonRoundTrip() throws {
        let minified = #"{"b":2,"a":[1,2]}"#
        let pretty = try DevActions.run(.jsonPretty, on: minified)
        #expect(
            pretty == """
                {
                  "b": 2,
                  "a": [
                    1,
                    2
                  ]
                }
                """)
        let back = try DevActions.run(.jsonMinify, on: pretty)
        #expect(back == minified)
    }

    @Test("JSON pretty and minify preserve duplicate keys and exact numeric literals")
    func jsonLosslessDuplicatesAndNumbers() throws {
        let source =
            #"{"b":2,"a":1,"b":3,"n":1.0,"p":19.99,"exp":1e3,"neg":-0,"big":1234567890123456789012345}"#
        let pretty = try DevActions.run(.jsonPretty, on: source)
        let expectedPretty = """
            {
              "b": 2,
              "a": 1,
              "b": 3,
              "n": 1.0,
              "p": 19.99,
              "exp": 1e3,
              "neg": -0,
              "big": 1234567890123456789012345
            }
            """
        #expect(pretty == expectedPretty)
        #expect(try DevActions.run(.jsonMinify, on: pretty) == source)
        #expect(try DevActions.run(.jsonMinify, on: source) == source)
    }

    @Test("JSON pretty and minify strip leading UTF-8 BOM and keep empty containers compact")
    func jsonBOMAndEmptyContainers() throws {
        let withBOM =
            "\u{FEFF}  {\r\n  \"obj\" : { \t\n },\r\n  \"arr\" : [  ],\r\n  \"nested\" : [ { } ]\r\n}  "
        let expectedPretty = """
            {
              "obj": {},
              "arr": [],
              "nested": [
                {}
              ]
            }
            """
        #expect(try DevActions.run(.jsonPretty, on: withBOM) == expectedPretty)
        #expect(
            try DevActions.run(.jsonMinify, on: withBOM)
                == #"{"obj":{},"arr":[],"nested":[{}]}"#)
        #expect(try DevActions.run(.jsonPretty, on: "\u{FEFF}{ }") == "{}")
        #expect(try DevActions.run(.jsonPretty, on: " [ \r\n ] ") == "[]")
        #expect(try DevActions.run(.jsonMinify, on: "\u{FEFF}{ \"a\" : 1 }") == #"{"a":1}"#)
    }

    @Test(
        "JSON pretty and minify keep strings with structural tokens, escapes, and UTF-8 untouched")
    func jsonPreservesStringContentsVerbatim() throws {
        let source =
            #"{"s":"a { b } [ c ] , : \" \\ \/ \u0041 ñ 🪝","bs":"ends with \\","lit":[true,false,null]}"#
        let pretty = try DevActions.run(.jsonPretty, on: source)
        #expect(pretty.contains(#""s": "a { b } [ c ] , : \" \\ \/ \u0041 ñ 🪝""#))
        #expect(pretty.contains(#""bs": "ends with \\""#))
        #expect(try DevActions.run(.jsonMinify, on: pretty) == source)
    }

    @Test("Sort JSON keys reorders members without rewriting them")
    func jsonSortKeys() throws {
        let source =
            #"{"b":19.99,"a10":{"z":1.0,"y":[{"d":"\/","C":"},{:"}]},"\u0063":0,"a2":[2,1],"b":1e3}"#
        let sorted = try DevActions.run(.jsonSortKeys, on: source)
        #expect(
            try DevActions.run(.jsonMinify, on: sorted)
                == #"{"a2":[2,1],"a10":{"y":[{"C":"},{:","d":"\/"}],"z":1.0},"b":19.99,"b":1e3,"\u0063":0}"#
        )
        #expect(
            try DevActions.run(.jsonSortKeys, on: #"{"b":{},"a":[]}"#) == """
                {
                  "a": [],
                  "b": {}
                }
                """)
    }

    @Test("JSON actions drop the trailing commas the parser accepts")
    func jsonTrailingCommas() throws {
        let source = #"{"b":[[1,],],"a":{"s":",}",},}"#
        let minified = try DevActions.run(.jsonMinify, on: source)
        #expect(minified == #"{"b":[[1]],"a":{"s":",}"}}"#)
        #expect(
            try DevActions.run(.jsonPretty, on: source)
                == DevActions.run(.jsonPretty, on: minified))
        #expect(
            try DevActions.run(.jsonSortKeys, on: source)
                == DevActions.run(.jsonSortKeys, on: minified))
        #expect(try DevActions.run(.jsonPretty, on: "[1 ,\n]") == "[\n  1\n]")
    }

    @Test(
        "JSON formatting actions reject invalid JSON and top-level fragments",
        arguments: [
            DevActions.ActionID.jsonPretty, .jsonMinify, .jsonSortKeys
        ])
    func jsonInvalidInputThrowsNotApplicable(action: DevActions.ActionID) {
        for invalid in ["", "{invalid", #"{"a":}"#, #"{"a":1"#, #""just a string""#, "42", "true"] {
            #expect(throws: DevActions.ActionError.notApplicable("not valid JSON")) {
                _ = try DevActions.run(action, on: invalid)
            }
        }
    }

    @Test("JSON actions keep URLs readable instead of escaping every slash")
    func jsonKeepsSlashes() throws {
        let source = #"{"url":"https://gancho.app/docs"}"#
        #expect(try DevActions.run(.jsonMinify, on: source) == source)
        #expect(try DevActions.run(.jsonPretty, on: source).contains("https://gancho.app/docs"))
        #expect(try DevActions.run(.jsonEscape, on: "a/b") == #""a/b""#)
    }

    @Test("Base64 encode/decode round-trip, invalid input throws")
    func base64() throws {
        let encoded = try DevActions.run(.base64Encode, on: "gancho ñ 🪝")
        #expect(try DevActions.run(.base64Decode, on: encoded) == "gancho ñ 🪝")
        #expect(throws: DevActions.ActionError.self) {
            _ = try DevActions.run(.base64Decode, on: "!!! not base64 !!!")
        }
    }

    @Test("URL parse tabulates query parameters")
    func urlParse() throws {
        let output = try DevActions.run(
            .parseURL, on: "https://example.com:8080/path?a=1&b=two#frag")
        #expect(output.contains("host: example.com"))
        #expect(output.contains("port: 8080"))
        #expect(output.contains("a = 1"))
        #expect(output.contains("b = two"))
        #expect(output.contains("fragment: frag"))
    }

    @Test(
        "Color conversion emits all three forms from any input form",
        arguments: ["#FF6B35", "rgb(255, 107, 53)", "hsl(16, 100%, 60%)"])
    func colorConvert(input: String) throws {
        let output = try DevActions.run(.convertColor, on: input)
        #expect(output.contains("hex: #"))
        #expect(output.contains("rgb: rgb("))
        #expect(output.contains("hsl: hsl("))
    }

    @Test("Convert color adds the Swift line and reads 8-digit hex as #RRGGBBAA")
    func colorSwiftAndAlpha() throws {
        let teal = try DevActions.run(.convertColor, on: "#008080")
        #expect(teal.contains("swift: Color(red: 0, green: 0.502, blue: 0.502)"))
        let half = try DevActions.run(.convertColor, on: "#00808080")
        #expect(half.contains("rgb: rgba(0, 128, 128, 0.502)"), "not the grey the old parser read")
    }

    @Test("Hex→RGB→HSL specific values stay exact")
    func colorExactness() throws {
        let output = try DevActions.run(.convertColor, on: "#FF0000")
        #expect(output.contains("rgb: rgb(255, 0, 0)"))
        #expect(output.contains("hsl: hsl(0, 100%, 50%)"))
    }

    @Test("UUID formats: upper, lower, compact")
    func uuidFormats() throws {
        let output = try DevActions.run(
            .uuidFormats, on: "550e8400-e29b-41d4-a716-446655440000")
        #expect(output.contains("upper: 550E8400-E29B-41D4-A716-446655440000"))
        #expect(output.contains("lower: 550e8400-e29b-41d4-a716-446655440000"))
        #expect(output.contains("compact: 550e8400e29b41d4a716446655440000"))
    }

    @Test("The right actions surface per kind, none for binary kinds")
    func catalogByKind() {
        #expect(DevActions.actions(for: .jwt).map(\.id) == [.decodeJWT])
        #expect(
            DevActions.actions(for: .json).map(\.id) == [
                .jsonPretty, .jsonMinify, .jsonSortKeys, .jsonEscape, .base64Encode
            ])
        #expect(DevActions.actions(for: .url).map(\.id).contains(.parseURL))
        #expect(DevActions.actions(for: .color).map(\.id) == [.convertColor])
        #expect(DevActions.actions(for: .uuid).map(\.id) == [.uuidFormats])
        #expect(DevActions.actions(for: .image).isEmpty)
        #expect(DevActions.actions(for: .secret).isEmpty)
    }

    @Test("Hash actions emit the canonical test vectors")
    func hashVectors() throws {
        #expect(
            try DevActions.run(.sha256Hex, on: "abc")
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(
            try DevActions.run(.sha1Hex, on: "abc")
                == "a9993e364706816aba3e25717850c26c9cd0d89d")
        #expect(try DevActions.run(.md5Hex, on: "abc") == "900150983cd24fb0d6963f7d28e17f72")
    }

    @Test("Hashing the empty string yields the canonical empty digest")
    func hashEmptyString() throws {
        #expect(try DevActions.run(.md5Hex, on: "") == "d41d8cd98f00b204e9800998ecf8427e")
        #expect(
            try DevActions.run(.sha256Hex, on: "")
                == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test("URL encode escapes reserved characters and round-trips")
    func urlEncodeDecode() throws {
        let encoded = try DevActions.run(.urlEncode, on: "a b&c=d/ñ")
        #expect(encoded == "a%20b%26c%3Dd%2F%C3%B1")
        #expect(try DevActions.run(.urlDecode, on: encoded) == "a b&c=d/ñ")
    }

    @Test("URL decode throws on percent-escapes that are not valid UTF-8")
    func urlDecodeInvalid() {
        #expect(throws: DevActions.ActionError.self) {
            _ = try DevActions.run(.urlDecode, on: "broken %C3%28 escape")
        }
    }

    @Test("Case convert emits all six labeled forms")
    func caseConvertForms() throws {
        let output = try DevActions.run(.caseConvert, on: "FooBar baz_qux-v2")
        #expect(output.contains("camel: fooBarBazQuxV2"))
        #expect(output.contains("snake: foo_bar_baz_qux_v2"))
        #expect(output.contains("kebab: foo-bar-baz-qux-v2"))
        #expect(output.contains("title: Foo Bar Baz Qux V2"))
        #expect(output.contains("upper: FOO BAR BAZ QUX V2"))
        #expect(output.contains("lower: foo bar baz qux v2"))
    }

    @Test("Case convert with no words throws notApplicable")
    func caseConvertNoWords() {
        #expect(throws: DevActions.ActionError.self) {
            _ = try DevActions.run(.caseConvert, on: "!!! *** ---")
        }
    }

    @Test("Epoch seconds and milliseconds both print ISO-8601 UTC")
    func epochToDate() throws {
        let seconds = try DevActions.run(.epochToDate, on: "1500000000")
        #expect(seconds.contains("utc: 2017-07-14T02:40:00Z"))
        let millis = try DevActions.run(.epochToDate, on: "1500000000000")
        #expect(millis.contains("utc: 2017-07-14T02:40:00Z"))
    }

    @Test("Non-numeric or implausible input is not an epoch")
    func epochInvalid() {
        #expect(throws: DevActions.ActionError.self) {
            _ = try DevActions.run(.epochToDate, on: "yesterday")
        }
        #expect(throws: DevActions.ActionError.self) {
            _ = try DevActions.run(.epochToDate, on: "-5")
        }
    }

    @Test("ISO-8601 date converts to epoch seconds and milliseconds")
    func dateToEpoch() throws {
        let output = try DevActions.run(.dateToEpoch, on: "2017-07-14T02:40:00Z")
        #expect(output == "seconds: 1500000000\nmilliseconds: 1500000000000")
        let fractional = try DevActions.run(.dateToEpoch, on: "2017-07-14T02:40:00.500Z")
        #expect(fractional.contains("milliseconds: 1500000000500"))
    }

    @Test("Non-ISO date input throws notApplicable")
    func dateToEpochInvalid() {
        #expect(throws: DevActions.ActionError.self) {
            _ = try DevActions.run(.dateToEpoch, on: "July 14th, 2017")
        }
    }

    @Test("Line ops: sort, stable dedupe, reverse")
    func lineOps() throws {
        let input = "b\na\nb\nc"
        #expect(try DevActions.run(.sortLines, on: input) == "a\nb\nb\nc")
        #expect(try DevActions.run(.dedupeLines, on: input) == "b\na\nc")
        #expect(try DevActions.run(.reverseLines, on: input) == "c\nb\na\nb")
    }

    @Test(
        "Line actions recognize every Unicode newline",
        arguments: ["\n", "\r\n", "\r", "\u{000B}", "\u{000C}", "\u{0085}", "\u{2028}", "\u{2029}"])
    func lineActionsNewlines(separator: String) throws {
        let input = ["b", "a", "b", "c"].joined(separator: separator)
        #expect(try DevActions.run(.sortLines, on: input) == "a\nb\nb\nc")
        #expect(try DevActions.run(.dedupeLines, on: input) == "b\na\nc")
        #expect(try DevActions.run(.reverseLines, on: input) == "c\nb\na\nb")
        #expect(try DevActions.run(.countStats, on: input).hasPrefix("lines: 4\n"))
    }

    @Test("Line deduplication ignores mixed newline spellings")
    func lineOpsMixedNewlines() throws {
        #expect(try DevActions.run(.dedupeLines, on: "a\r\nb\na") == "a\nb")
    }

    @Test("Line actions preserve leading, trailing and repeated empty lines")
    func lineOpsEmptyLines() throws {
        let input = "\r\nb\r\n\r\na\r\n"
        #expect(try DevActions.run(.sortLines, on: input) == "\n\n\na\nb")
        #expect(try DevActions.run(.dedupeLines, on: input) == "\nb\na")
        #expect(try DevActions.run(.reverseLines, on: input) == "\na\n\nb\n")
        #expect(try DevActions.run(.countStats, on: input).hasPrefix("lines: 5\n"))
    }

    @Test("Line ops need more than one line")
    func lineOpsSingleLine() {
        for id in [DevActions.ActionID.sortLines, .dedupeLines, .reverseLines] {
            #expect(throws: DevActions.ActionError.self) {
                _ = try DevActions.run(id, on: "only one line")
            }
        }
    }

    @Test("Count stats reports lines, words, characters, and bytes")
    func countStats() throws {
        let output = try DevActions.run(.countStats, on: "one two\nthree ñ")
        #expect(output.contains("lines: 2"))
        #expect(output.contains("words: 4"))
        #expect(output.contains("characters: 15"))
        #expect(output.contains("bytes: 16"))
        let empty = try DevActions.run(.countStats, on: "")
        #expect(empty.contains("lines: 0"))
        #expect(empty.contains("bytes: 0"))
    }

    @Test("HTML entity encode/decode round-trips, numeric entities decode")
    func htmlEntities() throws {
        let raw = #"<a href="x">Tom & Jerry's</a>"#
        let encoded = try DevActions.run(.htmlEntityEncode, on: raw)
        #expect(encoded == "&lt;a href=&quot;x&quot;&gt;Tom &amp; Jerry&#39;s&lt;/a&gt;")
        #expect(try DevActions.run(.htmlEntityDecode, on: encoded) == raw)
        #expect(try DevActions.run(.htmlEntityDecode, on: "&#65;&#x42;!") == "AB!")
    }

    @Test("Stray ampersands survive entity decoding untouched")
    func htmlDecodeStrayAmpersand() throws {
        let input = "fish & chips; &nope;"
        #expect(try DevActions.run(.htmlEntityDecode, on: input) == input)
    }

    @Test("Slugify lowercases, hyphenates, strips accents and repeats")
    func slugify() throws {
        let slug = try DevActions.run(.slugify, on: "  Héllo,  Wörld — Foo_bar!  ")
        #expect(slug == "hello-world-foo-bar")
    }

    @Test("Slugify with nothing slug-able throws notApplicable")
    func slugifyEmpty() {
        #expect(throws: DevActions.ActionError.self) {
            _ = try DevActions.run(.slugify, on: "!!! ###")
        }
    }

    @Test(
        "Number base convert accepts dec, hex, bin, and oct spellings",
        arguments: ["255", "0xFF", "0b11111111", "0o377"])
    func numberBases(input: String) throws {
        let output = try DevActions.run(.numberBaseConvert, on: input)
        #expect(output.contains("dec: 255"))
        #expect(output.contains("hex: 0xff"))
        #expect(output.contains("bin: 0b11111111"))
        #expect(output.contains("oct: 0o377"))
    }

    @Test("Number base convert keeps the sign and rejects non-numbers")
    func numberBaseEdges() throws {
        let output = try DevActions.run(.numberBaseConvert, on: "-10")
        #expect(output.contains("dec: -10"))
        #expect(output.contains("hex: -0xa"))
        #expect(throws: DevActions.ActionError.self) {
            _ = try DevActions.run(.numberBaseConvert, on: "not a number")
        }
    }

    @Test("JSON escape produces a string literal; unescape round-trips it")
    func jsonStringLiteral() throws {
        let raw = "line one\nline \"two\" \\ end"
        let escaped = try DevActions.run(.jsonEscape, on: raw)
        #expect(escaped.hasPrefix("\""))
        #expect(escaped.hasSuffix("\""))
        #expect(escaped.contains("\\n"))
        #expect(try DevActions.run(.jsonUnescape, on: escaped) == raw)
    }

    @Test("JSON unescape rejects text that is not one string literal")
    func jsonUnescapeInvalid() {
        #expect(throws: DevActions.ActionError.self) {
            _ = try DevActions.run(.jsonUnescape, on: "no quotes")
        }
        #expect(throws: DevActions.ActionError.self) {
            _ = try DevActions.run(.jsonUnescape, on: #""a" "b""#)
        }
    }

    @Test("New actions surface on sensible kinds")
    func newActionsCatalog() {
        #expect(DevActions.actions(for: .date).map(\.id) == [.dateToEpoch])
        #expect(DevActions.actions(for: .text).map(\.id).contains(.caseConvert))
        #expect(DevActions.actions(for: .text).map(\.id).contains(.slugify))
        #expect(DevActions.actions(for: .url).map(\.id).contains(.urlEncode))
        #expect(DevActions.actions(for: .code).map(\.id).contains(.jsonEscape))
        #expect(DevActions.actions(for: .code).map(\.id).contains(.md5Hex))
    }
}

@Suite("Dev actions — JSON byte bounds")
struct DevActionsJSONBoundsTests {
    @Test("JSON actions reject inputs above 1 MiB and abort indented blowups before OOM")
    func jsonActionsEnforceByteCeiling() throws {
        let oversized =
            "{\"a\":\"" + String(repeating: "x", count: DevActions.maximumJSONBytes) + "\"}"
        for id in [DevActions.ActionID.jsonPretty, .jsonMinify, .jsonSortKeys] {
            #expect(throws: DevActions.ActionError.tooLarge) {
                _ = try DevActions.run(id, on: oversized)
            }
        }

        // Valid JSON well under 1 MiB whose indented form exceeds 1 MiB (depth 400 x 1,500 items).
        let depth = 400
        let nested =
            String(repeating: "[", count: depth)
            + Array(repeating: "1", count: 1_500).joined(separator: ",")
            + String(repeating: "]", count: depth)
        #expect(nested.utf8.count < 10_000)
        #expect(throws: DevActions.ActionError.tooLarge) {
            _ = try DevActions.run(.jsonPretty, on: nested)
        }
        #expect(throws: DevActions.ActionError.tooLarge) {
            _ = try DevActions.run(.jsonSortKeys, on: nested)
        }
        // Minify does not expand whitespace and still succeeds.
        #expect(try DevActions.run(.jsonMinify, on: nested) == nested)
    }
}
