import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

extension PanelSearchModelTests {
    @Test func initialResultsPopulateVisibleGroupsImmediatelyUntilRefreshConfirms() async {
        let source = PanelSearchFakeSource()
        let first = ClipItem(preview: "first")
        let second = ClipItem(preview: "second")
        let pendingDeletion = ClipItem(preview: "pending")
        source.pending.insert(pendingDeletion.id)

        let model = PanelSearchModel(
            source: source, initialResults: [first, second, pendingDeletion, first])
        #expect(model.filtered.map(\.id) == [first.id, second.id])
        #expect(model.groups.flatMap(\.rows).map(\.id) == [first.id, second.id])
        #expect(model.visibleIndex(of: second.id) == 1)
        #expect(!model.hasCurrentResults)

        let fresh = ClipItem(preview: "fresh")
        source.recent = [fresh, first, second]
        await model.refresh()
        #expect(model.hasCurrentResults)
        #expect(model.filtered.map(\.id) == [fresh.id, first.id, second.id])
        #expect(model.selectedIndex == 0)
    }
}
