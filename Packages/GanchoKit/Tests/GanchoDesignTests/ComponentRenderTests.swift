#if os(macOS)
    import GanchoKit
    import SwiftUI
    import Testing

    @testable import GanchoDesign

    /// Render-smoke snapshots: every component must produce pixels in light,
    /// dark, and reduce-transparency configurations. Pixel-exact baselines
    /// are deliberately NOT compared in CI (runner GPUs drift); local pixel
    /// diffing can layer on top of these renders later.
    @MainActor
    private func render(_ view: some View, dark: Bool) -> CGImage? {
        let renderer = ImageRenderer(
            content:
                view
                .environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: 320)
                .padding())
        renderer.scale = 2
        return renderer.cgImage
    }

    private func pixel(in image: CGImage, x: Int, y: Int) -> [UInt8] {
        var rgba = [UInt8](repeating: 0, count: 4)
        rgba.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(
                image,
                in: CGRect(
                    x: -CGFloat(x), y: CGFloat(y - image.height + 1),
                    width: CGFloat(image.width), height: CGFloat(image.height)))
        }
        return rgba
    }

    private func hasInk(_ image: CGImage) -> Bool {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn && stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] > 0 }
    }

    @Suite("Design components — render smoke (light/dark)")
    @MainActor
    struct ComponentRenderTests {
        static let sampleItem = ClipItem(
            kind: .url, title: "Example", preview: "https://example.com/path",
            contentHash: "h", isPinned: true)

        @Test("ClipCard renders in both schemes", arguments: [false, true])
        func clipCard(dark: Bool) {
            let image = render(ClipCard(item: Self.sampleItem, isSelected: true), dark: dark)
            #expect((image?.width ?? 0) > 0)
        }

        @Test("ClipCard grows with the panel text size")
        func clipCardFollowsTextSize() throws {
            let heights = try PanelTextSize.allCases.map { size in
                let card = ClipCard(item: Self.sampleItem)
                    .environment(\.panelTypeScale, size.scale)
                return try #require(render(card, dark: false)).height
            }
            #expect(zip(heights, heights.dropFirst()).allSatisfy { $0 < $1 }, "\(heights)")
        }

        @Test("The row's second line keeps the interface face whatever the content font")
        func descriptionLineIgnoresContentFont() throws {
            let card = ClipCard(
                item: ClipItem(kind: .text, preview: "one\ntwo\nthree", contentHash: "lines"))
            func pixels(_ view: some View, _ font: PanelContentFont) throws -> Data {
                let image = try #require(
                    render(view.environment(\.panelContentFont, font), dark: false))
                #expect(hasInk(image))
                return try #require(image.dataProvider?.data as Data?)
            }
            let headline = card.headlineView(textStyle: .body)
            #expect(try pixels(headline, .geist) != pixels(headline, .monospace))
            let details = card.descriptionLine(timeLeft: nil)
            #expect(try pixels(details, .geist) == pixels(details, .monospace))
        }

        @Test("Masked clips never expose unmasked preview text through presentation")
        func maskedCard() {
            let secret = ClipItem(
                kind: .secret, preview: "raw-secret-payload-9876", contentHash: "h2",
                isSensitive: true)
            let jwt = ClipItem(
                kind: .jwt, preview: "eyJhbGciOiJIUzI1NiJ9.payload.sig", contentHash: "h3",
                isSensitive: false)

            let secretDisplay = ClipSafePresentation.displayText(for: secret)
            #expect(!secretDisplay.contains("raw-secret-payload"))
            let jwtDisplay = ClipSafePresentation.displayText(for: jwt)
            #expect(!jwtDisplay.contains("eyJhbGciOiJIUzI1NiJ9"))

            let image = render(ClipCard(item: secret), dark: false)
            #expect((image?.width ?? 0) > 0)
        }

        @Test("Single-line rows stay compact at 40 pt and two-line rows stay under 50 pt")
        func rowHeight() throws {
            let bare = ClipItem(kind: .text, preview: "One line", contentHash: "b")
            let bareRenderer = ImageRenderer(content: ClipCard(item: bare).frame(width: 320))
            bareRenderer.scale = 1
            #expect(try #require(bareRenderer.cgImage).height == 40)

            let twoLineRenderer = ImageRenderer(
                content: ClipCard(item: Self.sampleItem).frame(width: 320))
            twoLineRenderer.scale = 1
            let twoLineHeight = try #require(twoLineRenderer.cgImage).height
            #expect((40...48).contains(twoLineHeight), "two-line height was \(twoLineHeight)")
        }

        @Test("Path rows render cleanly in standard and compact density", arguments: [false, true])
        func pathRow(dark: Bool) {
            let pathItem = ClipItem(
                kind: .text,
                title: "/Users/johnny4young/.gemini/antigravity/brain/6b…",
                preview:
                    "/Users/johnny4young/.gemini/antigravity/brain/6bd2d46e/plan-issue-519.md",
                contentHash: "p1", sourceAppBundleID: "com.apple.Terminal")
            for density in PanelListDensity.allCases {
                let image = render(
                    ClipCard(item: pathItem, isSelected: true, shortcutNumber: 3, density: density),
                    dark: dark)
                #expect((image?.width ?? 0) > 0)
            }
        }

        @Test("Every kind renders as a row and as a tile", arguments: [false, true])
        func everyKind(dark: Bool) {
            for kind in ClipContentKind.allCases {
                let item = ClipItem(
                    kind: kind, preview: kind == .color ? "#FF6B4A" : "let x = \"1\"",
                    contentHash: "k", expiresAt: .now.addingTimeInterval(90))
                let row = ClipCard(item: item, isSelected: kind == .url, shortcutNumber: 2)
                #expect((render(row, dark: dark)?.width ?? 0) > 0, "row: \(kind)")
                let tile = ClipTile(item: item, size: 34, previewsHidden: false)
                #expect((render(tile, dark: dark)?.width ?? 0) > 0, "tile: \(kind)")
            }
        }

        @Test(
            "URL tiles render domain monograms in standard rows and symbols in compact rows",
            arguments: [false, true])
        func urlDomainBadgeTiles(dark: Bool) {
            let cases = [
                ClipItem(kind: .url, preview: "https://github.com/org/repo", contentHash: "u-gh"),
                ClipItem(kind: .url, preview: "http://localhost:3000", contentHash: "u-local"),
                ClipItem(kind: .url, preview: "http://127.0.0.1:8080", contentHash: "u-ip"),
                ClipItem(
                    kind: .url, preview: "https://secret.example.com", contentHash: "u-sec",
                    isSensitive: true)
            ]
            for item in cases {
                let standard = ClipTile(
                    item: item, size: 28 * PanelTextSize.small.scale, previewsHidden: false,
                    dense: false, showsDomainBadge: true)
                #expect((render(standard, dark: dark)?.width ?? 0) > 0)
                let compact = ClipTile(
                    item: item, size: 16, previewsHidden: false, dense: true,
                    showsDomainBadge: false)
                #expect((render(compact, dark: dark)?.width ?? 0) > 0)
            }
        }

        @Test("The time ring renders fresh, in its last minute and run out")
        func timeRing() {
            for left in [600.0, 30, -5] {
                let ring = TimeRing(
                    Countdown(start: .now.addingTimeInterval(-60), deadline: .now + left)
                )
                .frame(width: 34, height: 34)
                #expect((render(ring, dark: true)?.width ?? 0) > 0, "left: \(left)")
            }
        }

        @Test("ActionButton and SearchField render", arguments: [false, true])
        func controls(dark: Bool) {
            let button = render(
                ActionButton("Paste", systemImage: "doc.on.clipboard", identifier: "paste-button") {
                }, dark: dark)
            #expect((button?.width ?? 0) > 0)

            let field = render(
                SearchField("Search", text: .constant("query")), dark: dark)
            #expect((field?.width ?? 0) > 0)
            let panelField = render(
                SearchField("Search", text: .constant("query"), style: .bare, glyph: .mark),
                dark: dark)
            #expect((panelField?.width ?? 0) > 0)
        }

        @Test("The search field's hook mark draws ink and follows the panel text size")
        func searchMark() throws {
            for size in PanelTextSize.allCases {
                let renderer = ImageRenderer(
                    content: SearchFieldGlyph(symbolName: nil)
                        .environment(\.panelTypeScale, size.scale))
                renderer.scale = 1
                let image = try #require(renderer.cgImage)
                #expect(image.width == Int((16 * size.scale).rounded(.up)), "\(size)")
                #expect(hasInk(image), "\(size)")
            }
        }

        @Test("Key caps and the live dot render", arguments: [false, true])
        func keyCaps(dark: Bool) {
            let caps = HStack {
                KeyCap("⌘K")
                KeyCap("↩", role: .onAccent)
                ReturnKeyCap()
                LiveDot()
            }
            #expect((render(caps, dark: dark)?.width ?? 0) > 0)
        }

        @Test("A key cap is 19 pt high at the standard text size")
        func keyCapHeight() throws {
            let renderer = ImageRenderer(content: KeyCap("⌘1"))
            renderer.scale = 1
            #expect(try #require(renderer.cgImage).height == 19)
        }

        @Test("Markdown tables render with ink in light, dark, and solid modes")
        func markdownTableModes() throws {
            let markdown = """
                | Method | Path | Status |
                | :--- | :---: | ---: |
                | **GET** | `/v1/clips` | 200 |
                | POST | `/v1/clips` | 201 |
                """
            let table: MarkdownTable
            if case .table(let parsed)? = MarkdownTableParser.blocks(in: markdown).first {
                table = parsed
            } else {
                Issue.record("Expected parsed markdown table")
                return
            }
            for dark in [false, true] {
                for solid in [false, true] {
                    // Render the table grid directly because ImageRenderer does not
                    // rasterize NSScrollView-backed horizontal ScrollViews.
                    let grid = MarkdownTableView(table: table).tableGrid
                        .environment(\.ganchoOpaqueSurfaces, solid)
                    let gridImage = try #require(render(grid, dark: dark))
                    #expect(gridImage.width > 0)
                    #expect(hasInk(gridImage))

                    let preview = MarkdownPreviewView(text: markdown)
                        .environment(\.ganchoOpaqueSurfaces, solid)
                    let previewImage = try #require(render(preview, dark: dark))
                    #expect(previewImage.width > 0)
                    #expect(previewImage.height > 0)
                }
            }
        }

        @Test("Markdown table header band fills the row when a sibling cell wraps")
        func markdownTableHeaderBandFillsRow() throws {
            let table = MarkdownTable(
                headers: ["A", "tall\nheader\ncell\nwith\nlines"],
                alignments: [.left, .left], rows: [])
            let renderer = ImageRenderer(
                content: MarkdownTableView(table: table).tableGrid
                    .environment(\.ganchoOpaqueSurfaces, true))
            renderer.proposedSize = ProposedViewSize(width: 200, height: nil)
            renderer.scale = 1
            let image = try #require(renderer.cgImage)
            #expect(image.height > 60, "the tall header must span several lines")
            // Left padding of the short cell: its band must reach the row's bottom edge.
            let mid = image.height / 2
            let left = try #require(
                (0..<image.width).first { pixel(in: image, x: $0, y: mid)[3] > 0 })
            #expect(
                pixel(in: image, x: left + 4, y: mid)
                    == pixel(in: image, x: left + 4, y: image.height - 6))

            renderer.proposedSize = ProposedViewSize(width: 200, height: 400)
            #expect(try #require(renderer.cgImage).height == image.height, "rows must not stretch")
        }

        @Test("Markdown table appearance switches to solid surface and stronger hairlines")
        func markdownTableAppearanceModes() {
            let standard = MarkdownTableView.Appearance(
                opaqueSurfaces: false, reduceTransparency: false, increasedContrast: false)
            #expect(!standard.usesSolidSurface)
            #expect(!standard.usesStrongHairline)

            let opaque = MarkdownTableView.Appearance(
                opaqueSurfaces: true, reduceTransparency: false, increasedContrast: false)
            #expect(opaque.usesSolidSurface)
            #expect(!opaque.usesStrongHairline)

            let reduced = MarkdownTableView.Appearance(
                opaqueSurfaces: false, reduceTransparency: true, increasedContrast: false)
            #expect(reduced.usesSolidSurface)
            #expect(!reduced.usesStrongHairline)

            let highContrast = MarkdownTableView.Appearance(
                opaqueSurfaces: false, reduceTransparency: false, increasedContrast: true)
            #expect(highContrast.usesSolidSurface)
            #expect(highContrast.usesStrongHairline)
        }

        @Test("Markdown tables scale with PanelTextSize and keep wide tables bounded")
        func markdownTableTextSizeAndWidth() throws {
            let markdown = """
                | Col 1 | Col 2 | Col 3 | Col 4 | Col 5 | Col 6 |
                | :--- | :---: | ---: | --- | --- | --- |
                | Alpha | Beta | 100 | Delta | Epsilon | Zeta |
                """
            let heights = try PanelTextSize.allCases.map { size in
                let renderer = ImageRenderer(
                    content: MarkdownPreviewView(text: markdown)
                        .environment(\.panelTypeScale, size.scale))
                renderer.proposedSize = ProposedViewSize(width: 280, height: nil)
                renderer.scale = 1
                let image = try #require(renderer.cgImage)
                #expect(image.width <= 280, "wide table must not overflow 280 pt host width")
                return image.height
            }
            #expect(zip(heights, heights.dropFirst()).allSatisfy { $0 < $1 }, "\(heights)")
        }

        @Test("A compact key cap is 16 pt high at the standard text size")
        func compactKeyCapHeight() throws {
            let renderer = ImageRenderer(content: KeyCap("⌘1", size: .compact))
            renderer.scale = 1
            #expect(try #require(renderer.cgImage).height == 16)
        }

        @Test("A compact row renders at 18 pt height across clip variants")
        func compactRowHeight() throws {
            let variants: [(ClipItem, Bool)] = [
                (Self.sampleItem, false),
                (ClipItem(kind: .text, preview: "One line", contentHash: "b"), false),
                (
                    ClipItem(kind: .text, preview: "First line\nSecond line", contentHash: "m"),
                    false
                ),
                (
                    ClipItem(kind: .color, title: "Mint", preview: "#34C759", contentHash: "clr"),
                    false
                ),
                (
                    ClipItem(
                        kind: .code, preview: "let count = items.count",
                        contentHash: "c", sourceAppBundleID: "com.apple.dt.Xcode", isPinned: true),
                    false
                ),
                (
                    ClipItem(
                        kind: .text, preview: "Temporary token note", contentHash: "exp-text",
                        expiresAt: .now.addingTimeInterval(300)),
                    false
                ),
                (
                    ClipItem(
                        kind: .secret, preview: "●●●● 6789", contentHash: "sec",
                        isSensitive: true, expiresAt: .now.addingTimeInterval(300)),
                    false
                ),
                (
                    ClipItem(
                        kind: .secret, preview: "●●●● 6789", contentHash: "sec-hidden",
                        isSensitive: true, expiresAt: .now.addingTimeInterval(300)),
                    true
                ),
                (
                    ClipItem(
                        kind: .image, preview: "Image (1.2 MB)", contentHash: "d",
                        imageInfo: ClipImageInfo(
                            width: 1200, height: 800, typeIdentifier: "public.png")),
                    false
                )
            ]
            for (item, hidden) in variants {
                let row = ClipCard(
                    item: item, isSelected: item.isPinned, previewsHidden: hidden,
                    shortcutNumber: 1, match: .words("count"), density: .compact
                ).frame(width: 420)
                let renderer = ImageRenderer(content: row)
                renderer.scale = 1
                let height = try #require(renderer.cgImage).height
                #expect(height == 18, "kind: \(item.kind), hidden: \(hidden)")
            }
        }

        @Test("Compact rows scale with panel text size and render in both schemes")
        func compactRowScalesAndRenders() throws {
            let heights = try PanelTextSize.allCases.map { size in
                let row = ClipCard(
                    item: Self.sampleItem, isSelected: true, shortcutNumber: 2, density: .compact
                )
                .environment(\.panelTypeScale, size.scale)
                return try #require(render(row, dark: false)).height
            }
            #expect(zip(heights, heights.dropFirst()).allSatisfy { $0 < $1 }, "\(heights)")

            for dark in [false, true] {
                for kind in ClipContentKind.allCases {
                    let item = ClipItem(
                        kind: kind, preview: kind == .color ? "#FF6B4A" : "let x = \"1\"",
                        contentHash: "compact-\(kind.rawValue)",
                        expiresAt: .now.addingTimeInterval(90))
                    let row = ClipCard(
                        item: item, isSelected: kind == .url, previewsHidden: kind == .secret,
                        shortcutNumber: 3, density: .compact)
                    #expect((render(row, dark: dark)?.width ?? 0) > 0, "compact \(kind)")
                }
            }
        }

        @Test("A compact row still shows the details line after its headline")
        func compactRowShowsDetails() throws {
            func pixels(title: String) throws -> Data? {
                let item = ClipItem(
                    kind: .url, title: title, preview: "https://gancho.app/docs",
                    contentHash: "compact-details")
                let image = try #require(
                    render(ClipCard(item: item, density: .compact), dark: false))
                return image.dataProvider?.data as Data?
            }
            #expect(try pixels(title: "Release checklist") != pixels(title: ""))
        }
    }
#endif
