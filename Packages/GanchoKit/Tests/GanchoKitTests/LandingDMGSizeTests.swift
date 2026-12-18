import Foundation
import Testing

@Suite("Landing DMG size")
struct LandingDMGSizeTests {
    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // GanchoKitTests/
            .deletingLastPathComponent()  // Tests/
            .deletingLastPathComponent()  // GanchoKit/
            .deletingLastPathComponent()  // Packages/
            .deletingLastPathComponent()  // repo root
    }

    private static func text(_ components: String...) throws -> String {
        let url = components.reduce(repositoryRoot) { $0.appendingPathComponent($1) }
        return try String(contentsOf: url, encoding: .utf8)
    }

    private static func firstCapture(in text: String, pattern: String) throws -> String {
        let regex = try NSRegularExpression(pattern: pattern)
        let match = try #require(
            regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            "Missing pattern: \(pattern)")
        let range = try #require(Range(match.range(at: 1), in: text))
        return String(text[range])
    }

    private static func formatDMGSize(_ bytes: Int) -> String {
        if bytes < 999_500 {
            return "\(max(1, (bytes + 500) / 1_000)) KB"
        }
        let tenths = (bytes * 10 + 500_000) / 1_000_000
        return tenths.isMultiple(of: 10)
            ? "\(tenths / 10) MB"
            : "\(tenths / 10).\(tenths % 10) MB"
    }

    /// Extract the direct DMG enclosure byte length for a version, ignoring nested delta enclosures.
    private static func appcastDMGBytes(in appcast: String, version: String) throws -> Int {
        let escaped = NSRegularExpression.escapedPattern(for: version)
        let itemRegex = try NSRegularExpression(pattern: #"<item\b[^>]*>[\s\S]*?</item>"#)
        let versionRegex = try NSRegularExpression(
            pattern: "<sparkle:shortVersionString>\\s*\(escaped)\\s*</sparkle:shortVersionString>")
        let items = itemRegex.matches(
            in: appcast, range: NSRange(appcast.startIndex..., in: appcast)
        ).compactMap { Range($0.range, in: appcast).map { String(appcast[$0]) } }.filter { item in
            versionRegex.firstMatch(in: item, range: NSRange(item.startIndex..., in: item)) != nil
        }
        #expect(items.count == 1)
        let item = try #require(items.first)
        let deltasRegex = try NSRegularExpression(
            pattern: #"<sparkle:deltas>[\s\S]*?</sparkle:deltas>"#)
        let withoutDeltas = deltasRegex.stringByReplacingMatches(
            in: item, range: NSRange(item.startIndex..., in: item), withTemplate: "")
        let enclosureRegex = try NSRegularExpression(pattern: #"<enclosure\b[^>]*>"#)
        let enclosures = enclosureRegex.matches(
            in: withoutDeltas, range: NSRange(withoutDeltas.startIndex..., in: withoutDeltas)
        ).compactMap { Range($0.range, in: withoutDeltas).map { String(withoutDeltas[$0]) } }
        #expect(enclosures.count == 1)
        let enclosure = try #require(enclosures.first)
        let url = try firstCapture(in: enclosure, pattern: #"\burl="([^"]+)""#)
        #expect(url.hasSuffix("/Gancho-\(version).dmg"))
        let bytes = try #require(
            Int(try firstCapture(in: enclosure, pattern: #"\blength="(\d+)""#)))
        #expect(bytes > 0)
        return bytes
    }

    @Test func formattingMatchesFinderSIUnits() {
        #expect(Self.formatDMGSize(15_103_247) == "15.1 MB")
        #expect(Self.formatDMGSize(14_651_172) == "14.7 MB")
        #expect(Self.formatDMGSize(13_978_896) == "14 MB")
        #expect(Self.formatDMGSize(15_000_000) == "15 MB")
        #expect(Self.formatDMGSize(999_500) == "1 MB")
        #expect(Self.formatDMGSize(999_499) == "999 KB")
    }

    @Test func appcastParserIgnoresDeltaEnclosures() throws {
        let feed = """
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
              <channel>
                <item>
                  <sparkle:shortVersionString>0.13.0</sparkle:shortVersionString>
                  <sparkle:deltas>
                    <enclosure url="https://example.com/Gancho25-24.delta" length="420000"/>
                  </sparkle:deltas>
                  <enclosure url="https://example.com/Gancho-0.13.0.dmg" length="15103247"/>
                </item>
              </channel>
            </rss>
            """
        #expect(try Self.appcastDMGBytes(in: feed, version: "0.13.0") == 15_103_247)
    }

    private static let attrTail =
        #"(?:\s+[^\s=>/"']+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*"#

    private static func renderedDMGSizes(in html: String) throws -> [String] {
        let pattern =
            #"<span"# + attrTail
            + #"\s+data-dmg-size(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?"#
            + attrTail + #"\s*>([^<]*)</span>"#
        let regex = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            .compactMap { Range($0.range(at: 1), in: html).map { String(html[$0]) } }
    }

    @Test func dmgSpanMatcherIgnoresClassTokensAndPrefixes() throws {
        let html = """
            <span class="a data-dmg-size b">ignored</span>
            <span data-dmg-size-unit>ignored</span>
            <span data-dmg-size>15.1 MB</span>
            """
        #expect(try Self.renderedDMGSizes(in: html) == ["15.1 MB"])
    }

    @Test func everyLandingBadgeMatchesPublishedAppcastDMGSize() throws {
        let readme = try Self.text("README.md")
        let publishedVersion = try Self.firstCapture(
            in: readme, pattern: #"\*\*Status: public v([0-9]+\.[0-9]+\.[0-9]+);"#)
        let appcast = try Self.text("site", "appcast.xml")
        let expectedSize = Self.formatDMGSize(
            try Self.appcastDMGBytes(in: appcast, version: publishedVersion))

        let site = try Self.text("site", "index.html")
        let renderedSizes = try Self.renderedDMGSizes(in: site)
        #expect(renderedSizes.count >= 3)
        #expect(renderedSizes.allSatisfy { $0 == expectedSize })
    }
}
