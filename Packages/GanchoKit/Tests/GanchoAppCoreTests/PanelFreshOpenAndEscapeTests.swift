import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

@MainActor
@Suite("Panel fresh-open reset and progressive Escape")
struct PanelFreshOpenAndEscapeTests {
    @Test func freshOpenResetPolicyRespectsThresholdAndCompletedAction() {
        let hiddenAt = ContinuousClock.now
        let interval = PanelFreshOpen.resetInterval
        var policy = PanelFreshOpen()
        var resets: [Bool] = []
        resets.append(policy.consumeReset(at: hiddenAt))
        policy.noteHidden(at: hiddenAt)
        resets.append(policy.consumeReset(at: hiddenAt.advanced(by: interval - .milliseconds(1))))
        policy.noteHidden(at: hiddenAt)
        resets.append(policy.consumeReset(at: hiddenAt.advanced(by: interval)))
        // Only an action that dismisses the open panel counts; each show consumes one.
        policy.noteCompletedAction(panelVisible: false, dismissesPanel: true)
        resets.append(policy.consumeReset(at: hiddenAt))
        policy.noteCompletedAction(panelVisible: true, dismissesPanel: false)
        resets.append(policy.consumeReset(at: hiddenAt))
        policy.noteCompletedAction(panelVisible: true, dismissesPanel: true)
        resets.append(policy.consumeReset(at: hiddenAt))
        resets.append(policy.consumeReset(at: hiddenAt))
        #expect(resets == [false, false, true, false, false, true, false])
    }

    @Test func showKeepingAnInlineEditStillConsumesTheReset() {
        let hiddenAt = ContinuousClock.now
        let later = hiddenAt.advanced(by: PanelFreshOpen.resetInterval)
        var policy = PanelFreshOpen()
        policy.noteCompletedAction(panelVisible: true, dismissesPanel: true)
        policy.noteHidden(at: hiddenAt)
        let keptEdit = policy.consumeReset(at: later, preservingEdit: true)
        let nextShow = policy.consumeReset(at: later)
        #expect(!keptEdit)
        #expect(!nextShow)
    }

    @Test func resetForFreshOpenClearsFiltersAndFollowsNewestUnpinnedClip() async {
        let source = PanelSearchFakeSource()
        let pinned = ClipItem(preview: "Pinned clip", isPinned: true)
        let newest = ClipItem(preview: "Newest unpinned")
        let older = ClipItem(
            createdAt: newest.createdAt.addingTimeInterval(-60), preview: "Older unpinned")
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
    @Test func typingAQueryAfterOpenSelectsTheTopMatchEvenWhenPinned() async {
        let source = PanelSearchFakeSource()
        let pinned = ClipItem(preview: "Pinned clip", isPinned: true)
        let newest = ClipItem(preview: "Newest clip")
        source.recent = [pinned, newest]
        source.searchResults = [pinned, newest]
        let model = PanelSearchModel(source: source)
        await model.refresh()
        model.followNewestClip()
        #expect(model.selectedItem?.id == newest.id)

        model.query = "clip"
        await model.refresh()
        #expect(model.selectedItem?.id == pinned.id)
    }
}
