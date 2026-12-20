import CoreGraphics
import GanchoKit
import SwiftUI

/// Text scaling for Gancho's history panel: a multiplier over the panel's own
/// text styles (`PanelTextStyle`), because macOS SwiftUI does not scale text
/// through Dynamic Type.
public enum PanelTextSize: String, CaseIterable, Identifiable, Sendable {
    nonisolated public static let storageKey = "panel-text-size"

    case small
    case standard
    case comfortable
    case large

    nonisolated public var id: String { rawValue }

    nonisolated public static func resolved(_ rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? .standard
    }

    /// One step larger, clamped at `.large`.
    nonisolated public var zoomedIn: Self {
        switch self {
        case .small: .standard
        case .standard: .comfortable
        case .comfortable, .large: .large
        }
    }

    /// One step smaller, clamped at `.small`.
    nonisolated public var zoomedOut: Self {
        switch self {
        case .small, .standard: .small
        case .comfortable: .standard
        case .large: .comfortable
        }
    }

    nonisolated public func applying(_ command: PanelZoomCommand) -> Self {
        switch command {
        case .zoomIn: zoomedIn
        case .zoomOut: zoomedOut
        case .reset: .standard
        }
    }
}

/// In-panel text zoom actions driven by ⌘+ (⌘=), ⌘- and ⌘0.
public enum PanelZoomCommand: Equatable, Sendable {
    case zoomIn
    case zoomOut
    case reset

    /// Resolves key-equivalent input across keyboard layouts where `+` may or
    /// may not require Shift.
    nonisolated public static func matching(
        charactersIgnoringModifiers chars: String?,
        command: Bool,
        shift: Bool,
        option: Bool,
        control: Bool
    ) -> Self? {
        guard command, !option, !control, let chars else { return nil }
        if chars == "=" || chars == "+" {
            return .zoomIn
        }
        guard !shift else { return nil }
        switch chars {
        case "-": return .zoomOut
        case "0": return .reset
        default: return nil
        }
    }
}

/// Font family used for clip content in the history list and peek preview.
/// Interface chrome keeps Gancho's bundled face so visual identity stays intact.
public enum PanelContentFont: String, CaseIterable, Identifiable, Sendable {
    nonisolated public static let storageKey = "panel-content-font"

    case geist
    case system
    case monospace

    nonisolated public var id: String { rawValue }

    nonisolated public static func resolved(_ rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? .geist
    }
}

/// Useful starting sizes for the panel. Manual edge resizing remains available
/// and is remembered; presets are shortcuts, not modes that lock the window.
public enum PanelSizePreset: String, CaseIterable, Identifiable, Sendable {
    case compact
    case standard
    case large

    public var id: String { rawValue }

    public var contentSize: CGSize {
        switch self {
        case .compact: CGSize(width: 760, height: 480)
        case .standard: CGSize(width: 864, height: 540)
        case .large: CGSize(width: 1_080, height: 680)
        }
    }

    /// The preset a remembered size came from; nil after a manual resize.
    nonisolated public static func matching(_ size: CGSize) -> Self? {
        allCases.first {
            abs($0.contentSize.width - size.width) <= 1
                && abs($0.contentSize.height - size.height) <= 1
        }
    }
}

/// Whether the panel lets the desktop show through. Off by default: a solid
/// panel keeps clips legible over any wallpaper or window.
public enum PanelTranslucency {
    public static let storageKey = "panel-translucent-background"

    /// Liquid Glass translucency only exists on macOS 26 / iOS 26 and later.
    nonisolated public static var supportsGlass: Bool {
        if #available(macOS 26.0, iOS 26.0, *) { true } else { false }
    }

    nonisolated public static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: storageKey)
    }

    /// Whether glass translucency should actually be rendered on this OS.
    nonisolated public static func isEffective(in defaults: UserDefaults) -> Bool {
        isEffective(enabled: isEnabled(in: defaults))
    }

    /// The same gate for a value already read, e.g. through `@AppStorage`.
    nonisolated public static func isEffective(enabled: Bool) -> Bool {
        supportsGlass && enabled
    }
}

/// The optional ambient wash behind the peek: a faint field of the selected
/// clip's colour. Off by default; Settings owns the toggle.
public enum PanelAmbientTint {
    public static let storageKey = "panel-ambient-tint"

    /// Legibility first: no wash when the user reduced transparency or asked
    /// for more contrast, whatever the toggle says.
    nonisolated public static func isShown(
        enabled: Bool, reduceTransparency: Bool, increasedContrast: Bool
    ) -> Bool {
        enabled && !reduceTransparency && !increasedContrast
    }

    /// The wash's peak strength: 7 % in dark, 10 % in light, where a tint
    /// needs a little more colour to register on a pale surface.
    nonisolated public static func opacity(dark: Bool) -> Double {
        dark ? 0.07 : 0.10
    }

    /// A masked clip or Private Mode gets no wash at all: an image's own
    /// colour, or even the kind's tint, would hint at what the mask hides.
    nonisolated public static func washes(masked: Bool, privateMode: Bool) -> Bool {
        !masked && !privateMode
    }
}

/// How the history renders: the keyboard list, or a gallery of cards for
/// visual browsing. ⌘G toggles; the choice is remembered.
public enum PanelLayout: String, CaseIterable, Sendable {
    public static let storageKey = "panel-layout"

    case list
    case gallery

    public var toggled: PanelLayout { self == .list ? .gallery : .list }

    public static func resolved(_ rawValue: String?) -> PanelLayout {
        rawValue.flatMap(Self.init(rawValue:)) ?? .list
    }

    /// Cards want about 168 pt each; never fewer than two across.
    nonisolated public static func galleryColumns(forWidth width: CGFloat) -> Int {
        max(2, Int(width / 168))
    }
}

/// Row density for the macOS history panel list: two-line cards by default,
/// or single-line rows for scanning 25–30 recent clips at once.
public enum PanelListDensity: String, CaseIterable, Identifiable, Sendable {
    nonisolated public static let storageKey = "panel-list-density"

    case standard
    case compact

    nonisolated public var id: String { rawValue }

    nonisolated public var toggled: Self { self == .standard ? .compact : .standard }

    nonisolated public static func resolved(_ rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? .standard
    }

    /// Vertical gap between list rows.
    nonisolated public var rowSpacing: CGFloat {
        switch self {
        case .standard: 2
        case .compact: 1
        }
    }
}
