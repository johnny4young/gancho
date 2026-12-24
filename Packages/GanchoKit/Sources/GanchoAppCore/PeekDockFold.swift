/// Which of the peek dock's verbs stay in the row. The dock shows at most the
/// primary verb plus one contextual secondary verb (alongside Actions ⌘K, for
/// three controls total); everything else lives in Actions and keeps its
/// keyboard shortcut.
public enum PeekDockFold {
    public struct Tier: Hashable, Sendable {
        /// The verbs in the row, in dock order.
        public let visible: [String]
        /// The first verb drops its target ("Paste" for "Paste into Figma").
        public let shortPrimary: Bool
    }

    /// Priority order for the single contextual secondary verb in the dock.
    static let contextualVerbPriority: [String] = [
        "image-copy-text",
        "preview-convert",
        "preview-copy",
        "preview-paste-plain"
    ]

    /// The tiers, widest first: primary + contextual verb, then primary alone.
    /// When a short primary title exists, it is tried before folding the
    /// contextual verb so primary text never truncates.
    public static func tiers(for ids: [String], primaryHasShortTitle: Bool = false) -> [Tier] {
        guard let primary = ids.first else { return [] }
        let idSet = Set(ids)
        let contextual = contextualVerbPriority.first { $0 != primary && idSet.contains($0) }
        var rows: [[String]] = []
        if let contextual {
            rows.append([primary, contextual])
        }
        rows.append([primary])
        return rows.flatMap { row in
            [Tier(visible: row, shortPrimary: false)]
                + (primaryHasShortTitle ? [Tier(visible: row, shortPrimary: true)] : [])
        }
    }
}
