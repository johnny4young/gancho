import GanchoKit

/// What the panel is doing, as far as the footer's key hints care.
public enum PanelFooterState: Sendable, Equatable {
    case list
    case actionPanel
    case stack
    /// The history itself is empty: nothing to pick or paste.
    case empty
    /// A query or filter emptied the list.
    case noMatches

    /// The action panel owns the keys while open; the stack replaces the peek.
    /// `listIsEmpty` means the list shows its empty state, not a search in flight.
    public static func resolve(
        actionPanelIsOpen: Bool, stackIsOpen: Bool, historyEmpty: Bool, narrowed: Bool,
        listIsEmpty: Bool
    ) -> Self {
        if actionPanelIsOpen { return .actionPanel }
        if stackIsOpen { return .stack }
        if historyEmpty, !narrowed { return .empty }
        if narrowed, listIsEmpty { return .noMatches }
        return .list
    }
}

/// One key hint in the footer's trailing group; the raw value names its
/// accessibility identifier.
public enum PanelFooterHint: String, Sendable {
    case alternative, eyedropper, pick, run, close, navigate, settings, keys
    case privateModeOff = "private-mode-off"
    case addToStack = "add-to-stack"
    case pasteNth = "paste-nth"

    /// Only situational hints appear in the footer; permanent navigation hints
    /// live in ⌘/ and first-run onboarding so the healthy panel stays quiet.
    public static func hints(
        for state: PanelFooterState, hasAlternative: Bool = false, offersEyedropper: Bool = false,
        privateModeOff: Bool = false
    ) -> [Self] {
        if state == .actionPanel { return [.pick, .run, .close] }
        var hints: [Self] = []
        if hasAlternative { hints.append(.alternative) }
        if offersEyedropper, state == .list { hints.append(.eyedropper) }
        if privateModeOff { hints.append(.privateModeOff) }
        switch state {
        case .actionPanel: break
        case .list, .noMatches: break
        case .stack: hints.append(.addToStack)
        case .empty: hints += [.settings, .keys]
        }
        return hints
    }
}

/// Decides whether the status footer needs to render at all. In a healthy state
/// with no pending stack or situational hints, the footer collapses to zero
/// height so clips and the peek gain vertical space.
public struct PanelFooterVisibility: Sendable, Equatable {
    public static let pendingSyncThreshold = 5

    public let showsCaptureChip: Bool
    public let showsSyncStatus: Bool
    public let showsPasteStack: Bool
    public let showsHints: Bool

    public var isVisible: Bool {
        showsCaptureChip || showsSyncStatus || showsPasteStack || showsHints
    }

    public static func resolve(
        chip: PanelCaptureChip,
        syncStatus: SyncStatus,
        hasPasteStackEntries: Bool,
        awaitsFirstCopy: Bool,
        hints: [PanelFooterHint]
    ) -> Self {
        let captureNeedsAttention: Bool =
            if awaitsFirstCopy {
                true
            } else if case .capturing = chip {
                false
            } else {
                true
            }

        let syncNeedsAttention: Bool =
            switch syncStatus {
            case .paused, .failed: true
            case .pending(let count): count >= pendingSyncThreshold
            case .idle, .syncing, .upToDate: false
            }

        return Self(
            showsCaptureChip: captureNeedsAttention,
            showsSyncStatus: syncNeedsAttention,
            showsPasteStack: hasPasteStackEntries,
            showsHints: !hints.isEmpty)
    }
}
