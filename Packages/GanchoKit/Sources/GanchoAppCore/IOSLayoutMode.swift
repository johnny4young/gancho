import Foundation

/// Platform-independent mirror of SwiftUI's `UserInterfaceSizeClass` so
/// adaptive layout policy stays unit-testable on Linux and macOS.
public enum IOSHorizontalSizeClass: Sendable, Equatable {
    case compact
    case regular
    case unspecified
}

/// Which top-level navigation shell the iOS companion renders.
public enum IOSLayoutMode: Sendable, Equatable {
    /// Navigation stack with bottom capture controls (iPhone, folded Duo, narrow Slide Over).
    case compact
    /// Three-column split view with persistent sidebar (iPad, unfolded Duo).
    case split

    /// Resolves the shell from horizontal size class first so foldable phones
    /// reporting `.phone` idiom get the split layout when unfolded, and narrow
    /// iPad windows fall back to the compact stack.
    public static func resolve(
        horizontalSizeClass: IOSHorizontalSizeClass,
        isPadIdiom: Bool = false
    ) -> Self {
        switch horizontalSizeClass {
        case .regular: .split
        case .compact: .compact
        case .unspecified: isPadIdiom ? .split : .compact
        }
    }

    /// Maps navigation state across compact/split shell transitions without
    /// dropping the active clip or resurrecting a stale popped stack entry.
    public static func transition(
        from previous: Self,
        to next: Self,
        selectedID: UUID?,
        path: [UUID]
    ) -> (selectedID: UUID?, path: [UUID]) {
        guard previous != next else { return (selectedID, path) }
        switch (previous, next) {
        case (.compact, .split):
            return (selectedID: path.last ?? selectedID, path: [])
        case (.split, .compact):
            return (selectedID: selectedID, path: selectedID.map { [$0] } ?? [])
        case (.compact, .compact), (.split, .split):
            return (selectedID, path)
        }
    }

    /// Keeps split selection intact during in-flight refreshes and when the
    /// clip is retained via deep link, clearing only once a finished list
    /// genuinely omits it.
    public static func shouldClearSelection(
        selectedID: UUID?,
        visibleIDs: Set<UUID>,
        deepLinkedIDs: Set<UUID>,
        isSearching: Bool
    ) -> Bool {
        guard let selectedID, !isSearching else { return false }
        return !visibleIDs.contains(selectedID) && !deepLinkedIDs.contains(selectedID)
    }

    /// Removes a deleted clip from selection, stack path, and deep-link
    /// snapshots so a deleted item can never stay visible or copyable.
    public static func removingDeleted<Snapshot>(
        _ deletedID: UUID,
        selectedID: UUID?,
        path: [UUID],
        deepLinked: [UUID: Snapshot]
    ) -> (selectedID: UUID?, path: [UUID], deepLinked: [UUID: Snapshot]) {
        var remaining = deepLinked
        remaining.removeValue(forKey: deletedID)
        return (
            selectedID: selectedID == deletedID ? nil : selectedID,
            path: path.filter { $0 != deletedID },
            deepLinked: remaining
        )
    }
}
