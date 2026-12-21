import Foundation
import GanchoKit
import Observation

/// Owns the panel cursor and visible batch selection.
///
/// `PanelSelection` remains the pure reducer. This observable collaborator maps
/// its identifier-only state onto the current rows so search never has to own
/// selection mutation or expose reducer storage to SwiftUI.
@MainActor @Observable final class PanelSelectionModel {
    private var state = PanelSelectionState()
    private var cursorID: UUID?
    /// Set when the panel opens: refreshes keep the newest clip selected
    /// until the user moves, instead of following a clip that slid down.
    private var newestFollow: NewestFollow?

    private enum NewestFollow { case anyRow, skippingPinned }
    /// All clips in last-use order: follow the newest capture, not the top row.
    var followsNewestCapture = false

    var snapshot: PanelSelectionState { state }
    var selectedIndex: Int { state.cursorIndex }
    var isFollowingNewest: Bool { newestFollow != nil }

    func selectedItem(in rows: [ClipItem]) -> ClipItem? {
        rows.indices.contains(state.cursorIndex) ? rows[state.cursorIndex] : nil
    }

    func selectedItems(in rows: [ClipItem]) -> [ClipItem] {
        rows.filter { state.selectedIDs.contains($0.id) }
    }

    func selectionCount(in rows: [ClipItem]) -> Int {
        rows.lazy.filter { self.state.selectedIDs.contains($0.id) }.count
    }

    func isSelected(_ id: UUID) -> Bool {
        state.selectedIDs.contains(id)
    }

    func select(_ index: Int, toggling: Bool, in rows: [ClipItem]) {
        newestFollow = nil
        apply(toggling ? .toggle(index: index) : .replace(index: index), in: rows)
    }

    func followNewest(skippingPinned: Bool, in rows: [ClipItem]) {
        newestFollow = skippingPinned ? .skippingPinned : .anyRow
        reconcile(in: rows)
    }

    /// Inline edits and scrolling keep the current clip from here on.
    func endNewestFollow() {
        newestFollow = nil
    }

    func move(by delta: Int, extending: Bool, in rows: [ClipItem]) {
        newestFollow = nil
        if state.cursorIndex < 0 {
            apply(.replace(index: delta < 0 ? rows.count - 1 : 0), in: rows)
            return
        }
        apply(.move(delta: delta, extending: extending), in: rows)
    }

    func preserveEmptySelection() {
        state = PanelSelectionState(cursorIndex: -1)
        cursorID = nil
    }

    func resumeAutomaticSelection() {
        if state.cursorIndex < 0 { state = PanelSelectionState() }
    }

    func reconcile(in rows: [ClipItem]) {
        guard state.cursorIndex >= 0 else { return }
        if let newestFollow {
            let newest =
                newestFollow == .skippingPinned
                ? (followsNewestCapture
                    ? Self.newestUnpinnedIndex(in: rows)
                    : rows.firstIndex(where: { !$0.isPinned })) ?? 0 : 0
            cursorID = nil
            apply(.replace(index: newest), in: rows)
            return
        }
        apply(.reconcile, in: rows)
    }

    /// The newest capture rather than the top row: last-use ordering puts the
    /// clip just pasted first, and Return on open should not paste it again.
    private static func newestUnpinnedIndex(in rows: [ClipItem]) -> Int? {
        var newest: Int?
        for (index, row) in rows.enumerated() where !row.isPinned {
            if let current = newest, rows[current].createdAt >= row.createdAt { continue }
            newest = index
        }
        return newest
    }

    func clear(in rows: [ClipItem]) {
        newestFollow = nil
        reconcile(in: rows)
        apply(.replace(index: state.cursorIndex), in: rows)
    }

    private func apply(_ action: PanelSelectionAction, in rows: [ClipItem]) {
        if let cursorID, let index = rows.firstIndex(where: { $0.id == cursorID }) {
            state.cursorIndex = index
        }
        state = PanelSelection.reduce(action, state: state, rowIDs: rows.map(\.id))
        cursorID = rows.indices.contains(state.cursorIndex) ? rows[state.cursorIndex].id : nil
    }
}
