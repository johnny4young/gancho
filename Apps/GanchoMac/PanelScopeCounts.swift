import Foundation
import GanchoAppCore
import GanchoKit

/// Clip totals behind the panel's rail: every visible clip, each board's
/// visible members and each kind's clips, counted like the panel's own list.
struct PanelScopeCounts: Equatable {
    var total: Int?
    var boards: [UUID: Int] = [:]
    /// Nil until the store answers.
    var kinds: [ClipContentKind: Int]?
    var kindsByBoard: [UUID: [ClipContentKind: Int]] = [:]

    /// Each kind's clips in the scope the list shows: one board, or all clips.
    func kinds(in boardID: UUID?) -> [ClipContentKind: Int]? {
        guard let boardID, kinds != nil else { return kinds }
        return kindsByBoard[boardID] ?? [:]
    }
}

/// Recounts when the boards change, a clip arrives or goes, the store reports
/// a change (a committed delete, board membership), a delete is pending or
/// undone, or the panel opens.
struct PanelScopeCountsKey: Equatable {
    let boardIDs: [UUID]
    let newest: UUID?
    let recentCount: Int
    let storeRevision: Int
    let pendingDeletions: Set<UUID>
    let opened: Int
}

/// What the list is narrowed to, apart from the typed query.
struct PanelListScope: Equatable {
    let boardID: UUID?
    let kind: ClipKindFilter
    let sourceApp: String?
    let mode: PanelSearchMode

    @MainActor
    init(_ search: PanelSearchModel) {
        boardID = search.selectedBoardID
        kind = search.kindFilter
        sourceApp = search.selectedSourceAppBundleID
        mode = search.searchMode
    }
}
