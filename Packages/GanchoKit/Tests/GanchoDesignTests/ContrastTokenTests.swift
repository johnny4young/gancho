import GanchoKit
import SwiftUI
import Testing

@testable import GanchoDesign

#if os(macOS)
    import AppKit
#endif

@Suite("Contrast tokens — every text-on-fill pair reaches AA")
struct ContrastTokenTests {
    static let appearances: [ColorScheme] = [.light, .dark]

    private func environment(_ scheme: ColorScheme) -> EnvironmentValues {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        return environment
    }

    private func resolved(_ hex: Int, _ environment: EnvironmentValues) -> Color.Resolved {
        Color(
            .sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        ).resolve(in: environment)
    }

    /// A translucent token as it lands on the panel, or on a card on the panel.
    private func surfaces(_ scheme: ColorScheme) -> [Color.Resolved] {
        [
            GanchoTokens.ColorPair.panel.resolved(scheme),
            GanchoTokens.ColorPair.cardOnPanel.resolved(scheme)
        ]
    }

    private func bytes(_ color: Color.Resolved) -> [Int] {
        [color.red, color.green, color.blue].map { Int(($0 * 255).rounded()) }
    }

    @Test("ReadableInk's assumed surface bounds the panel and the card", arguments: appearances)
    func readableInkBoundsTheSurfaces(scheme: ColorScheme) {
        let bound = Contrast.luminance(ReadableInk.assumedSurface(dark: scheme == .dark))
        for surface in surfaces(scheme) {
            let luminance = Contrast.luminance(surface)
            #expect(scheme == .dark ? luminance <= bound : luminance >= bound)
        }
    }

    @MainActor
    @Test("The list surface is the graphite panel pair", arguments: appearances)
    func listSurfaceIsThePanelPair(scheme: ColorScheme) {
        let surface = GanchoTokens.Palette.listSurface.resolve(in: environment(scheme))
        #expect(bytes(surface) == bytes(GanchoTokens.ColorPair.panel.resolved(scheme)))
    }

    #if os(macOS)
        @MainActor
        @Test("The Mac's opaque panel and card are the graphite pairs", arguments: appearances)
        func macSurfacesAreTheGraphitePairs(scheme: ColorScheme) {
            let environment = environment(scheme)
            let pairs: [(GanchoTokens.SurfaceLevel, GanchoTokens.ColorPair)] = [
                (.panel, .panel), (.card, .cardOnPanel)
            ]
            for (level, pair) in pairs {
                let surface = GanchoTokens.Palette.surface(level).resolve(in: environment)
                #expect(bytes(surface) == bytes(pair.resolved(scheme)), "\(level) \(scheme)")
            }
        }
    #endif

    @MainActor
    @Test(
        "A segmented picker's selected segment reads in both appearances", arguments: appearances)
    func selectedSegment(scheme: ColorScheme) {
        let environment = environment(scheme)
        let fill = GanchoTokens.Palette.inverseFill.resolve(in: environment)
        // As AppKit renders it (pinned by the Library and image-peek snapshots):
        // a black label on the light fill, white on the dark one.
        let label = resolved(scheme == .dark ? 0x000000 : 0xFFFFFF, environment)
        #expect(Contrast.ratio(label, fill) >= Contrast.text)
        #expect(
            Contrast.ratio(GanchoTokens.Palette.inverseText.resolve(in: environment), fill)
                >= Contrast.text)
    }

    @Test(
        "On-accent ink stays AA on the lime fill at rest, hover and pressed",
        arguments: appearances)
    func onAccentInkOnEveryFillState(scheme: ColorScheme) {
        let fill = GanchoTokens.ColorPair.accent.resolved(scheme)
        let ink = GanchoTokens.onAccentInk
        let lighter = scheme == .dark
        for fraction in [0, ButtonStates.hoverStep, ButtonStates.pressedStep] {
            let state = Contrast.stepped(fill, by: fraction, lighter: lighter)
            #expect(Contrast.ratio(ink, state) >= Contrast.text, "step \(fraction)")
        }
    }

    @Test(
        "Lime fills, also stepped, take the accent's ink instead of black", arguments: appearances)
    func limeFillUsesOnAccentInk(scheme: ColorScheme) {
        let lime = GanchoTokens.ColorPair.accent.resolved(scheme)
        for fraction in [0, ButtonStates.hoverStep, ButtonStates.pressedStep] {
            let fill = Contrast.stepped(lime, by: fraction, lighter: scheme == .dark)
            let ink = ContrastingForeground.ink(on: fill, scheme: scheme)
            #expect(ink == GanchoTokens.onAccentInk, "step \(fraction)")
        }
    }

    // On the main actor: a system accent is an AppKit colour.
    @MainActor
    @Test(
        "The stepped accent fill and its ink come from one rule, in every state",
        arguments: appearances)
    func accentFillAndInkShareTheStep(scheme: ColorScheme) {
        let environment = environment(scheme)
        for fraction in [0, ButtonStates.hoverStep, ButtonStates.pressedStep] {
            let fill = AccentFill(step: fraction).resolve(in: environment)
            let ink = OnAccentInk(step: fraction).resolve(in: environment)
            #expect(Contrast.ratio(ink, fill) >= Contrast.text, "step \(fraction)")
        }
    }

    @Test("Lime as text or a stroke reads on the panel and the card", arguments: appearances)
    func accentTextOnSurfaces(scheme: ColorScheme) {
        let text = GanchoTokens.ColorPair.accentText.resolved(scheme)
        for surface in surfaces(scheme) {
            #expect(Contrast.ratio(text, surface) >= Contrast.text)
        }
    }

    @Test("Ink, ink2, ink3 and red read on the panel and the card", arguments: appearances)
    func neutralInksOnSurfaces(scheme: ColorScheme) {
        let pairs: [GanchoTokens.ColorPair] = [.ink, .ink2, .ink3, .danger]
        for (index, pair) in pairs.enumerated() {
            for surface in surfaces(scheme) {
                #expect(
                    Contrast.ratio(pair.resolved(scheme), surface) >= Contrast.text,
                    "pair \(index) \(scheme)")
            }
        }
    }

    @Test("Ink and ink2 read on the selection and control washes", arguments: appearances)
    func inksOnWashes(scheme: ColorScheme) {
        let washes: [GanchoTokens.ColorPair] = [.selection, .controlFill]
        for surface in surfaces(scheme) {
            for wash in washes {
                let backdrop = Contrast.composited(wash.resolved(scheme), over: surface)
                for ink in [GanchoTokens.ColorPair.ink, .ink2] {
                    #expect(Contrast.ratio(ink.resolved(scheme), backdrop) >= Contrast.text)
                }
            }
        }
    }

    @Test("Ink reads on the search match highlight across row surfaces", arguments: appearances)
    func inkOnMatchHighlight(scheme: ColorScheme) {
        for highContrast in [false, true] {
            let panel = GanchoTokens.ColorPair.panel.resolved(scheme, highContrast: highContrast)
            let card = GanchoTokens.ColorPair.cardOnPanel.resolved(
                scheme, highContrast: highContrast)
            let selected = Contrast.composited(
                GanchoTokens.ColorPair.selection.resolved(scheme, highContrast: highContrast),
                over: panel)
            let highlight = GanchoTokens.ColorPair.matchHighlight.resolved(
                scheme, highContrast: highContrast)
            let ink = GanchoTokens.ColorPair.ink.resolved(scheme, highContrast: highContrast)
            for base in [panel, card, selected] {
                let backdrop = Contrast.composited(highlight, over: base)
                #expect(
                    Contrast.ratio(ink, backdrop) >= Contrast.text,
                    "matchHighlight \(scheme) hc=\(highContrast)")
            }
        }
    }

    @Test("The neutral inks still read on the system surfaces", arguments: appearances)
    func neutralInksOnSystemSurfaces(scheme: ColorScheme) {
        let environment = environment(scheme)
        let hexes = scheme == .dark ? [0x1C1C1E, 0x2C2C2E] : [0xFFFFFF, 0xF5F5F7, 0xE6E6E8]
        for hex in hexes {
            let surface = resolved(hex, environment)
            for pair in [GanchoTokens.ColorPair.ink, .ink2, .ink3] {
                #expect(Contrast.ratio(pair.resolved(scheme), surface) >= Contrast.text)
            }
        }
    }

    @Test("An inverse surface keeps its text AA", arguments: appearances)
    func inverseSurface(scheme: ColorScheme) {
        let fill = GanchoTokens.ColorPair.ink.resolved(scheme)
        let text = GanchoTokens.ColorPair.panel.resolved(scheme)
        #expect(Contrast.ratio(text, fill) >= Contrast.text)
    }

    @Test(
        "The control tint reads as a label and keeps a white knob visible", arguments: appearances)
    func controlTint(scheme: ColorScheme) {
        let environment = environment(scheme)
        let tint = GanchoTokens.ColorPair.controlTint.resolved(scheme)
        let hexes = scheme == .dark ? [0x1C1C1E, 0x2C2C2E] : [0xFFFFFF, 0xE6E6E8]
        for surface in surfaces(scheme) + hexes.map({ resolved($0, environment) }) {
            #expect(Contrast.ratio(tint, surface) >= Contrast.text)
        }
        #expect(Contrast.ratio(tint, resolved(0xFFFFFF, environment)) >= Contrast.largeText)
    }

    @Test("Image overlays stay visible on black and on white images", arguments: appearances)
    func imageOverlay(scheme: ColorScheme) {
        let environment = environment(scheme)
        let overlay = GanchoTokens.ColorPair.imageOverlay.resolved(scheme)
        for image in [0x000000, 0xFFFFFF] {
            #expect(Contrast.ratio(overlay, resolved(image, environment)) >= Contrast.largeText)
        }
    }

    @MainActor @Test("Danger reads as text on its surfaces", arguments: appearances)
    func dangerText(scheme: ColorScheme) {
        let environment = environment(scheme)
        let danger = GanchoTokens.Palette.danger.resolve(in: environment)
        let system = scheme == .dark ? [0x1C1C1E, 0x2C2C2E] : [0xFFFFFF, 0xF5F5F7]
        for surface in surfaces(scheme) + system.map({ resolved($0, environment) }) {
            #expect(Contrast.ratio(danger, surface) >= Contrast.text)
        }
    }

    @Test(
        "Any system accent is darkened or lightened until it reads as text",
        arguments: [0x007AFF, 0xFF9500, 0xFFCC00, 0xAF52DE, 0xFF2D55, 0x8E8E93, 0x34C759])
    func adjustedAccentsReachAA(hex: Int) {
        for scheme in Self.appearances {
            let environment = environment(scheme)
            let surface = resolved(scheme == .dark ? 0x2C2C2E : 0xF2F2F3, environment)
            let ink = Contrast.adjusted(resolved(hex, environment), against: surface)
            #expect(Contrast.ratio(ink, surface) >= Contrast.text, "\(scheme)")
        }
    }

    @Test(
        "Status hues become readable ink on their washes",
        arguments: [0xFF9F0A, 0xFF3B30, 0x34C759, 0x007AFF])
    func readableInkOnWashes(hex: Int) {
        for scheme in Self.appearances {
            let environment = environment(scheme)
            let ink = ReadableInk(
                base: Color(
                    .sRGB, red: Double((hex >> 16) & 0xFF) / 255,
                    green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
            ).resolve(in: environment)
            let system = scheme == .dark ? [0x1C1C1E, 0x2C2C2E] : [0xFFFFFF, 0xE6E6E8]
            for surface in surfaces(scheme) + system.map({ resolved($0, environment) }) {
                #expect(Contrast.ratio(ink, surface) >= Contrast.text)
            }
        }
    }

    @MainActor
    @Test(
        "Kind and status pills stay AA on their own tinted wash",
        arguments: [0.1, 0.12, 0.14, 0.15, 0.16])
    func readableInkOnTintedWash(wash: Double) {
        let hues =
            ClipContentKind.allCases.map(GanchoTokens.Palette.kindTint(for:))
            + [
                GanchoTokens.Palette.success, GanchoTokens.Palette.warning,
                GanchoTokens.Palette.danger
            ]
        for scheme in Self.appearances {
            let environment = environment(scheme)
            let surfaces = scheme == .dark ? [0x1C1C1E, 0x2C2C2E] : [0xFFFFFF, 0xECECEC, 0xE6E6E8]
            for hue in hues {
                let base = hue.resolve(in: environment)
                let ink = ReadableInk(base: hue, onWash: wash).resolve(in: environment)
                var fill = base
                fill.opacity = base.opacity * Float(wash)
                for surface in surfaces {
                    let backdrop = Contrast.composited(fill, over: resolved(surface, environment))
                    #expect(
                        Contrast.ratio(ink, backdrop) >= Contrast.text,
                        "\(base) at \(wash) on \(String(surface, radix: 16)) \(scheme)")
                }
            }
        }
    }

    @Test("The colour hero's ratios: #008080 on white and on the dark panel")
    func colourHeroRatios() throws {
        let teal = Color.Resolved(try #require(ColorValue.parse("#008080")))
        let white = Color.Resolved(try #require(ColorValue.parse("#FFFFFF")))
        let dark = Color.Resolved(try #require(ColorValue.parse("#1C1C1E")))
        let black = Color.Resolved(try #require(ColorValue.parse("#000000")))
        #expect(abs(Contrast.ratio(teal, white) - 4.77) < 0.01)
        #expect(abs(Contrast.ratio(teal, dark) - 3.56) < 0.01)
        #expect(abs(Contrast.ratio(black, white) - 21) < 0.001)
        #expect(Contrast.label(Contrast.ratio(teal, white)) == "4.7 : 1")
        #expect(Contrast.label(Contrast.ratio(teal, dark)) == "3.5 : 1")
    }

    @Test("Grades: AA from 4.5, AA Large from 3, below AA under that; labels never round up")
    func grades() {
        #expect(Contrast.grade(4.5) == .aa)
        #expect(Contrast.grade(4.499) == .aaLarge)
        #expect(Contrast.grade(3) == .aaLarge)
        #expect(Contrast.grade(2.99) == .belowAA)
        #expect(Contrast.label(4.49) == "4.4 : 1")
        #expect(Contrast.label(2.999) == "2.9 : 1")
    }

    @Test("The swatch and the formats read 8-digit hex the same way")
    func hexParity() throws {
        let environment = environment(.light)
        let swatch = try #require(Color(hexString: "#00808080")).resolve(in: environment)
        let formats = Color.Resolved(try #require(ColorValue.parse("#00808080")))
        #expect(abs(swatch.red - formats.red) < 0.001)
        #expect(abs(swatch.green - formats.green) < 0.001)
        #expect(abs(swatch.blue - formats.blue) < 0.001)
        #expect(abs(swatch.opacity - formats.opacity) < 0.001)
    }

    @Test("A colour that already passes is left untouched")
    func passingColourIsUnchanged() {
        let environment = environment(.light)
        let black = resolved(0x000000, environment)
        #expect(Contrast.adjusted(black, against: resolved(0xFFFFFF, environment)) == black)
    }

    @Test(
        "Fills other than the lime keep black or white ink",
        arguments: [0x007AFF, 0xFFCC00, 0x1D1D1F])
    func otherFillsUseBlackOrWhite(hex: Int) {
        let fill = resolved(hex, environment(.light))
        let ink = ContrastingForeground.ink(on: fill, scheme: .light)
        #expect(ink != GanchoTokens.onAccentInk)
        #expect(Contrast.ratio(ink, fill) >= Contrast.text)
    }

    @Test(
        "A colour hero's chrome takes the fill's ink and the matching appearance",
        arguments: [
            (0xFF6B4A, ColorScheme.light), (0x0F4C4A, .dark), (0xFFFFFF, .light),
            (0x000000, .dark)
        ])
    func heroChromeOnFill(hex: Int, scheme: ColorScheme) {
        let fill = resolved(hex, environment(.light))
        let ink = ContrastingForeground.ink(on: fill, scheme: .light)
        #expect(Contrast.ratio(ink, fill) >= Contrast.text)
        #expect(ContrastingForeground.scheme(on: fill) == scheme)
        #expect(Contrast.luminance(ink) < 0.5 ? scheme == .light : scheme == .dark)
    }

    @Test("A lime hero keeps a light bar, matching its dark ink", arguments: appearances)
    func limeHeroChrome(scheme: ColorScheme) {
        let lime = GanchoTokens.ColorPair.accent.resolved(scheme)
        #expect(ContrastingForeground.scheme(on: lime) == .light)
        #expect(
            Contrast.ratio(.init(colorSpace: .sRGB, red: 0, green: 0, blue: 0), lime)
                >= Contrast.text)
    }

    @Test("Stepping keeps the hue and moves lightness the requested way")
    func steppingDirection() {
        let environment = environment(.light)
        let brand = resolved(0x34C759, environment)
        let darker = Contrast.stepped(brand, by: 0.16, lighter: false)
        let lighter = Contrast.stepped(brand, by: 0.16, lighter: true)
        #expect(Contrast.luminance(darker) < Contrast.luminance(brand))
        #expect(Contrast.luminance(lighter) > Contrast.luminance(brand))
        #expect(darker.green > darker.red && darker.green > darker.blue)
    }

    @Test("A translucent fill composites over its backdrop")
    func compositing() {
        let environment = environment(.light)
        var white = resolved(0xFFFFFF, environment)
        white.opacity = 0.5
        let mixed = Contrast.composited(white, over: resolved(0x000000, environment))
        #expect(abs(mixed.red - 0.5) < 0.001 && mixed.opacity == 1)
    }

    @Test("Accent text re-adjusted on its hover tint over a dark card reaches AA")
    func inkOnHoverTint() {
        let environment = environment(.dark)
        let card = resolved(0x2C2C2E, environment)
        let blue = resolved(0x0A84FF, environment)
        var tint = blue
        tint.opacity = 0.22
        let backdrop = Contrast.composited(tint, over: card)
        let ink = Contrast.adjusted(blue, against: card)
        #expect(Contrast.ratio(ink, backdrop) < Contrast.text)
        #expect(
            Contrast.ratio(Contrast.adjusted(ink, against: backdrop), backdrop) >= Contrast.text)
    }
}

@Suite("Light Mode & High Contrast syntax tokens")
struct SyntaxContrastTokenTests {
    private let appearances: [ColorScheme] = [.light, .dark]

    @Test("Light Mode syntax triples meet AA text contrast on the Light editor surface")
    func syntaxTokensOnLightEditorSurface() {
        let lightSurface = GanchoTokens.ColorPair.editorSurface.resolved(.light)
        for kind in GanchoSyntax.TokenKind.allCases {
            let triple = GanchoTokens.Syntax.triples(for: kind)
            let fg = GanchoTokens.ColorPair(light: triple.light, dark: triple.dark).resolved(
                .light)
            #expect(
                Contrast.ratio(fg, lightSurface) >= Contrast.text,
                "\(kind) in light mode fell below AA text contrast")
        }
        let placeholderTriple = GanchoTokens.Syntax.triples(for: .placeholder)
        let placeholderFG = GanchoTokens.ColorPair(
            light: placeholderTriple.light, dark: placeholderTriple.dark
        ).resolved(.light)
        var placeholderBG = placeholderFG
        placeholderBG.opacity = Float(GanchoTokens.Syntax.placeholderWashAlpha)
        let composited = Contrast.composited(placeholderBG, over: lightSurface)
        #expect(
            Contrast.ratio(placeholderFG, composited) >= Contrast.text,
            "placeholder on wash in light mode fell below AA text contrast")
    }

    @Test("High contrast ColorPair raises border opacity in Light and Dark modes")
    func highContrastColorPairOpacity() {
        for scheme in appearances {
            let standard = GanchoTokens.ColorPair.hairline.resolved(scheme, highContrast: false)
            let increased = GanchoTokens.ColorPair.hairline.resolved(scheme, highContrast: true)
            #expect(increased.opacity > standard.opacity)
            let standard2 = GanchoTokens.ColorPair.hairline2.resolved(scheme, highContrast: false)
            let increased2 = GanchoTokens.ColorPair.hairline2.resolved(scheme, highContrast: true)
            #expect(increased2.opacity > standard2.opacity)
        }
    }

    #if os(macOS)
        @MainActor
        @Test(
            "Light, Dark & High Contrast syntax tokens and gutter text reach AA contrast"
        )
        func syntaxGutterContrastMacOS() throws {
            let appearances: [NSAppearance.Name] = [
                .aqua, .accessibilityHighContrastAqua, .darkAqua,
                .accessibilityHighContrastDarkAqua
            ]
            for name in appearances {
                let appearance = try #require(NSAppearance(named: name))
                var gutterFG = Color.Resolved(red: 0, green: 0, blue: 0, opacity: 1)
                var gutterBG = Color.Resolved(red: 0, green: 0, blue: 0, opacity: 1)
                var commentFG = Color.Resolved(red: 0, green: 0, blue: 0, opacity: 1)
                var editorBG = Color.Resolved(red: 0, green: 0, blue: 0, opacity: 1)
                var placeholderFG = Color.Resolved(red: 0, green: 0, blue: 0, opacity: 1)
                var placeholderWash = Color.Resolved(red: 0, green: 0, blue: 0, opacity: 1)
                var conversionError: Error?
                appearance.performAsCurrentDrawingAppearance {
                    do {
                        gutterFG = try resolvedNSColor(GanchoTokens.Syntax.editorGutterText)
                        gutterBG = try resolvedNSColor(GanchoTokens.Syntax.editorGutter)
                        commentFG = try resolvedNSColor(GanchoTokens.Syntax.nsColor(for: .comment))
                        editorBG = try resolvedNSColor(GanchoTokens.Syntax.editorSurface)
                        placeholderFG = try resolvedNSColor(
                            GanchoTokens.Syntax.nsColor(for: .placeholder))
                        placeholderWash = try resolvedNSColor(
                            GanchoTokens.Syntax.nsBackgroundColor(
                                for: .placeholder, alpha: GanchoTokens.Syntax.placeholderWashAlpha))
                    } catch {
                        conversionError = error
                    }
                }
                if let conversionError { throw conversionError }
                #expect(Contrast.ratio(gutterFG, gutterBG) >= Contrast.text, "\(name.rawValue)")
                #expect(Contrast.ratio(commentFG, editorBG) >= Contrast.text, "\(name.rawValue)")
                let compositedPlaceholder = Contrast.composited(placeholderWash, over: editorBG)
                #expect(
                    Contrast.ratio(placeholderFG, compositedPlaceholder) >= Contrast.text,
                    "\(name.rawValue)")
            }
        }

        private func resolvedNSColor(_ color: NSColor) throws -> Color.Resolved {
            let srgb = try #require(color.usingColorSpace(.sRGB))
            return Color.Resolved(
                red: Float(srgb.redComponent),
                green: Float(srgb.greenComponent),
                blue: Float(srgb.blueComponent),
                opacity: Float(srgb.alphaComponent))
        }
    #endif
}
