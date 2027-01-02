/// The empty panel's three-key lesson: shown in the peek column while the
/// history is genuinely empty and nothing has been pasted back yet. Once the
/// first paste lands it never returns.
public enum PanelFirstRunStage {
    /// Set on the first paste-back by any route (Enter, a transform, a snippet,
    /// Smart Paste); local and content-free.
    public static let pasteBackKey = "first-pasteback-at"

    /// A shortcut's display string as keycaps: each leading modifier glyph on
    /// its own, then the key ("⇧⌘V" → ⇧ ⌘ V, "⌥Space" → ⌥ Space).
    public static func keycaps(for shortcut: String) -> [String] {
        let modifiers: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]
        let leading = shortcut.prefix { modifiers.contains($0) }
        let key = shortcut.dropFirst(leading.count)
        return leading.map(String.init) + (key.isEmpty ? [] : [String(key)])
    }

    /// `narrowed` means a query or filter emptied the list, not an empty history.
    public static func isShown(historyEmpty: Bool, narrowed: Bool, hasPastedBack: Bool) -> Bool {
        awaitsFirstCopy(historyEmpty: historyEmpty, narrowed: narrowed) && !hasPastedBack
    }

    /// The footer says capture is waiting while the history itself is empty.
    public static func awaitsFirstCopy(historyEmpty: Bool, narrowed: Bool) -> Bool {
        historyEmpty && !narrowed
    }
}

/// How a clip was reused.
public enum ReuseRoute: Sendable, CaseIterable {
    case paste, transform, snippet, smartPaste, drag

    /// Whether Gancho pasted into another app; a drag does not count.
    public var isPasteBack: Bool {
        switch self {
        case .paste, .transform, .snippet, .smartPaste: true
        case .drag: false
        }
    }
}
