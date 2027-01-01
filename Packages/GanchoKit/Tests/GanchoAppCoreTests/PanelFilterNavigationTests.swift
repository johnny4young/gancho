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

    @Test func moveHighlightClampsAtEnds() {
        #expect(PanelFilterNavigation.moveHighlight(0, by: -1, count: 5) == 0)
        #expect(PanelFilterNavigation.moveHighlight(4, by: 1, count: 5) == 4)
        #expect(PanelFilterNavigation.moveHighlight(1, by: 2, count: 5) == 3)
        #expect(PanelFilterNavigation.moveHighlight(0, by: 1, count: 0) == 0)
    }

    @Test func stepModeMovesAndClampsWithOptionalMeaning() {
        #expect(PanelFilterNavigation.stepMode(.fuzzy, by: -1, showsMeaning: false) == .fuzzy)
        #expect(PanelFilterNavigation.stepMode(.fuzzy, by: 1, showsMeaning: false) == .exact)
        #expect(PanelFilterNavigation.stepMode(.regex, by: 1, showsMeaning: false) == .regex)
        #expect(PanelFilterNavigation.stepMode(.regex, by: 1, showsMeaning: true) == .meaning)
        #expect(PanelFilterNavigation.stepMode(.meaning, by: 1, showsMeaning: true) == .meaning)
        #expect(PanelFilterNavigation.stepMode(.meaning, by: -1, showsMeaning: true) == .regex)
        #expect(PanelFilterNavigation.stepMode(.meaning, by: 1, showsMeaning: false) == .fuzzy)
    }
}
