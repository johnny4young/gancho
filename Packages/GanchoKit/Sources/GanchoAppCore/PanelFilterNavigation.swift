import Foundation

/// One keyboard-navigable slot in the panel's custom filter popover.
public enum PanelFilterEntry: Hashable, Sendable, Identifiable {
    case mode
    case kind(ClipKindFilter)
    case sourceApp(String?)
    case saveFilter
    case clearFilters

    public var id: String {
        switch self {
        case .mode: "mode"
        case .kind(let kind): "kind-\(kind.rawValue)"
        case .sourceApp(let bundleID): "app-\(bundleID ?? "all")"
        case .saveFilter: "save-filter"
        case .clearFilters: "clear-filters"
        }
    }
}

/// Pure ordering and cursor helpers for `PanelFilterPopover`.
public enum PanelFilterNavigation {
    /// Available search modes in segmented order.
    public static func modes(showsMeaning: Bool) -> [PanelSearchMode] {
        let base: [PanelSearchMode] = [.fuzzy, .exact, .regex]
        return showsMeaning ? base + [.meaning] : base
    }

    /// Ordered keyboard rows matching what the popover renders.
    public static func entries(
        sourceAppBundleIDs: [String],
        canSaveFilter: Bool,
        canClearFilters: Bool
    ) -> [PanelFilterEntry] {
        var rows: [PanelFilterEntry] = [.mode]
        rows += ClipKindFilter.allCases.map(PanelFilterEntry.kind)
        if !sourceAppBundleIDs.isEmpty {
            rows.append(.sourceApp(nil))
            rows += sourceAppBundleIDs.map(PanelFilterEntry.sourceApp)
        }
        if canSaveFilter { rows.append(.saveFilter) }
        if canClearFilters { rows.append(.clearFilters) }
        return rows
    }

    /// Clamped vertical movement across popover rows.
    public static func moveHighlight(_ index: Int, by delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(index + delta, 0), count - 1)
    }

    /// Clamped horizontal movement across search mode segments.
    public static func stepMode(
        _ current: PanelSearchMode, by delta: Int, showsMeaning: Bool
    ) -> PanelSearchMode {
        let available = modes(showsMeaning: showsMeaning)
        guard let index = available.firstIndex(of: current) else { return .fuzzy }
        let next = min(max(index + delta, 0), available.count - 1)
        return available[next]
    }
}
