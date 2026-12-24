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
        // Years back, so both old clips share `.older` whatever today's date is.
        let older = calendar.date(byAdding: .year, value: -5, to: earlierToday) ?? now
        let oldest = calendar.date(byAdding: .day, value: -1, to: older) ?? now

        let pinned = ClipItem(createdAt: oldest, preview: "Pinned", isPinned: true)
        let promotedOld = ClipItem(createdAt: older, lastPastedAt: now, preview: "Reused old clip")
        let freshToday = ClipItem(createdAt: earlierToday, preview: "Fresh today clip")
        let untouchedOld = ClipItem(createdAt: oldest, preview: "Older clip")
        // Dragged out today but never pasted: it keeps its capture bucket.
        let draggedOld = ClipItem(createdAt: older, lastUsedAt: now, preview: "Dragged old clip")

        let source = PanelSearchFakeSource()
        source.recent = [pinned, freshToday, promotedOld, draggedOld, untouchedOld]
        source.activity = [pinned, promotedOld, freshToday, draggedOld, untouchedOld]

        let model = PanelSearchModel(source: source, ordersByLastUsed: true)
        await model.refresh()
        let initialIDs = model.groups.map(\.id)
        #expect(Set(initialIDs).count == initialIDs.count, "section IDs must stay unique")
        #expect(initialIDs.first == .pinned)
        #expect(model.groups[1].section == .date(.today))
        #expect(model.groups[1].rows.map(\.id) == [promotedOld.id, freshToday.id])
        #expect(model.groups.last?.rows.map(\.id) == [draggedOld.id, untouchedOld.id])

        // Switching off regroups the capture-ordered rows by createdAt.
        model.ordersByLastUsed = false
        await model.refresh()
        let captureIDs = model.groups.map(\.id)
        #expect(Set(captureIDs).count == captureIDs.count)
        #expect(model.groups[1].section == .date(.today))
        #expect(model.groups[1].rows.map(\.id) == [freshToday.id])
        #expect(
            model.groups.last?.rows.map(\.id) == [promotedOld.id, draggedOld.id, untouchedOld.id])
    }

    @Test("Rows keep the grouping of the ordering they were loaded with until the refresh")
    func toggleBeforeRefreshKeepsGroupingOfShownRows() async {
        let now = Date()
        let calendar = Calendar.current
        let earlierToday = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: earlierToday) ?? now
        let yearsAgo = calendar.date(byAdding: .year, value: -5, to: earlierToday) ?? now

        let freshToday = ClipItem(createdAt: earlierToday, preview: "Fresh today clip")
        let fromYesterday = ClipItem(createdAt: yesterday, preview: "Yesterday clip")
        let promotedOld = ClipItem(
            createdAt: yearsAgo, lastPastedAt: now, preview: "Reused old clip")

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

    @Test("Toggling ordersByLastUsed drops the stale page and follows the newest capture")
    func togglingOrdersByLastUsedDropsStalePageAndFollowsNewestCapture() async {
        let now = Date()
        let pinned = ClipItem(
            createdAt: now.addingTimeInterval(-300), preview: "Pin", isPinned: true)
        let first = ClipItem(
            createdAt: now.addingTimeInterval(-60), lastPastedAt: now, preview: "One")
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
            model.selectedItem?.id == second.id,
            "fresh-open newest follow selects the newest capture, not the clip just used")
        await model.loadMore()
        #expect(
            model.results.count == ClipListCore.pageSize + 3, "the next page reads activity order")
    }

    @Test("A board or filter still follows its top unpinned row under last-use ordering")
    func boardAndFilterFollowTopUnpinnedRow() async {
        let now = Date()
        let top = ClipItem(createdAt: now.addingTimeInterval(-3_600), preview: "Top")
        let newerBelow = ClipItem(createdAt: now, preview: "Newer below")
        let source = PanelSearchFakeSource()
        source.board = [top, newerBelow]
        source.searchResults = [top, newerBelow]

        let model = PanelSearchModel(source: source, ordersByLastUsed: true)
        model.selectedBoardID = UUID()
        await model.refresh()
        model.followNewestClip()
        await model.refresh()
        #expect(model.selectedItem?.id == top.id, "a board keeps its own order")

        model.selectedBoardID = nil
        model.selectedSourceAppBundleID = "com.apple.Safari"
        await model.refresh()
        model.followNewestClip()
        await model.refresh()
        #expect(model.selectedItem?.id == top.id, "a filter keeps its own order")
    }

    @Test("The in-memory fallback groups by the last-use order its rows arrive in")
    func fallbackGroupsByItsOwnOrder() async {
        let now = Date()
        let today = Calendar.current.startOfDay(for: now)
        let older = Calendar.current.date(byAdding: .year, value: -5, to: today) ?? now
        // A recopy that kept its old capture time: `items()` lists it first.
        let recopied = ClipItem(createdAt: older, lastUsedAt: now, preview: "Recopied")
        let fresh = ClipItem(createdAt: today, preview: "Fresh")
        let untouched = ClipItem(
            createdAt: older.addingTimeInterval(-60), preview: "Untouched")
        let source = PanelSearchFakeSource()
        source.isDurable = false
        source.recent = [recopied, fresh, untouched]

        let model = PanelSearchModel(source: source, ordersByLastUsed: true)
        await model.refresh()
        let ids = model.groups.map(\.id)
        #expect(Set(ids).count == ids.count, "section IDs must stay unique: \(ids)")
        #expect(model.groups.first?.rows.map(\.id) == [recopied.id, fresh.id])
        #expect(model.orderDate(of: recopied) == now)
    }

    @Test(
        "Seeded rows in last-use order keep unique sections until the first load",
        arguments: [true, false])
    func seededRowsGroupByTheirOwnOrder(ordersByLastUsed: Bool) async {
        let now = Date()
        let today = Calendar.current.startOfDay(for: now)
        let older = Calendar.current.date(byAdding: .year, value: -5, to: today) ?? now
        // Dragged out just now: `items()` lists it first, by last use.
        let dragged = ClipItem(createdAt: older, lastUsedAt: now, preview: "Dragged")
        let fresh = ClipItem(createdAt: today, preview: "Fresh")
        let untouched = ClipItem(createdAt: older.addingTimeInterval(-60), preview: "Untouched")
        let seed = [dragged, fresh, untouched]
        let source = PanelSearchFakeSource()
        source.recent = [fresh, dragged, untouched]

        let model = PanelSearchModel(
            source: source, initialResults: seed, ordersByLastUsed: ordersByLastUsed)
        let seededIDs = model.groups.map(\.id)
        #expect(Set(seededIDs).count == seededIDs.count, "duplicate sections: \(seededIDs)")
        #expect(model.orderDate(of: dragged) == now)

        await model.refresh()
        let loadedIDs = model.groups.map(\.id)
        #expect(Set(loadedIDs).count == loadedIDs.count, "duplicate sections: \(loadedIDs)")
        #expect(model.orderDate(of: dragged) == older)
    }

    @Test("A recopy after a paste groups and ages by the newer capture")
    func recopyAfterPasteUsesCaptureTime() {
        let now = Date()
        let pasted = ClipItem(createdAt: now.addingTimeInterval(-60), lastPastedAt: now)
        let recopied = ClipItem(createdAt: now, lastPastedAt: now.addingTimeInterval(-86_400))
        #expect(pasted.lastPastedOrCapturedAt == now)
        #expect(recopied.lastPastedOrCapturedAt == now)
        #expect(ClipItem(createdAt: now).lastPastedOrCapturedAt == now)
    }

    @Test("Dragged rows below the newest capture don't keep the follow walk loading")
    func draggedRowsDoNotExtendNewestCaptureWalk() async {
        let now = Date()
        let yearsAgo = now.addingTimeInterval(-5 * 365 * 86_400)
        let half = ClipListCore.pageSize / 2
        let pasted = (0..<half).map {
            ClipItem(
                createdAt: yearsAgo, lastPastedAt: now.addingTimeInterval(-Double($0)),
                preview: "Pasted \($0)")
        }
        let newestCapture = ClipItem(createdAt: now.addingTimeInterval(-3_600), preview: "Copied")
        // Dragged out just now, never pasted: they sit by capture time.
        let dragged = (0..<ClipListCore.pageSize).map {
            ClipItem(
                createdAt: yearsAgo.addingTimeInterval(-Double($0)), lastUsedAt: now,
                preview: "Dragged \($0)")
        }
        let source = PanelSearchFakeSource()
        source.recent = [newestCapture] + pasted + dragged
        source.activity = pasted + [newestCapture] + dragged

        let model = PanelSearchModel(source: source, ordersByLastUsed: true)
        model.followNewestClip()
        await model.refresh()
        #expect(model.selectedItem?.id == newestCapture.id)
        #expect(model.results.count == ClipListCore.pageSize)
    }

    @Test("Opening follows the newest capture even when it sits past the first page")
    func followsNewestCapturePastFirstPage() async {
        let now = Date()
        let yearsAgo = now.addingTimeInterval(-5 * 365 * 86_400)
        // More clips used since the last copy than one page holds.
        let used = (0..<(ClipListCore.pageSize + 20)).map {
            ClipItem(
                createdAt: yearsAgo.addingTimeInterval(Double($0)),
                lastPastedAt: now.addingTimeInterval(-Double($0)), preview: "Used \($0)")
        }
        let newestCapture = ClipItem(createdAt: now.addingTimeInterval(-3_600), preview: "Copied")
        let source = PanelSearchFakeSource()
        source.recent = [newestCapture] + used
        source.activity = used + [newestCapture]

        let model = PanelSearchModel(source: source, ordersByLastUsed: true)
        model.followNewestClip()
        await model.refresh()
        #expect(model.selectedItem?.id == newestCapture.id)
        #expect(model.results.count == used.count + 1)
    }
}
