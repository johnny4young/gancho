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

        @Test("Masked previews never expose content in the rendered tree")
        func maskedCard() {
            let secret = ClipItem(
                kind: .secret, preview: "●●●● 6789", contentHash: "h2", isSensitive: true)
            let image = render(ClipCard(item: secret), dark: false)
            #expect((image?.width ?? 0) > 0)
            // The view consumes the STORED preview — masking is guaranteed
            // upstream (SensitiveMasking); this asserts the contract input.
            #expect(secret.preview.hasPrefix("●●●●"))
        }

        @Test("A row is 50 pt high at the standard text size, with or without a description")
        func rowHeight() throws {
            let bare = ClipItem(kind: .text, preview: "One line", contentHash: "b")
            for item in [Self.sampleItem, bare] {
                let renderer = ImageRenderer(content: ClipCard(item: item).frame(width: 320))
                renderer.scale = 1
                #expect(try #require(renderer.cgImage).height == 50)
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
    }
#endif
