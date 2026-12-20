import SwiftUI

#if canImport(AppKit)
    import AppKit
    private typealias PlatformFont = NSFont
#else
    import UIKit
    private typealias PlatformFont = UIFont
#endif

/// The panel's text styles, set in the bundled faces. macOS SwiftUI does not
/// scale text through `dynamicTypeSize`, so on the Mac each style is sized from
/// the system's own point size times `panelTypeScale`; iOS keeps Dynamic Type.
public enum PanelTextStyle: Sendable, CaseIterable {
    case title2, title3, headline, body, callout, subheadline, footnote, caption, caption2

    /// Minimum base point size on macOS so panel captions and footnotes stay
    /// readable at Standard scale.
    nonisolated public static let minimumBaseSize: CGFloat = 11

    /// The system's current point size for this style, floored on macOS.
    public var baseSize: CGFloat {
        let systemSize = PlatformFont.preferredFont(forTextStyle: platformStyle).pointSize
        #if os(macOS)
            return max(Self.minimumBaseSize, systemSize)
        #else
            return systemSize
        #endif
    }

    public var defaultWeight: Font.Weight {
        self == .headline ? .semibold : .regular
    }

    /// Resolves the bundled face at this style and `scale` (Dynamic Type on iOS).
    public func font(
        scale: CGFloat = 1, weight: Font.Weight? = nil, design: Font.Design = .default
    ) -> Font {
        let resolvedWeight = weight ?? defaultWeight
        #if os(iOS)
            return GanchoType.font(
                design: design, size: defaultSize, weight: resolvedWeight,
                relativeTo: textStyle)
        #else
            return GanchoType.font(
                design: design, size: baseSize * scale, weight: resolvedWeight)
        #endif
    }

    /// Resolves a clip-content face honoring `contentFont` (Geist, System SF,
    /// or Monospace).
    public func contentFont(
        _ contentFont: PanelContentFont, scale: CGFloat = 1, weight: Font.Weight? = nil
    ) -> Font {
        let resolvedWeight = weight ?? defaultWeight
        switch contentFont {
        case .geist:
            return font(scale: scale, weight: resolvedWeight, design: .default)
        case .system:
            #if os(iOS)
                return .system(textStyle, design: .default, weight: resolvedWeight)
            #else
                return .system(size: baseSize * scale, weight: resolvedWeight, design: .default)
            #endif
        case .monospace:
            return font(scale: scale, weight: resolvedWeight, design: .monospaced)
        }
    }

    #if os(iOS)
        /// The style's size at the default Dynamic Type setting, which a custom
        /// face scales from.
        var defaultSize: CGFloat { Self.defaultSizes[self] ?? baseSize }

        private static let defaultSizes: [PanelTextStyle: CGFloat] = {
            let traits = UITraitCollection(preferredContentSizeCategory: .large)
            return Dictionary(
                uniqueKeysWithValues: allCases.map {
                    (
                        $0,
                        PlatformFont.preferredFont(
                            forTextStyle: $0.platformStyle, compatibleWith: traits
                        ).pointSize
                    )
                })
        }()
    #endif

    var textStyle: Font.TextStyle {
        switch self {
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .body: .body
        case .callout: .callout
        case .subheadline: .subheadline
        case .footnote: .footnote
        case .caption: .caption
        case .caption2: .caption2
        }
    }

    private var platformStyle: PlatformFont.TextStyle {
        switch self {
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .body: .body
        case .callout: .callout
        case .subheadline: .subheadline
        case .footnote: .footnote
        case .caption: .caption1
        case .caption2: .caption2
        }
    }
}

extension EnvironmentValues {
    /// Multiplier for the panel's text and the metrics that follow it; the
    /// Text size preference sets it at the panel root.
    @Entry public var panelTypeScale: CGFloat = 1
    /// Content font preference for clip text in the list and peek preview.
    @Entry public var panelContentFont: PanelContentFont = .geist
}

extension PanelTextSize {
    nonisolated public var scale: CGFloat {
        switch self {
        case .small: 0.9
        case .standard: 1
        case .comfortable: 1.1
        case .large: 1.25
        }
    }
}

private struct PanelContentFontModifier: ViewModifier {
    @Environment(\.panelTypeScale) private var scale
    @Environment(\.panelContentFont) private var contentFont
    let style: PanelTextStyle
    let weight: Font.Weight
    let digits: Bool

    func body(content: Content) -> some View {
        let resolved = style.contentFont(contentFont, scale: scale, weight: weight)
        content.font(digits ? resolved.monospacedDigit() : resolved)
    }
}

private struct PanelFontModifier: ViewModifier {
    @Environment(\.panelTypeScale) private var scale
    let style: PanelTextStyle?
    let size: CGFloat
    let weight: Font.Weight
    let design: Font.Design
    let digits: Bool

    func body(content: Content) -> some View {
        content.font(digits ? font.monospacedDigit() : font)
    }

    private var font: Font {
        if let style {
            return style.font(scale: scale, weight: weight, design: design)
        }
        return GanchoType.font(design: design, size: size * scale, weight: weight)
    }
}

extension View {
    /// A panel text style at the current type scale.
    public func panelFont(
        _ style: PanelTextStyle, _ weight: Font.Weight? = nil, design: Font.Design = .default,
        digits: Bool = false
    ) -> some View {
        modifier(
            PanelFontModifier(
                style: style, size: 0, weight: weight ?? style.defaultWeight, design: design,
                digits: digits))
    }

    /// A clip-content text style at the current type scale and content font.
    public func panelContentFont(
        _ style: PanelTextStyle, _ weight: Font.Weight? = nil, digits: Bool = false
    ) -> some View {
        modifier(
            PanelContentFontModifier(
                style: style, weight: weight ?? style.defaultWeight, digits: digits))
    }

    /// A fixed base size (glyphs, monograms, empty-state symbols) at the
    /// current type scale.
    public func panelFont(
        size: CGFloat, _ weight: Font.Weight = .regular, design: Font.Design = .default
    ) -> some View {
        modifier(
            PanelFontModifier(style: nil, size: size, weight: weight, design: design, digits: false)
        )
    }
}
