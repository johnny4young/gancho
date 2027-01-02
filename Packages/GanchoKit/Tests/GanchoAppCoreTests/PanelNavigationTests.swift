import Foundation
import Testing

@testable import GanchoAppCore

/// Pure keyboard-navigation reducer for the macOS history panel. These pin the
/// movement rules (list ↔ rails, wrap-around, chip toggling, focus hand-off,
/// prefetch trigger) that were untestable while they lived as `PanelView`
/// methods.
@Suite("Panel keyboard navigation")
struct PanelNavigationTests {
    private let boardA = UUID()
    private let boardB = UUID()

    private func context(rowCount: Int = 5, hasSelection: Bool = true) -> PanelNavigationContext {
        PanelNavigationContext(
            rowCount: rowCount, boardIDs: [boardA, boardB], hasSelection: hasSelection)
    }

    // MARK: - List movement

    @Test func downArrowAdvancesSelectionAndRequestsPrefetch() {
        let result = PanelNavigation.reduce(
            .down, state: PanelNavigationState(selectedIndex: 0), context: context())
        #expect(result.state.selectedIndex == 1)
        #expect(result.handled)
        #expect(result.loadMoreAt == 1)  // arrowing down prefetches ahead of the cursor
    }

    @Test func downArrowWrapsAtTheEnd() {
        let result = PanelNavigation.reduce(
            .down, state: PanelNavigationState(selectedIndex: 4), context: context(rowCount: 5))
        #expect(result.state.selectedIndex == 0)
    }

    @Test func upArrowMovesUpWithoutPrefetch() {
        let result = PanelNavigation.reduce(
            .up, state: PanelNavigationState(selectedIndex: 2), context: context())
        #expect(result.state.selectedIndex == 1)
        #expect(result.loadMoreAt == nil)  // only downward motion prefetches
    }

    @Test func arrowsAreAlwaysHandledEvenWithNoRows() {
        // Returning .ignored would let the arrow steal focus from the search field.
        let result = PanelNavigation.reduce(
            .down, state: PanelNavigationState(selectedIndex: 0),
            context: context(rowCount: 0, hasSelection: false))
        #expect(result.handled)
        #expect(result.state.selectedIndex == 0)
        #expect(result.loadMoreAt == nil)
    }

    // MARK: - Entering / leaving the board rail

    @Test func upAtRowZeroEntersTheBoardRailDirectly() {
        let intoBoards = PanelNavigation.reduce(
            .up, state: PanelNavigationState(selectedIndex: 0), context: context())
        #expect(intoBoards.state.railFocus == .boards(0))  // no board selected → "All clips"
    }

    @Test func upIntoBoardsHighlightsTheSelectedBoard() {
        let state = PanelNavigationState(selectedIndex: 0, selectedBoardID: boardB)
        let result = PanelNavigation.reduce(.up, state: state, context: context())
        #expect(result.state.railFocus == .boards(2))  // boardB is slot 2 (1-based, All is 0)
    }

    @Test func downFromBoardRailReturnsToTheListTop() {
        let state = PanelNavigationState(railFocus: .boards(2), selectedIndex: 4)
        let result = PanelNavigation.reduce(.down, state: state, context: context())
        #expect(result.state.railFocus == nil)
        #expect(result.state.selectedIndex == 0)
    }

    @Test func upAtTheTopBoardRailIsANoOp() {
        let state = PanelNavigationState(railFocus: .boards(0))
        let result = PanelNavigation.reduce(.up, state: state, context: context())
        #expect(result.state.railFocus == .boards(0))
        #expect(result.handled)
    }

    // MARK: - Horizontal rail movement + focus hand-off

    @Test func arrowsMoveAcrossBoardsAutoActivatingNewBoardAndFilters() {
        let rightToA = PanelNavigation.reduce(
            .right, state: PanelNavigationState(railFocus: .boards(0), selectedIndex: 3),
            context: context())
        #expect(rightToA.state.railFocus == .boards(1))
        #expect(rightToA.state.selectedBoardID == boardA)
        #expect(rightToA.state.selectedIndex == 0)

        let rightToB = PanelNavigation.reduce(
            .right, state: rightToA.state, context: context())
        #expect(rightToB.state.railFocus == .boards(2))
        #expect(rightToB.state.selectedBoardID == boardB)

        // Past the last board → "+" without changing the active board.
        let rightToNew = PanelNavigation.reduce(
            .right, state: rightToB.state, context: context())
        #expect(rightToNew.state.railFocus == .newBoard)
        #expect(rightToNew.state.selectedBoardID == boardB)

        // Past "+" → Filters without changing the active board.
        let rightToFilters = PanelNavigation.reduce(
            .right, state: rightToNew.state, context: context())
        #expect(rightToFilters.state.railFocus == .filters)
        #expect(rightToFilters.state.selectedBoardID == boardB)

        // Clamped at Filters.
        let clampedHigh = PanelNavigation.reduce(
            .right, state: rightToFilters.state, context: context())
        #expect(clampedHigh.state.railFocus == .filters)

        // Stepping back: Filters → "+" → last board (auto-activated) → boardA → All.
        let backToNew = PanelNavigation.reduce(
            .left, state: rightToFilters.state, context: context())
        #expect(backToNew.state.railFocus == .newBoard)
        #expect(backToNew.state.selectedBoardID == boardB)

        let backToB = PanelNavigation.reduce(
            .left, state: backToNew.state, context: context())
        #expect(backToB.state.railFocus == .boards(2))
        #expect(backToB.state.selectedBoardID == boardB)

        let backToA = PanelNavigation.reduce(
            .left, state: backToB.state, context: context())
        #expect(backToA.state.railFocus == .boards(1))
        #expect(backToA.state.selectedBoardID == boardA)

        let backToAll = PanelNavigation.reduce(
            .left, state: backToA.state, context: context())
        #expect(backToAll.state.railFocus == .boards(0))
        #expect(backToAll.state.selectedBoardID == nil)

        let clampedLow = PanelNavigation.reduce(
            .left, state: backToAll.state, context: context())
        #expect(clampedLow.state.railFocus == .boards(0))
        #expect(clampedLow.state.selectedBoardID == nil)
    }

    @Test func downFromNewBoardAndFiltersReturnsToListTop() {
        for focus in [RailFocus.newBoard, .filters] {
            let result = PanelNavigation.reduce(
                .down, state: PanelNavigationState(railFocus: focus, selectedIndex: 3),
                context: context())
            #expect(result.state.railFocus == nil)
            #expect(result.state.selectedIndex == 0)
            #expect(result.handled)
        }
    }

    @Test func rightInTheListHandsFocusToThePeekWhenAClipIsSelected() {
        let withSelection = PanelNavigation.reduce(
            .right, state: PanelNavigationState(), context: context(hasSelection: true))
        #expect(withSelection.focusPeek)
        #expect(withSelection.handled)

        let withoutSelection = PanelNavigation.reduce(
            .right, state: PanelNavigationState(), context: context(hasSelection: false))
        #expect(!withoutSelection.focusPeek)
        #expect(!withoutSelection.handled)  // nothing to hand off to → let the key propagate
    }

    @Test func leftInTheListIsIgnored() {
        // ← in the list is the search-field cursor, so the reducer must not eat it.
        let result = PanelNavigation.reduce(
            .left, state: PanelNavigationState(), context: context())
        #expect(!result.handled)
    }

    // MARK: - Toggling rail controls & direct shortcuts

    @Test func toggleBoardConfirmsAndDropsToListWithoutDeselecting() {
        let confirmB = PanelNavigation.reduce(
            .toggle, state: PanelNavigationState(railFocus: .boards(2), selectedBoardID: boardB),
            context: context())
        #expect(confirmB.state.selectedBoardID == boardB)
        #expect(confirmB.state.railFocus == nil)
        #expect(confirmB.state.selectedIndex == 0)

        let pickAll = PanelNavigation.reduce(
            .toggle, state: PanelNavigationState(railFocus: .boards(0), selectedBoardID: boardB),
            context: context())
        #expect(pickAll.state.selectedBoardID == nil)
        #expect(pickAll.state.railFocus == nil)
    }

    @Test func toggleNewBoardAndFiltersEmitActionsWithoutChangingBoard() {
        let newBoard = PanelNavigation.reduce(
            .toggle, state: PanelNavigationState(railFocus: .newBoard, selectedBoardID: boardA),
            context: context())
        #expect(newBoard.openNewBoard)
        #expect(!newBoard.openFilters)
        #expect(newBoard.state.selectedBoardID == boardA)

        let filters = PanelNavigation.reduce(
            .toggle, state: PanelNavigationState(railFocus: .filters, selectedBoardID: boardA),
            context: context())
        #expect(filters.openFilters)
        #expect(!filters.openNewBoard)
        #expect(filters.state.selectedBoardID == boardA)
    }

    @Test func tabWalksTheRailThenLeavesAfterFilters() {
        let toBoards = PanelNavigation.reduce(
            .focusRail, state: PanelNavigationState(selectedBoardID: boardB), context: context())
        #expect(toBoards.state.railFocus == .boards(2))

        let toFilters = PanelNavigation.reduce(
            .focusRail, state: toBoards.state, context: context())
        #expect(toFilters.state.railFocus == .filters)

        // Past Filters the key is unhandled, so native focus moves on.
        let out = PanelNavigation.reduce(
            .focusRail, state: toFilters.state, context: context())
        #expect(out.state.railFocus == nil)
        #expect(!out.handled)

        let newToFilters = PanelNavigation.reduce(
            .focusRail, state: PanelNavigationState(railFocus: .newBoard), context: context())
        #expect(newToFilters.state.railFocus == .filters)
    }

    @Test func previousAndNextBoardCycleAndWrap() {
        let prevFromAll = PanelNavigation.reduce(
            .previousBoard, state: PanelNavigationState(selectedIndex: 2), context: context())
        #expect(prevFromAll.state.selectedBoardID == boardB)
        #expect(prevFromAll.state.selectedIndex == 0)

        let nextFromB = PanelNavigation.reduce(
            .nextBoard,
            state: PanelNavigationState(railFocus: .boards(2), selectedBoardID: boardB),
            context: context())
        #expect(nextFromB.state.selectedBoardID == nil)
        #expect(nextFromB.state.railFocus == .boards(0))

        let nextFromAll = PanelNavigation.reduce(
            .nextBoard, state: PanelNavigationState(), context: context())
        #expect(nextFromAll.state.selectedBoardID == boardA)

        let emptyBoards = PanelNavigation.reduce(
            .nextBoard, state: PanelNavigationState(selectedIndex: 3),
            context: PanelNavigationContext(rowCount: 5, boardIDs: [], hasSelection: true))
        #expect(emptyBoards.state.selectedBoardID == nil)
        #expect(emptyBoards.state.selectedIndex == 3)
        #expect(emptyBoards.handled)
    }

    @Test func hiddenRailBlocksRailEntryAndBoardCycling() {
        let noRail = PanelNavigationContext(
            rowCount: 5, boardIDs: [boardA, boardB], hasSelection: true, hasRail: false)

        let upAtTop = PanelNavigation.reduce(
            .up, state: PanelNavigationState(selectedIndex: 0), context: noRail)
        #expect(upAtTop.state.railFocus == nil)
        #expect(upAtTop.state.selectedIndex == 0)

        let tab = PanelNavigation.reduce(
            .focusRail, state: PanelNavigationState(selectedIndex: 2), context: noRail)
        #expect(!tab.handled)
        #expect(tab.state.railFocus == nil)

        let next = PanelNavigation.reduce(
            .nextBoard, state: PanelNavigationState(selectedIndex: 2), context: noRail)
        #expect(!next.handled)
        #expect(next.state.selectedBoardID == nil)
        #expect(next.state.selectedIndex == 2)

        let prev = PanelNavigation.reduce(
            .previousBoard, state: PanelNavigationState(selectedIndex: 2), context: noRail)
        #expect(!prev.handled)
        #expect(prev.state.selectedBoardID == nil)
        #expect(prev.state.selectedIndex == 2)
    }

    @Test func toggleOutsideARailIsNotHandled() {
        let result = PanelNavigation.reduce(
            .toggle, state: PanelNavigationState(), context: context())
        #expect(!result.handled)  // Space in the list falls through to the search field
    }
}
