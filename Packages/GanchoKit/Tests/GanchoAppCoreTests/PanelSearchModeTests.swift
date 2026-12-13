import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

@Suite("Panel search model — mode without text")
@MainActor
struct PanelSearchModeTests {
    @Test(
        "Picking Exact or Regex before typing keeps the recent clips on screen",
        arguments: [ClipSearchQuery.Mode.exact, .regex])
    func modeWithoutTextKeepsRecents(mode: ClipSearchQuery.Mode) async {
        let source = PanelSearchFakeSource()
        source.recent = [ClipItem(preview: "one"), ClipItem(preview: "two")]
        let model = PanelSearchModel(source: source)

        model.mode = mode
        model.query = "  "
        await model.refresh()

        #expect(model.results.map(\.preview) == ["one", "two"])
        #expect(model.searchFailure == nil)
        #expect(source.lastSearchQuery == nil, "an empty pattern is never sent to the store")
    }

    @Test("A filter with Regex chosen and no text searches without a pattern")
    func filterWithModeButNoTextSearchesPlainly() async {
        let source = PanelSearchFakeSource()
        source.searchResults = [ClipItem(preview: "pinned")]
        let model = PanelSearchModel(source: source)

        model.mode = .regex
        model.pinnedOnly = true
        await model.refresh()

        #expect(source.lastSearchQuery?.mode == .fuzzy)
        #expect(model.results.map(\.preview) == ["pinned"])
    }

    @Test("A whitespace query skips pinned on followNewestClip and skips snippet lookup")
    func blankQuerySkipsPinnedAndSnippetLookup() async {
        let source = PanelSearchFakeSource()
        let pinned = ClipItem(preview: "pinned", isPinned: true)
        let unpinned = ClipItem(preview: "recent")
        source.recent = [pinned, unpinned]
        var snippetLookedUp = false
        source.onSnippet = { snippetLookedUp = true }
        let model = PanelSearchModel(source: source)

        model.query = "   "
        await model.refresh()
        model.followNewestClip()

        #expect(model.selectedItem?.id == unpinned.id)
        #expect(!snippetLookedUp)
    }

    @Test("No-matches caption treats a whitespace-only query as a filter")
    func blankQueryNoMatchesCaptionIsFilter() {
        #expect(PanelNoMatches.caption(query: "   ", scopeName: nil) == .filter)
        #expect(PanelNoMatches.caption(query: "   ", scopeName: "Work") == .filter)
    }
}
