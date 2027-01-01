import Testing

@testable import GanchoAppCore

@Suite("Panel filter popover navigation")
struct PanelFilterNavigationTests {
    @Test func entriesFollowRenderedOrderAndRespectOptionalSections() {
        let minimal = PanelFilterNavigation.entries(
            sourceAppBundleIDs: [], canSaveFilter: false, canClearFilters: false)
        #expect(minimal.first == .mode)
        #expect(minimal.count == 1 + ClipKindFilter.allCases.count)
        #expect(!minimal.contains(.sourceApp(nil)))
        #expect(!minimal.contains(.saveFilter))
        #expect(!minimal.contains(.clearFilters))

        let full = PanelFilterNavigation.entries(
            sourceAppBundleIDs: ["com.apple.Safari", "com.apple.dt.Xcode"],
            canSaveFilter: true, canClearFilters: true)
        #expect(full.contains(.sourceApp(nil)))
        #expect(full.contains(.sourceApp("com.apple.Safari")))
        #expect(full.suffix(2) == [.saveFilter, .clearFilters])
    }

    @Test func steppingTheModeStopsAtEitherEnd() {
        #expect(PanelSearchMode.fuzzy.stepped(by: -1, includingMeaning: false) == .fuzzy)
        #expect(PanelSearchMode.fuzzy.stepped(by: 1, includingMeaning: false) == .exact)
        #expect(PanelSearchMode.regex.stepped(by: 1, includingMeaning: false) == .regex)
        #expect(PanelSearchMode.regex.stepped(by: 1, includingMeaning: true) == .meaning)
        #expect(PanelSearchMode.meaning.stepped(by: 1, includingMeaning: true) == .meaning)
        #expect(PanelSearchMode.meaning.stepped(by: 1, includingMeaning: false) == .fuzzy)
    }
}
