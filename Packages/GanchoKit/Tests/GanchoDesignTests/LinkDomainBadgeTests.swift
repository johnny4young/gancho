import CoreGraphics
import GanchoKit
import Testing

@testable import GanchoDesign

@Suite("Offline link domain badges")
struct LinkDomainBadgeTests {
    @Test(
        "Derives uppercase 1-letter monogram from stripped host for public domains",
        arguments: [
            ("https://github.com/johnny4young/gancho", "G"),
            ("https://www.apple.com/macos", "A"),
            ("https://WWW.LINEAR.APP/issues", "L"),
            ("https://docs.apple.com/documentation/swiftui", "D"),
            ("https://user:pass@gitlab.com:8443/group/repo", "G"),
            ("https://1password.com/downloads", "1"),
            ("https://xn--mnchen-3ya.de/info", "X")
        ])
    func publicDomainMonograms(preview: String, expected: String) {
        #expect(LinkDomainBadge.resolve(preview: preview, masked: false) == .monogram(expected))
    }

    @Test(
        "Uses network symbol for localhost and IP literals",
        arguments: [
            "http://localhost:3000/api",
            "http://LOCALHOST/health",
            "http://app.localhost:5173",
            "http://127.0.0.1:8080/status",
            "https://192.168.1.42/admin",
            "http://[::1]:3000/",
            "http://[2001:db8::1]/metrics"
        ])
    func localAndIPHostsUseNetworkSymbol(preview: String) {
        #expect(LinkDomainBadge.resolve(preview: preview, masked: false) == .symbol("network"))
    }

    @Test(
        "Falls back to link symbol when host is missing or invalid",
        arguments: [
            "not a url",
            "https://",
            "mailto:hello@example.com",
            "file:///Users/tester/file.txt",
            "https://-bad/path"
        ])
    func invalidOrHostlessURLsFallBackToLink(preview: String) {
        #expect(LinkDomainBadge.resolve(preview: preview, masked: false) == .symbol("link"))
    }

    @Test("Masked clips and Private Mode always fall back to generic link symbol")
    func maskedNeverLeaksDomain() {
        #expect(
            LinkDomainBadge.resolve(preview: "https://github.com/private/repo", masked: true)
                == .symbol("link"))
        #expect(
            LinkDomainBadge.resolve(preview: "http://127.0.0.1:8080", masked: true)
                == .symbol("link"))

        let sensitive = ClipItem(
            kind: .url, preview: "https://secret.example.com/token", contentHash: "sec-url",
            isSensitive: true)
        #expect(
            ClipTile.resolvedURLBadge(
                item: sensitive, size: 28,
                masked: ClipSafePresentation.requiresMasking(sensitive),
                dense: false, showsDomainBadge: true)
                == .symbol("link"))
    }

    @Test("ClipTile renders monograms only on opted-in non-dense tiles at least 24 pt")
    func clipTileBadgeGateAndFontFloor() {
        let publicURL = ClipItem(
            kind: .url, preview: "https://github.com/johnny4young/gancho", contentHash: "gh")
        let localURL = ClipItem(
            kind: .url, preview: "http://127.0.0.1:8080", contentHash: "ip")
        let plainText = ClipItem(
            kind: .text, preview: "https://github.com", contentHash: "txt")

        // Opt-in false (secondary surfaces: menu bar, CopyHUD, drag preview).
        #expect(
            ClipTile.resolvedURLBadge(
                item: publicURL, size: 34, masked: false, dense: false, showsDomainBadge: false)
                == nil)
        // Non-URL kinds never get a domain badge.
        #expect(
            ClipTile.resolvedURLBadge(
                item: plainText, size: 28, masked: false, dense: false, showsDomainBadge: true)
                == nil)
        // Standard rows at every PanelTextSize (including Small = 25.2 pt) get a monogram ≥ 11 pt.
        for textSize in PanelTextSize.allCases {
            let tileSize = 28 * textSize.scale
            #expect(tileSize >= ClipTile.minimumMonogramTileSize)
            #expect(
                ClipTile.resolvedURLBadge(
                    item: publicURL, size: tileSize, masked: false, dense: false,
                    showsDomainBadge: true)
                    == .monogram("G"))
            #expect(ClipTile.monogramFontSize(for: tileSize) >= PanelTextStyle.minimumBaseSize)
        }
        // Compact / dense or < 24 pt tiles fall back to outline SF Symbols.
        #expect(
            ClipTile.resolvedURLBadge(
                item: publicURL, size: 16, masked: false, dense: true, showsDomainBadge: true)
                == .symbol("link"))
        #expect(
            ClipTile.resolvedURLBadge(
                item: publicURL, size: 23.5, masked: false, dense: false, showsDomainBadge: true)
                == .symbol("link"))
        #expect(
            ClipTile.resolvedURLBadge(
                item: localURL, size: 16, masked: false, dense: true, showsDomainBadge: true)
                == .symbol("network"))
    }

    @MainActor
    @Test("ClipCard opts into the domain badge only for standard history rows")
    func clipCardDomainBadgeIsOptIn() {
        let url = ClipItem(kind: .url, preview: "https://github.com", contentHash: "gh")
        #expect(!ClipCard(item: url).tileShowsDomainBadge)
        #expect(ClipCard(item: url, showsDomainBadge: true).tileShowsDomainBadge)
        #expect(
            !ClipCard(item: url, density: .compact, showsDomainBadge: true).tileShowsDomainBadge)
    }
}
