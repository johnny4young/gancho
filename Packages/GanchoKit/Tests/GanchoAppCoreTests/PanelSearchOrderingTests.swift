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
        source.recent = [pinned, freshToday, promotedOld, untouchedOld]
        source.activity = [pinned, promotedOld, freshToday, untouchedOld]

        let model = PanelSearchModel(source: source, ordersByLastUsed: true)
        await model.refresh()
        let initialIDs = model.groups.map(\.id)
        #expect(Set(initialIDs).count == initialIDs.count, "section IDs must stay unique")
        #expect(initialIDs.first == .pinned)
        #expect(model.groups[1].section == .date(.today))
        #expect(model.groups[1].rows.map(\.id) == [promotedOld.id, freshToday.id])
        #expect(model.groups.last?.rows.map(\.id) == [untouchedOld.id])

        // Switching off regroups the capture-ordered rows by createdAt.
        model.ordersByLastUsed = false
        await model.refresh()
        let captureIDs = model.groups.map(\.id)
        #expect(Set(captureIDs).count == captureIDs.count)
        #expect(model.groups[1].section == .date(.today))
        #expect(model.groups[1].rows.map(\.id) == [freshToday.id])
        #expect(model.groups.last?.rows.map(\.id) == [promotedOld.id, untouchedOld.id])
    }

    @Test("Rows keep the grouping of the ordering they were loaded with until the refresh")
    func toggleBeforeRefreshKeepsGroupingOfShownRows() async {
        let now = Date()
        let calendar = Calendar.current
        let earlierToday = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: earlierToday) ?? now
        let threeDaysAgo = calendar.date(byAdding: .day, value: -3, to: earlierToday) ?? now

        let freshToday = ClipItem(createdAt: earlierToday, preview: "Fresh today clip")
        let fromYesterday = ClipItem(createdAt: yesterday, preview: "Yesterday clip")
        let promotedOld = ClipItem(
            createdAt: threeDaysAgo, lastUsedAt: now, preview: "Reused old clip")

        let source = PanelSearchFakeSource()
        source.recent = [freshToday, fromYesterday, promotedOld]
        source.activity = [promotedOld, freshToday, fromYesterday]

        let model = PanelSearchModel(source: source)
        await model.refresh()
        model.ordersByLastUsed = true
        model.rebuildGroups()
        let ids = model.groups.map(\.id)
        #expect(Set(ids).count == ids.count, "capture-ordered rows must not regroup by last use")
        #expect(!model.rowsOrderedByLastUsed)

        await model.refresh()
        #expect(model.rowsOrderedByLastUsed)
        #expect(model.results.map(\.id) == [promotedOld.id, freshToday.id, fromYesterday.id])
    }

    @Test("Toggling ordersByLastUsed drops the stale page and keeps newest-follow on All")
    func togglingOrdersByLastUsedDropsStalePageAndKeepsNewestFollow() async {
        let now = Date()
        let pinned = ClipItem(
            createdAt: now.addingTimeInterval(-300), preview: "Pin", isPinned: true)
        let first = ClipItem(
            createdAt: now.addingTimeInterval(-60), lastUsedAt: now, preview: "One")
        let second = ClipItem(createdAt: now, preview: "Two")
        // A full first page, so a stale loadMore would really fetch the next one.
        let older = (0..<ClipListCore.pageSize).map {
            ClipItem(createdAt: now.addingTimeInterval(-3_600 - Double($0)), preview: "Old \($0)")
        }

        let source = PanelSearchFakeSource()
        source.recent = [pinned, second, first] + older
        source.activity = [pinned, first, second] + older

        let model = PanelSearchModel(source: source, ordersByLastUsed: false)
        await model.refresh()
        #expect(model.results.prefix(3).map(\.id) == [pinned.id, second.id, first.id])

        model.followNewestClip()
        model.ordersByLastUsed = true
        await model.loadMore()
        #expect(
            model.results.count == ClipListCore.pageSize,
            "loadMore must not append a page fetched under the other ordering")

        await model.refresh()
        #expect(model.results.prefix(3).map(\.id) == [pinned.id, first.id, second.id])
        #expect(
            model.selectedItem?.id == first.id,
            "fresh-open newest follow must still skip pinned rows when ordering by last used")
        await model.loadMore()
        #expect(
            model.results.count == ClipListCore.pageSize + 3, "the next page reads activity order")
    }
}
