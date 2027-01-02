import Foundation

/// When the keyboard is "up" in the toolbar above the list: which control is
/// focused. ↑ from the first list row (or Tab) enters `.boards`, ←→ step
/// across boards (auto-activating each), `+` (`.newBoard`), and `.filters`.
/// `nil` means the keyboard is in the list.
public enum RailFocus: Hashable, Sendable {
    case boards(Int)  // 0 = "All clips", 1…n = boards[i-1]
    case newBoard  // the "+" button at the end of the board rail
    case filters  // the filter dropdown trigger on the trailing edge
}

/// The mutable navigation state the reducer reads and rewrites. It spans the
/// search model (`selectedIndex`/`kindFilter`/`selectedBoardID`) and the panel
/// view (`railFocus`), which is exactly why the movement rules were untestable
/// while they lived as methods on the `View`.
public struct PanelNavigationState: Equatable, Sendable {
    public var railFocus: RailFocus?
    public var selectedIndex: Int
    public var kindFilter: ClipKindFilter
    public var selectedBoardID: UUID?

    public init(
        railFocus: RailFocus? = nil,
        selectedIndex: Int = 0,
        kindFilter: ClipKindFilter = .all,
        selectedBoardID: UUID? = nil
    ) {
        self.railFocus = railFocus
        self.selectedIndex = selectedIndex
        self.kindFilter = kindFilter
        self.selectedBoardID = selectedBoardID
    }
}

/// The read-only surroundings a keypress is resolved against: how many rows the
/// list shows, the board ids in rail order, and whether a clip is selected (→
/// hands focus to the peek).
public struct PanelNavigationContext: Sendable {
    public let rowCount: Int
    public let boardIDs: [UUID]
    public let hasSelection: Bool
    /// 1 for the list; the gallery's column count, so ↑↓ move by a row of
    /// cards and ←→ step within one.
    public let columns: Int
    /// False in views that hide the board/filter toolbar (such as context mode).
    public let hasRail: Bool

    public init(
        rowCount: Int, boardIDs: [UUID], hasSelection: Bool, columns: Int = 1,
        hasRail: Bool = true
    ) {
        self.rowCount = rowCount
        self.boardIDs = boardIDs
        self.hasSelection = hasSelection
        self.columns = max(1, columns)
        self.hasRail = hasRail
    }
}

/// The keys the panel's list/rail navigation reacts to. `toggle` is Space/Enter
/// on a focused rail control.
public enum PanelNavigationKey: Sendable {
    case up, down, left, right, toggle
    case focusRail
    case previousBoard
    case nextBoard
}

/// The reducer's output: the next state plus the effects the shell still has
/// to run (they can't be pure) — moving SwiftUI focus into the peek, pulling
/// the next page when the cursor nears the end, or opening the New Board /
/// Filters UI. `handled == false` maps to `KeyPress.Result.ignored`.
public struct PanelNavigationResult: Equatable, Sendable {
    public var state: PanelNavigationState
    public var handled: Bool
    public var focusPeek: Bool
    public var loadMoreAt: Int?
    public var openNewBoard: Bool = false
    public var openFilters: Bool = false
}

// Keep the keyboard state machine in one reducer so wrap-around, rail, and peek
// focus transitions stay auditable together.
// swiftlint:disable cyclomatic_complexity function_body_length
/// Pure list/rail keyboard navigation for the macOS history panel.
public enum PanelNavigation {
    public static func reduce(
        _ key: PanelNavigationKey,
        state: PanelNavigationState,
        context: PanelNavigationContext
    ) -> PanelNavigationResult {
        // swiftlint:enable cyclomatic_complexity function_body_length
        var state = state
        var handled = true
        var focusPeek = false
        var loadMoreAt: Int?
        var openNewBoard = false
        var openFilters = false

        // Always consume arrows so focus never leaves the search field — with no
        // results there is simply nothing to move (Spotlight behavior).
        func move(_ delta: Int) {
            guard context.rowCount > 0 else { return }
            state.selectedIndex =
                (state.selectedIndex + delta + context.rowCount) % context.rowCount
            // Arrowing down toward the end pulls the next page ahead of the cursor.
            if delta > 0 { loadMoreAt = state.selectedIndex }
        }

        // 0 = "All clips"; otherwise the selected board's slot (1-based).
        let currentBoardIndex: Int = {
            guard let id = state.selectedBoardID else { return 0 }
            return context.boardIDs.firstIndex(of: id).map { $0 + 1 } ?? 0
        }()

        func activateBoard(at slot: Int) {
            state.selectedBoardID =
                slot == 0
                ? nil
                : (context.boardIDs.indices.contains(slot - 1) ? context.boardIDs[slot - 1] : nil)
            state.selectedIndex = 0
        }

        func cycleBoard(by delta: Int) {
            guard context.hasRail else {
                handled = false
                return
            }
            guard !context.boardIDs.isEmpty else { return }
            let total = context.boardIDs.count + 1
            let next = (currentBoardIndex + delta + total) % total
            activateBoard(at: next)
            if case .boards = state.railFocus {
                state.railFocus = .boards(next)
            }
        }

        switch key {
        case .up:
            // ↑: out of the list at row 0 straight into the board rail.
            // In the gallery a row is `columns` cards; the first row goes to the
            // first card before leaving for the rail.
            switch state.railFocus {
            case nil:
                if state.selectedIndex >= context.columns {
                    move(-context.columns)
                } else if state.selectedIndex != 0 {
                    state.selectedIndex = 0
                } else if context.hasRail {
                    state.railFocus = .boards(currentBoardIndex)
                }
            case .boards, .newBoard, .filters:
                break  // top of the stack
            }
        case .down:
            // ↓: toolbar → back into the list. In the gallery ↓ moves a
            // row of cards: onto a shorter last row it lands on its last card,
            // and from the last row it wraps to the top of the same column.
            switch state.railFocus {
            case nil:
                let target = state.selectedIndex + context.columns
                let lastRow = max(0, context.rowCount - 1) / context.columns
                if context.columns == 1 || target < context.rowCount {
                    move(context.columns)
                } else if state.selectedIndex / context.columns < lastRow {
                    state.selectedIndex = context.rowCount - 1
                    loadMoreAt = state.selectedIndex
                } else {
                    state.selectedIndex = min(
                        state.selectedIndex % context.columns, max(0, context.rowCount - 1))
                }
            case .boards, .newBoard, .filters:
                state.railFocus = nil
                state.selectedIndex = 0
            }
        case .left:
            // ← walks left through filters → + → boards (auto-activating each).
            switch state.railFocus {
            case .boards(let i):
                if i > 0 {
                    let next = i - 1
                    state.railFocus = .boards(next)
                    activateBoard(at: next)
                }
            case .newBoard:
                let last = context.boardIDs.count
                state.railFocus = .boards(last)
                activateBoard(at: last)
            case .filters:
                state.railFocus = .newBoard
            case nil:
                if context.columns > 1, state.selectedIndex % context.columns > 0 {
                    state.selectedIndex -= 1
                } else {
                    handled = false
                }
            }
        case .right:
            // → walks right through boards (auto-activating each) → + → filters.
            switch state.railFocus {
            case .boards(let i):
                if i < context.boardIDs.count {
                    let next = i + 1
                    state.railFocus = .boards(next)
                    activateBoard(at: next)
                } else {
                    state.railFocus = .newBoard
                }
            case .newBoard:
                state.railFocus = .filters
            case .filters:
                break
            case nil:
                let next = state.selectedIndex + 1
                if context.columns > 1, !next.isMultiple(of: context.columns),
                    next < context.rowCount
                {
                    move(1)
                } else if context.hasSelection {
                    focusPeek = true
                } else {
                    handled = false
                }
            }
        case .toggle:
            // Space / Enter on a board drops into its clips without deselecting;
            // on "+" or Filters it opens that control.
            switch state.railFocus {
            case .boards(let i):
                activateBoard(at: i)
                state.railFocus = nil
            case .newBoard:
                openNewBoard = true
            case .filters:
                openFilters = true
            case nil:
                handled = false
            }
        case .focusRail:
            guard context.hasRail else {
                handled = false
                break
            }
            // Tab walks list → active board → filters, then out to native focus.
            switch state.railFocus {
            case nil:
                state.railFocus = .boards(currentBoardIndex)
            case .boards, .newBoard:
                state.railFocus = .filters
            case .filters:
                state.railFocus = nil
                handled = false
            }
        case .previousBoard:
            cycleBoard(by: -1)
        case .nextBoard:
            cycleBoard(by: 1)
        }

        return PanelNavigationResult(
            state: state, handled: handled, focusPeek: focusPeek, loadMoreAt: loadMoreAt,
            openNewBoard: openNewBoard, openFilters: openFilters)
    }
}
