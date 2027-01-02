import GanchoKit

/// The compact home's active type and app filters, mirrored as removable chips
/// under the board rail. The board is not a chip: it already shows on the rail.
public enum HistoryFilterChip: Hashable, Sendable {
    case kind(ClipContentKind)
    /// A type group picked in the sidebar, which a compact width has no row for.
    case group(ClipKindFilter)
    case app(bundleID: String)

    public static func chips(
        kind: ClipContentKind?, group: ClipKindFilter = .all, appBundleID: String?
    ) -> [HistoryFilterChip] {
        var chips: [HistoryFilterChip] = []
        if let kind { chips.append(.kind(kind)) }
        if group != .all { chips.append(.group(group)) }
        if let appBundleID, !appBundleID.isEmpty { chips.append(.app(bundleID: appBundleID)) }
        return chips
    }
}
