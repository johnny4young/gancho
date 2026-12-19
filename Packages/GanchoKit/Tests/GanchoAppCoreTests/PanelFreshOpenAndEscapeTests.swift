import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

@MainActor
@Suite("Panel fresh-open reset and progressive Escape")
struct PanelFreshOpenAndEscapeTests {
    @Test func freshOpenResetPolicyRespectsThresholdAndCompletedAction() {
        let threshold = PanelSearchModel.freshOpenResetInterval
        let hiddenAt = ContinuousClock.now
        #expect(
            !PanelSearchModel.shouldResetForFreshOpen(
                hiddenAt: nil, reopenedAt: hiddenAt, completedAction: false))
        #expect(
            !PanelSearchModel.shouldResetForFreshOpen(
                hiddenAt: hiddenAt,
                reopenedAt: hiddenAt.advanced(by: threshold - .milliseconds(1)),
                completedAction: false))
        #expect(
            PanelSearchModel.shouldResetForFreshOpen(
                hiddenAt: hiddenAt,
                reopenedAt: hiddenAt.advanced(by: threshold),
                completedAction: false))
        #expect(
            PanelSearchModel.shouldResetForFreshOpen(
                hiddenAt: hiddenAt,
                reopenedAt: hiddenAt.advanced(by: .seconds(1)),
                completedAction: true))
    }

    @Test func resetForFreshOpenClearsFiltersAndFollowsNewestUnpinnedClip() async {
        let source = PanelSearchFakeSource()
        let pinned = ClipItem(preview: "Pinned clip", isPinned: true)
        let newest = ClipItem(preview: "Newest unpinned")
        let older = ClipItem(preview: "Older unpinned")
        source.recent = [pinned, newest, older]
        source.board = [older]

        let model = PanelSearchModel(source: source)
        let boardID = UUID()
        model.selectedBoardID = boardID
        await model.refresh()
        #expect(model.filtered.map(\.id) == [older.id])

        model.query = "needle"
        model.kindFilter = .links
        model.selectedSourceAppBundleID = "com.apple.Safari"
        model.pinnedOnly = true
        model.deviceName = "Mac"
        model.createdBefore = Date()
        model.searchMode = .regex

        #expect(model.resetForFreshOpen())
        #expect(model.query.isEmpty)
        #expect(!model.hasActiveFilter)
        #expect(model.searchMode == .fuzzy)
        #expect(!model.isShowingContext)
        #expect(!model.resetForFreshOpen(), "a clean model reports no further change")

        model.followNewestClip()
        await model.refresh()
        #expect(model.filtered.map(\.id) == [pinned.id, newest.id, older.id])
        #expect(model.selectedItem?.id == newest.id)
    }

    @Test func progressiveEscapeClearsOneLayerAtATime() async {
        let source = PanelSearchFakeSource()
        let clip = ClipItem(preview: "Clip A")
        source.recent = [clip]
        let model = PanelSearchModel(source: source)
        await model.refresh()
        await model.enterContext()
        #expect(model.isShowingContext)

        #expect(
            model.nextEscapeAction(showShortcuts: true, stackIsShown: true) == .dismissShortcuts)
        #expect(model.nextEscapeAction(showShortcuts: false, stackIsShown: true) == .closeStack)
        #expect(model.nextEscapeAction(showShortcuts: false, stackIsShown: false) == .exitContext)
        model.exitContext()

        model.searchMode = .exact
        model.deviceName = "Mac"
        model.createdBefore = Date()
        model.query = "clip"
        model.selectedBoardID = UUID()
        model.kindFilter = .links

        #expect(
            model.nextEscapeAction(showShortcuts: false, stackIsShown: false)
                == .clearInlineModeOrTokens)
        model.clearInlineModeOrTokens()
        #expect(model.searchMode == .fuzzy)
        #expect(model.deviceName == nil)
        #expect(model.createdBefore == nil)
        #expect(model.query == "clip")
        #expect(model.selectedBoardID != nil)

        #expect(model.nextEscapeAction(showShortcuts: false, stackIsShown: false) == .clearQuery)
        model.query = ""
        #expect(model.selectedBoardID != nil)
        #expect(model.kindFilter == .links)

        #expect(
            model.nextEscapeAction(showShortcuts: false, stackIsShown: false) == .clearFilters)
        model.clearFilters()
        #expect(!model.hasActiveFilter)

        #expect(model.nextEscapeAction(showShortcuts: false, stackIsShown: false) == .hidePanel)
    }
}
