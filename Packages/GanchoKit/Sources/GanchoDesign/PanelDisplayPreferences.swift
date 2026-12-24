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

extension PanelTextSize {
    /// Set once a Large saved under the old 1.15× scale has moved to Comfortable.
    nonisolated public static let largeRescaleKey = "panel-text-size-large-rescaled"

    /// Moves a Large saved before Large became 1.25× to Comfortable, once;
    /// a Large picked afterwards stays.
    nonisolated public static func migrateLegacyLarge(in defaults: UserDefaults) {
        guard !defaults.bool(forKey: largeRescaleKey) else { return }
        if defaults.string(forKey: storageKey) == large.rawValue {
            defaults.set(comfortable.rawValue, forKey: storageKey)
        }
        defaults.set(true, forKey: largeRescaleKey)
    }
}

/// In-panel text zoom actions driven by ⌘+ (⌘=), ⌘- and ⌘0.
public enum PanelZoomCommand: Equatable, Sendable {
    case zoomIn
    case zoomOut
    case reset

    /// Resolves key-equivalent input by the character typed, so Shift is
    /// accepted wherever a layout needs it for `+`, `-` or `0` (AZERTY's ⌘⇧0).
    nonisolated public static func matching(
        charactersIgnoringModifiers chars: String?,
        command: Bool,
        option: Bool,
        control: Bool
    ) -> Self? {
        guard command, !option, !control, let chars else { return nil }
        switch chars {
        case "=", "+": return .zoomIn
        case "-": return .zoomOut
        case "0": return .reset
        default: return nil
        }
    }
}

/// Carried by the zoom key notification. Only an accepting panel marks it
/// handled, so a declined key (inline edit, sheet) still reaches the responder
/// chain, held or not.
@MainActor
public final class PanelZoomRequest {
    public let command: PanelZoomCommand
    public let isRepeat: Bool
    public private(set) var handled = false

    public init(command: PanelZoomCommand, isRepeat: Bool) {
        self.command = command
        self.isRepeat = isRepeat
    }

    /// Marks the key consumed; returns the step to apply, nil for a held
    /// key's repeats so one press moves one step.
    public func accept() -> PanelZoomCommand? {
        handled = true
        return isRepeat ? nil : command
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

/// Whether the panel's recent list orders by last paste on this device, so a
/// pasted clip moves to the top; drags and double-copy merges keep their place.
/// Off by default so multi-paste flows stay in capture order.
public enum PanelPasteBehavior {
    nonisolated public static let storageKey = "panel-move-pasted-to-top"

    nonisolated public static func isEnabled(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: storageKey)
    }

    nonisolated public static func resolved(_ rawValue: String?) -> Bool? {
        switch rawValue?.lowercased() {
        case "true": true
        case "false": false
        default: nil
        }
    }
}

/// The panel display preferences a settings export carries, under the same
/// keys the app reads them from.
public struct PanelDisplaySettings: Equatable, Sendable {
    public var textSize: PanelTextSize
    public var contentFont: PanelContentFont
    public var listDensity: PanelListDensity
    public var movePastedToTop: Bool

    nonisolated public init(
        textSize: PanelTextSize, contentFont: PanelContentFont, listDensity: PanelListDensity,
        movePastedToTop: Bool = false
    ) {
        self.textSize = textSize
        self.contentFont = contentFont
        self.listDensity = listDensity
        self.movePastedToTop = movePastedToTop
    }

    nonisolated public var appSettings: [String: String] {
        [
            PanelTextSize.storageKey: textSize.rawValue,
            PanelTextSize.largeRescaleKey: "true",
            PanelContentFont.storageKey: contentFont.rawValue,
            PanelListDensity.storageKey: listDensity.rawValue,
            PanelPasteBehavior.storageKey: movePastedToTop ? "true" : "false"
        ]
    }

    /// These settings with every value `appSettings` carries; a key the
    /// export lacks keeps its current value. An export from before the Large
    /// rescale lacks the marker, so its Large reads as Comfortable.
    nonisolated public func merging(_ appSettings: [String: String]) -> Self {
        var merged = self
        if let raw = appSettings[PanelTextSize.storageKey] {
            let size = PanelTextSize.resolved(raw)
            let legacy = appSettings[PanelTextSize.largeRescaleKey] == nil && size == .large
            merged.textSize = legacy ? .comfortable : size
        }
        if let raw = appSettings[PanelContentFont.storageKey] {
            merged.contentFont = PanelContentFont.resolved(raw)
        }
        if let raw = appSettings[PanelListDensity.storageKey] {
            merged.listDensity = PanelListDensity.resolved(raw)
        }
        if let raw = appSettings[PanelPasteBehavior.storageKey],
            let enabled = PanelPasteBehavior.resolved(raw)
        {
            merged.movePastedToTop = enabled
        }
        return merged
    }
}
