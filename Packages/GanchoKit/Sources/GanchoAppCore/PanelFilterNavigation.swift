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

/// The popover's keyboard order.
public enum PanelFilterNavigation {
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

    /// The entry `delta` rows from `entry`, stopping at either end. Followed by
    /// identity, so a capture that reorders the apps never moves the highlight.
    public static func moved(
        from entry: PanelFilterEntry, by delta: Int, in rows: [PanelFilterEntry]
    ) -> PanelFilterEntry {
        let index = rows.firstIndex(of: entry) ?? 0
        let next = TransformCatalog.movedHighlight(index, by: delta, count: rows.count)
        return rows.indices.contains(next) ? rows[next] : .mode
    }
}
