import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

@MainActor
@Suite("Panel search ordering")
struct PanelSearchOrderingTests {
    @Test("ordersByLastUsed groups promoted old clips under Today without duplicate sections")
    func ordersByLastUsedGroupsContiguously() async {
        let now = Date()
        let calendar = Calendar.current
        let earlierToday = calendar.startOfDay(for: now)
        let twoDaysAgo = calendar.date(byAdding: .day, value: -2, to: earlierToday) ?? now
        let threeDaysAgo = calendar.date(byAdding: .day, value: -3, to: earlierToday) ?? now

        let pinned = ClipItem(createdAt: threeDaysAgo, preview: "Pinned", isPinned: true)
        let promotedOld = ClipItem(
            createdAt: twoDaysAgo, lastUsedAt: now, preview: "Reused old clip")
        let freshToday = ClipItem(createdAt: earlierToday, preview: "Fresh today clip")
        let untouchedOld = ClipItem(createdAt: threeDaysAgo, preview: "Older clip")

        let source = PanelSearchFakeSource()
        source.recent = [pinned, promotedOld, freshToday, untouchedOld]

        let model = PanelSearchModel(
            source: source, initialResults: source.recent, ordersByLastUsed: true)
        let initialIDs = model.groups.map(\.id)
        #expect(Set(initialIDs).count == initialIDs.count, "section IDs must stay unique")
        #expect(initialIDs.first == .pinned)
        #expect(model.groups[1].section == .date(.today))
        #expect(model.groups[1].rows.map(\.id) == [promotedOld.id, freshToday.id])
        #expect(model.groups.last?.rows.map(\.id) == [untouchedOld.id])

        // Switching off mid-session invalidates pagination and regroups by createdAt.
        source.recent = [pinned, freshToday, promotedOld, untouchedOld]
        model.ordersByLastUsed = false
        await model.refresh()
        let captureIDs = model.groups.map(\.id)
        #expect(Set(captureIDs).count == captureIDs.count)
        #expect(model.groups[1].section == .date(.today))
        #expect(model.groups[1].rows.map(\.id) == [freshToday.id])
        #expect(model.groups.last?.rows.map(\.id) == [promotedOld.id, untouchedOld.id])
    }

    @Test("Toggling ordersByLastUsed invalidates in-flight paging and keeps newest-follow on All")
    func togglingOrdersByLastUsedInvalidatesPagingAndKeepsNewestFollow() async {
        let now = Date()
        let pinned = ClipItem(
            createdAt: now.addingTimeInterval(-300), preview: "Pin", isPinned: true)
        let first = ClipItem(
            createdAt: now.addingTimeInterval(-60), lastUsedAt: now, preview: "One")
        let second = ClipItem(createdAt: now, preview: "Two")

        let source = PanelSearchFakeSource()
        source.recent = [pinned, second, first]

        let model = PanelSearchModel(source: source, ordersByLastUsed: false)
        await model.refresh()
        #expect(model.results.map(\.id) == [pinned.id, second.id, first.id])

        model.followNewestClip()
        source.recent = [pinned, first, second]
        model.ordersByLastUsed = true
        await model.loadMore()
        #expect(
            model.results.map(\.id) == [pinned.id, second.id, first.id],
            "loadMore must ignore a stale context before refresh")

        await model.refresh()
        #expect(model.results.map(\.id) == [pinned.id, first.id, second.id])
        #expect(
            model.selectedItem?.id == first.id,
            "fresh-open newest follow must still skip pinned rows when ordering by last used")
    }
}
