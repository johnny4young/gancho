import Foundation
import Testing

@testable import GanchoAppCore

@Suite("IOSLayoutMode")
struct IOSLayoutModeTests {
    @Test func resolvesFromHorizontalSizeClassOverDeviceIdiom() {
        #expect(
            IOSLayoutMode.resolve(horizontalSizeClass: .regular, isPadIdiom: false) == .split)
        #expect(
            IOSLayoutMode.resolve(horizontalSizeClass: .regular, isPadIdiom: true) == .split)
        #expect(
            IOSLayoutMode.resolve(horizontalSizeClass: .compact, isPadIdiom: false) == .compact)
        #expect(
            IOSLayoutMode.resolve(horizontalSizeClass: .compact, isPadIdiom: true) == .compact)
    }

    @Test func fallsBackToIdiomOnlyWhenSizeClassIsUnspecified() {
        #expect(
            IOSLayoutMode.resolve(horizontalSizeClass: .unspecified, isPadIdiom: true) == .split)
        #expect(
            IOSLayoutMode.resolve(horizontalSizeClass: .unspecified, isPadIdiom: false) == .compact)
    }

    @Test func unfoldPromotesTopOfStackAndClearsPath() {
        let first = UUID()
        let top = UUID()
        let state = IOSLayoutMode.transition(
            from: .compact,
            to: .split,
            selectedID: nil,
            path: [first, top])
        #expect(state.selectedID == top)
        #expect(state.path.isEmpty)
    }

    @Test func unfoldWithEmptyStackPreservesCurrentSelection() {
        let existing = UUID()
        let kept = IOSLayoutMode.transition(
            from: .compact,
            to: .split,
            selectedID: existing,
            path: [])
        #expect(kept.selectedID == existing)
        #expect(kept.path.isEmpty)

        let empty = IOSLayoutMode.transition(
            from: .compact,
            to: .split,
            selectedID: nil,
            path: [])
        #expect(empty.selectedID == nil)
        #expect(empty.path.isEmpty)
    }

    @Test func foldPushesSelectedClipAndClearsEmptySelection() {
        let selected = UUID()
        let folded = IOSLayoutMode.transition(
            from: .split,
            to: .compact,
            selectedID: selected,
            path: [])
        #expect(folded.selectedID == selected)
        #expect(folded.path == [selected])

        let stale = UUID()
        let empty = IOSLayoutMode.transition(
            from: .split,
            to: .compact,
            selectedID: nil,
            path: [stale])
        #expect(empty.selectedID == nil)
        #expect(empty.path.isEmpty)
    }

    @Test func sameModeTransitionIsNoOp() {
        let id = UUID()
        let compact = IOSLayoutMode.transition(
            from: .compact,
            to: .compact,
            selectedID: nil,
            path: [id])
        #expect(compact.selectedID == nil)
        #expect(compact.path == [id])

        let split = IOSLayoutMode.transition(
            from: .split,
            to: .split,
            selectedID: id,
            path: [])
        #expect(split.selectedID == id)
        #expect(split.path.isEmpty)
    }

    @Test func shouldClearSelectionProtectsInFlightSearchAndDeepLinks() {
        let selected = UUID()
        let other = UUID()

        #expect(
            !IOSLayoutMode.shouldClearSelection(
                selectedID: nil, visibleIDs: [], deepLinkedIDs: [], isSearching: false))
        #expect(
            !IOSLayoutMode.shouldClearSelection(
                selectedID: selected, visibleIDs: [selected], deepLinkedIDs: [], isSearching: false)
        )
        #expect(
            !IOSLayoutMode.shouldClearSelection(
                selectedID: selected, visibleIDs: [], deepLinkedIDs: [], isSearching: true))
        #expect(
            !IOSLayoutMode.shouldClearSelection(
                selectedID: selected, visibleIDs: [other], deepLinkedIDs: [selected],
                isSearching: false))
        #expect(
            IOSLayoutMode.shouldClearSelection(
                selectedID: selected, visibleIDs: [other], deepLinkedIDs: [], isSearching: false))
        #expect(
            IOSLayoutMode.shouldClearSelection(
                selectedID: selected, visibleIDs: [], deepLinkedIDs: [], isSearching: false))
    }

    @Test func removingDeletedDropsGhostClipAndClearsNavigationState() {
        let deleted = UUID()
        let other = UUID()

        let cleared = IOSLayoutMode.removingDeleted(
            deleted,
            selectedID: deleted,
            path: [other, deleted],
            deepLinked: [deleted: "secret-snapshot", other: "older-clip"])
        #expect(cleared.selectedID == nil)
        #expect(cleared.path == [other])
        #expect(cleared.deepLinked == [other: "older-clip"])

        #expect(
            !IOSLayoutMode.shouldClearSelection(
                selectedID: cleared.selectedID,
                visibleIDs: [],
                deepLinkedIDs: Set(cleared.deepLinked.keys),
                isSearching: false))
    }

    @Test func removingUnrelatedClipPreservesDeepLinkedSelection() {
        let selected = UUID()
        let deleted = UUID()

        let preserved = IOSLayoutMode.removingDeleted(
            deleted,
            selectedID: selected,
            path: [selected],
            deepLinked: [selected: "older-clip", deleted: "deleted-clip"])
        #expect(preserved.selectedID == selected)
        #expect(preserved.path == [selected])
        #expect(preserved.deepLinked == [selected: "older-clip"])

        #expect(
            !IOSLayoutMode.shouldClearSelection(
                selectedID: preserved.selectedID,
                visibleIDs: [],
                deepLinkedIDs: Set(preserved.deepLinked.keys),
                isSearching: false))
    }
}
