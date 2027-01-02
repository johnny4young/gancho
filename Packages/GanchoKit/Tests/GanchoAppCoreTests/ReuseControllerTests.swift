import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

private actor ReuseStoreSpy: ClipboardStore, ReuseUsageStoring {
    private var storage: [ClipItem] = []
    private var searches: [String] = []
    private var events: [String] = []
    private var deleteCount = 0

    func seed(_ items: [ClipItem]) {
        storage = items
    }

    func eventLog() -> [String] { events }
    func storedIDs() -> [UUID] { storage.map(\.id) }
    func deletionCount() -> Int { deleteCount }
    func lastPastedAt(of id: UUID) -> Date? { storage.first { $0.id == id }?.lastPastedAt }

    @discardableResult
    func insert(_ item: ClipItem, content: ClipContent?) async throws -> ClipItem {
        events.append("insert:\(item.preview)")
        var stored = item
        if content == nil, let current = storage.first(where: { $0.id == item.id }) {
            // Match GRDB's metadata-only move-to-top semantics: a stale view
            // snapshot must not erase the use signal written immediately before.
            stored.uses = current.uses
            stored.lastUsedAt = current.lastUsedAt
        }
        storage.removeAll { $0.id == item.id }
        storage.insert(stored, at: 0)
        return stored
    }

    /// Recently used first, like the store's recency order; untouched rows keep seed order.
    func items(offset: Int, limit: Int) async throws -> [ClipItem] {
        let ordered = storage.enumerated().sorted {
            let lhs = $0.element.lastUsedAt ?? .distantPast
            let rhs = $1.element.lastUsedAt ?? .distantPast
            return lhs == rhs ? $0.offset < $1.offset : lhs > rhs
        }.map(\.element)
        return Array(ordered.dropFirst(offset).prefix(limit))
    }

    func count() async throws -> Int { storage.count }

    func delete(id: UUID, unlessSavedAfter _: Date) async throws -> Bool {
        try await delete(id: id)
        return true
    }

    func delete(id: UUID) async throws {
        deleteCount += 1
        storage.removeAll { $0.id == id }
    }

    func content(for _: UUID) async throws -> ClipContent? { nil }
    func exportJSON() async throws -> Data { Data() }
    func exportCSV() async throws -> Data { Data() }

    func recordUseAndSnippetSuggestion(
        id: UUID, now: Date, requiredUses: Int, isPaste: Bool
    ) async throws -> ClipItem? {
        guard let index = storage.firstIndex(where: { $0.id == id }) else {
            events.append("use:missing")
            return nil
        }
        let preview = storage[index].preview
        events.append("use:\(preview)")
        storage[index].uses += 1
        storage[index].lastUsedAt = now
        if isPaste { storage[index].lastPastedAt = now }
        let updated = storage[index]
        guard updated.uses == requiredUses, !updated.isSensitive else { return nil }
        return updated
    }

    func recordDerivedPaste(id: UUID, now: Date) async throws {
        guard let index = storage.firstIndex(where: { $0.id == id }) else { return }
        events.append("derived:\(storage[index].preview)")
        storage[index].lastPastedAt = now
    }

    func recordSearch(_ query: String, now _: Date) async throws {
        searches.removeAll { $0 == query }
        searches.insert(query, at: 0)
        events.append("search:\(query)")
    }

    func recentSearches(limit: Int) async throws -> [String] {
        Array(searches.prefix(limit))
    }

    private var clearSearchHistoryFails = false

    func failClearSearchHistory() { clearSearchHistoryFails = true }

    func clearSearchHistory() async throws {
        if clearSearchHistoryFails {
            events.append("clear-searches-failed")
            throw ReuseSpyError.failure
        }
        searches.removeAll()
        events.append("clear-searches")
    }
}

private enum ReuseSpyError: Error { case failure }

@MainActor
private final class ReuseRecorder {
    var recentSnapshots: [[UUID]] = []
    var rememberValues: [Bool] = []
    var searchClearFailures = 0
}

@Suite("Reuse controller — recent history and actions", .timeLimit(.minutes(2)))
@MainActor
struct ReuseControllerTests {
    private func clip(_ preview: String) -> ClipItem {
        ClipItem(preview: preview, contentHash: preview)
    }

    private func makeController(
        store: ReuseStoreSpy,
        rememberSearches: Bool = true,
        deletionGrace: Duration = .seconds(6),
        recorder: ReuseRecorder = ReuseRecorder()
    ) -> ReuseController {
        let controller = ReuseController(
            store: store,
            usageStore: store,
            rememberSearches: rememberSearches,
            deletionCoordinator: DeletionCoordinator(grace: deletionGrace),
            onRememberSearchesChanged: { recorder.rememberValues.append($0) })
        controller.setRecentItemsObserver {
            recorder.recentSnapshots.append($0.map(\.id))
        }
        controller.setSearchHistoryClearFailureObserver {
            recorder.searchClearFailures += 1
        }
        return controller
    }

    /// Suspend between checks so the controller's main-actor work gets
    /// scheduled. No wall-clock deadline: a starved test process expires it
    /// before that work runs. The suite's time limit fails a lost update.
    private func waitUntil(_ condition: @MainActor () async -> Bool) async {
        while !(await condition()) {
            do { try await Task.sleep(for: .milliseconds(1)) } catch { return }
        }
    }

    @Test("Refreshing publishes the store's recent metadata page")
    func refreshRecents() async {
        let store = ReuseStoreSpy()
        let recorder = ReuseRecorder()
        let first = clip("first")
        let second = clip("second")
        await store.seed([first, second])
        let controller = makeController(store: store, recorder: recorder)

        await controller.refreshRecents()

        #expect(controller.recentItems.map(\.id) == [first.id, second.id])
        #expect(recorder.recentSnapshots == [[first.id, second.id]])
    }

    @Test("A successful paste records use and search; the use itself moves the clip up")
    func recordPaste() async {
        let store = ReuseStoreSpy()
        let first = clip("first")
        let second = clip("second")
        await store.seed([first, second])
        let controller = makeController(store: store)
        controller.activeSearchQuery = "invoice"

        await controller.recordPaste(
            of: second, pasted: true, now: Date(timeIntervalSince1970: 100))

        // No metadata insert: it bumped updatedAt without queueing an upload and
        // could re-insert a deleted clip as a content-less row.
        #expect(await store.eventLog() == ["use:second", "search:invoice"])
        #expect(controller.activeSearchQuery.isEmpty)
        #expect(controller.recentItems.map(\.id) == [second.id, first.id])
        #expect(await controller.recentSearches() == ["invoice"])
        #expect(await store.lastPastedAt(of: second.id) == Date(timeIntervalSince1970: 100))
    }

    @Test("A snippet insertion is a paste and stamps the paste time")
    func recordSnippetPasteStampsPasteTime() async {
        let store = ReuseStoreSpy()
        let snippet = clip("signature")
        await store.seed([snippet])
        let controller = makeController(store: store)

        await controller.recordSnippetPaste(
            of: snippet, pasted: true, now: Date(timeIntervalSince1970: 300))

        #expect(await store.lastPastedAt(of: snippet.id) == Date(timeIntervalSince1970: 300))
    }

    @Test("A paste action that delivered nothing records use but not a paste time")
    func undeliveredPasteLeavesPasteTime() async {
        let store = ReuseStoreSpy()
        let clipItem = clip("copied")
        let snippet = clip("snippet")
        await store.seed([clipItem, snippet])
        let controller = makeController(store: store)

        await controller.recordPaste(of: clipItem, pasted: false)
        await controller.recordSnippetPaste(of: snippet, pasted: false)

        #expect(await store.eventLog() == ["use:copied", "use:snippet"])
        #expect(await store.lastPastedAt(of: clipItem.id) == nil)
        #expect(await store.lastPastedAt(of: snippet.id) == nil)
    }

    @Test("A derived paste stamps only the paste time and skips a clip awaiting deletion")
    func derivedPasteStampsOnlyPasteTime() async {
        let store = ReuseStoreSpy()
        let source = clip("source")
        let deleting = clip("deleting")
        await store.seed([source, deleting])
        let controller = makeController(store: store)
        controller.activeSearchQuery = "kept"
        // Nothing suspends between these two, so the undo window can't end first.
        controller.delete(deleting) { _ in }
        await controller.recordDerivedPaste(of: deleting.id, now: Date(timeIntervalSince1970: 400))
        await controller.recordDerivedPaste(of: source.id, now: Date(timeIntervalSince1970: 400))

        #expect(await store.eventLog() == ["derived:source"])
        #expect(await store.lastPastedAt(of: source.id) == Date(timeIntervalSince1970: 400))
        #expect(await store.lastPastedAt(of: deleting.id) == nil)
        #expect(
            controller.recentItems.first?.lastPastedAt == Date(timeIntervalSince1970: 400),
            "the open panel reorders from this page")
        #expect(controller.activeSearchQuery == "kept")
    }

    @Test("A successful third use returns one non-sensitive snippet candidate")
    func recordPasteReturnsExactThresholdCandidate() async {
        let store = ReuseStoreSpy()
        let item = ClipItem(preview: "reusable", contentHash: "reusable", uses: 2)
        await store.seed([item])
        let controller = makeController(store: store)

        let candidate = await controller.recordPaste(of: item, pasted: true)
        let afterThreshold = await controller.recordPaste(of: item, pasted: true)

        #expect(candidate?.id == item.id)
        #expect(candidate?.uses == SnippetLimits.promotionSuggestionUseThreshold)
        #expect(afterThreshold == nil, "the exact-threshold suggestion must not repeat")
    }

    @Test("Sensitive clips never become snippet candidates")
    func sensitivePasteNeverSuggestsSnippet() async {
        let store = ReuseStoreSpy()
        let item = ClipItem(
            preview: "•••", contentHash: "sensitive", isSensitive: true, uses: 2)
        await store.seed([item])
        let controller = makeController(store: store)

        let candidate = await controller.recordPaste(of: item, pasted: true)

        #expect(candidate == nil)
    }

    @Test("Drag delivery records ranking and search without reordering the visible list")
    func recordDrag() async {
        let store = ReuseStoreSpy()
        let first = clip("first")
        let second = clip("second")
        await store.seed([first, second])
        let controller = makeController(store: store)
        await controller.refreshRecents()
        controller.activeSearchQuery = "reference"

        await controller.recordDragDelivery(
            of: second, now: Date(timeIntervalSince1970: 200))

        #expect(await store.eventLog() == ["use:second", "search:reference"])
        #expect(controller.recentItems.map(\.id) == [first.id, second.id])
        #expect(controller.activeSearchQuery.isEmpty)
        #expect(await store.lastPastedAt(of: second.id) == nil, "a drag is not a paste")
    }

    @Test("Disabling search memory persists the choice, clears history, and blocks new queries")
    func disableSearchMemory() async {
        let store = ReuseStoreSpy()
        let recorder = ReuseRecorder()
        let item = clip("clip")
        await store.seed([item])
        let controller = makeController(store: store, recorder: recorder)
        controller.activeSearchQuery = "private query"

        controller.rememberSearches = false
        await waitUntil { await store.eventLog().contains("clear-searches") }
        await controller.recordDragDelivery(of: item)

        #expect(recorder.rememberValues == [false])
        #expect(await store.eventLog() == ["clear-searches", "use:clip"])
        #expect(await controller.recentSearches().isEmpty)
        #expect(controller.activeSearchQuery.isEmpty)
    }

    @Test("A failed erase of the stored searches is reported, never swallowed")
    func failedSearchHistoryClearIsReported() async {
        let store = ReuseStoreSpy()
        let recorder = ReuseRecorder()
        await store.failClearSearchHistory()
        let controller = makeController(store: store, recorder: recorder)

        // Turning the toggle off promises the stored queries are gone. If the
        // erase fails and nobody says so, the UI reads "off" over a history
        // that is still on disk — the privacy claim silently stops being true.
        controller.rememberSearches = false
        await waitUntil { recorder.searchClearFailures == 1 }

        #expect(recorder.searchClearFailures == 1)
        #expect(await store.eventLog() == ["clear-searches-failed"])

        // Reporting it is not enough: the toggle itself must stop claiming the
        // history is off while it is still on disk, which is what this
        // property's own docstring promises. It also makes the shell's "try
        // turning it off again" advice actionable — it is on again to turn off.
        #expect(
            controller.rememberSearches,
            "a failed erase must put the toggle back ON")
        // ...and the observer must have been told, or the persisted value would
        // still read `false` behind a toggle that shows `true`.
        #expect(
            recorder.rememberValues.last == true,
            "the restored value must be persisted, not just displayed")
        // Exactly one erase attempt: restoring the flag re-enters `didSet`, and
        // the guard there must stop it rather than loop.
        #expect(await store.eventLog() == ["clear-searches-failed"])
    }

    @Test("Paste-stack mutations preserve duplicate identity and FIFO consumption")
    func pasteStack() async {
        let store = ReuseStoreSpy()
        let controller = makeController(store: store)
        let first = clip("first")
        let second = clip("second")

        controller.pushToStack(first)
        controller.pushToStack(first)
        controller.pushToStack(second)
        let duplicateIDs = controller.pasteStackEntries.prefix(2).map(\.id)
        #expect(Set(duplicateIDs).count == 2)

        controller.removeFromStack(entryID: duplicateIDs[0])
        var delivered: [UUID?] = []
        for _ in 0..<3 {
            await controller.pasteNextFromStack(
                isPendingDeletion: { _ in false },
                contentExists: { _ in true },
                deliver: { delivered.append($0?.id) }
            ).value
        }
        #expect(delivered == [first.id, second.id, nil])
        #expect(controller.pasteStackEntries.isEmpty)
    }

    @Test("A stack paste skips missing clips but stops on a failed read and keeps the entry")
    func stackPasteSkipsMissingAndKeepsUnreadable() async {
        let controller = makeController(store: ReuseStoreSpy())
        let missing = clip("missing")
        let unreadable = clip("unreadable")
        let last = clip("last")
        controller.pushToStack([missing, unreadable, last])
        struct ReadFailed: Error {}
        var delivered: [UUID?] = []

        await controller.pasteNextFromStack(
            isPendingDeletion: { _ in false },
            contentExists: { id in
                if id == unreadable.id { throw ReadFailed() }
                return id != missing.id
            },
            deliver: { delivered.append($0?.id) }
        ).value

        #expect(delivered == [nil])
        #expect(controller.pasteStack.next?.clip.id == unreadable.id)
        #expect(controller.pasteStack.remaining == 2)
    }

    @Test("Quick stack presses read one at a time and paste in stack order")
    func stackPastesRunInOrder() async {
        let controller = makeController(store: ReuseStoreSpy())
        let first = clip("first")
        let second = clip("second")
        controller.pushToStack([first, second])
        var delivered: [UUID?] = []
        var reading = 0
        var overlapped = false
        let contentExists: (UUID) async throws -> Bool = { _ in
            reading += 1
            overlapped = overlapped || reading > 1
            for _ in 0..<5 { await Task.yield() }
            reading -= 1
            return true
        }

        let firstPress = controller.pasteNextFromStack(
            isPendingDeletion: { _ in false }, contentExists: contentExists,
            deliver: { delivered.append($0?.id) })
        let secondPress = controller.pasteNextFromStack(
            isPendingDeletion: { _ in false }, contentExists: contentExists,
            deliver: { delivered.append($0?.id) })
        await firstPress.value
        await secondPress.value

        #expect(!overlapped)
        #expect(delivered == [first.id, second.id])
    }

    @Test("Cyclic selection wraps and resets after eight seconds of silence")
    func cyclicSelection() async {
        let store = ReuseStoreSpy()
        let first = clip("first")
        let second = clip("second")
        await store.seed([first, second])
        let controller = makeController(store: store)
        await controller.refreshRecents()
        let start = Date(timeIntervalSince1970: 1_000)

        #expect(controller.nextCyclicItem(now: start)?.id == first.id)
        #expect(controller.nextCyclicItem(now: start.addingTimeInterval(1))?.id == second.id)
        #expect(controller.nextCyclicItem(now: start.addingTimeInterval(2))?.id == first.id)
        #expect(controller.nextCyclicItem(now: start.addingTimeInterval(11))?.id == first.id)
    }

    @Test("Deletion hides immediately, stays filtered, then commits and reconciles")
    func deletionCommit() async {
        let store = ReuseStoreSpy()
        let item = clip("delete")
        await store.seed([item])
        let controller = makeController(store: store, deletionGrace: .zero)
        await controller.refreshRecents()

        controller.delete(item) { id in try? await store.delete(id: id) }
        #expect(controller.recentItems.isEmpty)
        #expect(controller.isDeletionPending(item.id))
        await controller.refreshRecents()
        #expect(controller.recentItems.isEmpty)

        await waitUntil { !controller.isDeletionPending(item.id) }

        #expect(await store.deletionCount() == 1)
        #expect(await store.storedIDs().isEmpty)
        #expect(controller.recentItems.isEmpty)
    }

    @Test("Undo cancels the destructive delete and restores the stored row")
    func undoDeletion() async {
        let store = ReuseStoreSpy()
        let item = clip("keep")
        await store.seed([item])
        let controller = makeController(store: store, deletionGrace: .seconds(60))
        await controller.refreshRecents()

        controller.delete(item) { id in try? await store.delete(id: id) }
        controller.undoDeletion(item.id)
        await waitUntil { controller.recentItems.contains { $0.id == item.id } }

        #expect(!controller.isDeletionPending(item.id))
        #expect(await store.deletionCount() == 0)
        #expect(controller.recentItems.map(\.id) == [item.id])
    }

    @Test("Batch deletion hides together and one Undo restores the full transaction")
    func batchUndoDeletion() async {
        let store = ReuseStoreSpy()
        let items = [clip("first"), clip("second"), clip("third")]
        await store.seed(items)
        let controller = makeController(store: store, deletionGrace: .seconds(60))
        await controller.refreshRecents()

        let transaction = controller.delete(Array(items.prefix(2))) { ids in
            for id in ids { try? await store.delete(id: id) }
        }

        #expect(controller.recentItems.map(\.id) == [items[2].id])
        #expect(items.prefix(2).allSatisfy { controller.isDeletionPending($0.id) })
        #expect(Set(controller.deletionCutoffs.keys) == Set(items.prefix(2).map(\.id)))

        controller.undoDeletion(transaction)
        await waitUntil { controller.recentItems.count == items.count }

        #expect(items.allSatisfy { !controller.isDeletionPending($0.id) })
        #expect(await store.deletionCount() == 0)
        #expect(controller.recentItems.map(\.id) == items.map(\.id))
    }

    @Test("Committed deletions prune the paste stack while undone deletions keep it intact")
    func deletionPrunesPasteStackOnCommitOnly() async {
        let store = ReuseStoreSpy()
        let first = clip("first")
        let second = clip("second")
        await store.seed([first, second])
        let controller = makeController(store: store, deletionGrace: .milliseconds(20))
        await controller.refreshRecents()
        controller.pushToStack([first, second])

        controller.delete(first) { id in try? await store.delete(id: id) }
        await waitUntil { controller.pasteStackEntries.map(\.clip.id) == [second.id] }
        #expect(controller.pasteStackEntries.map(\.clip.id) == [second.id])

        // An undone deletion never drops the clip from the stack.
        let slowController = makeController(store: store, deletionGrace: .seconds(60))
        slowController.pushToStack([second])
        slowController.delete(second) { id in try? await store.delete(id: id) }
        slowController.undoDeletion(second.id)
        #expect(slowController.pasteStackEntries.map(\.clip.id) == [second.id])
    }
}
