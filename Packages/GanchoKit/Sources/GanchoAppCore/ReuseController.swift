import Foundation
import GanchoKit
import Observation

/// The local-only usage signals attached to a successful clip reuse.
/// Search queries remain device-local and can be erased independently from
/// history; implementations must never sync or log them.
public protocol ReuseUsageStoring: ReuseSuggestionProviding {
    func recordSearch(_ query: String, now: Date) async throws
    func recordDerivedPaste(id: UUID, now: Date) async throws
    func recentSearches(limit: Int) async throws -> [String]
    func clearSearchHistory() async throws
}

extension GRDBClipboardStore: ReuseUsageStoring {}

/// Owns a macOS reuse session without owning platform presentation: the recent
/// page, successful-search signals, cyclic selection, paste-stack ordering, and
/// the reversible-delete window. AppKit paste-back, toasts, and the
/// concrete sync action remain injected shell effects.
///
/// Keeping this boundary on store capabilities and closures makes the ordering
/// testable without windows, accessibility privileges, or CloudKit. Explicit
/// main-actor isolation preserves the execution context this state had in
/// `AppModel` while still allowing asynchronous store actors underneath it.
@Observable
@MainActor
public final class ReuseController {
    public private(set) var recentItems: [ClipItem] = []
    public var activeSearchQuery = ""

    /// Turning this OFF promises the stored searches are erased. That promise
    /// is only kept if the erase actually lands, so a failure is reported
    /// rather than swallowed: the toggle must never read "off" while the
    /// history is still on disk.
    public var rememberSearches: Bool {
        didSet {
            onRememberSearchesChanged(rememberSearches)
            guard !rememberSearches, let usageStore else { return }
            Task { [weak self] in
                do {
                    try await usageStore.clearSearchHistory()
                } catch {
                    // The promise was not kept, so the toggle must not go on
                    // claiming it was. Putting it back ON re-persists `true`
                    // through the same observer, which is what makes the
                    // reported state and the disk agree again — and what makes
                    // the shell's "try turning it off again" advice possible,
                    // since it is now on. Assigning here re-enters `didSet`,
                    // but the guard above stops it there: no second erase.
                    self?.rememberSearches = true
                    self?.onSearchHistoryClearFailed()
                }
            }
        }
    }

    private var stack = PasteStack()
    @ObservationIgnored private var stackPasteTask: Task<Void, Never>?
    @ObservationIgnored private let store: any ClipboardStore
    @ObservationIgnored private let usageStore: (any ReuseUsageStoring)?
    @ObservationIgnored private let deletionCoordinator: DeletionCoordinator
    @ObservationIgnored private let onRememberSearchesChanged: @MainActor (Bool) -> Void
    /// Called when erasing the stored searches failed, so the shell can say so.
    /// Content-free: it carries no query, only the fact.
    @ObservationIgnored private var onSearchHistoryClearFailed: @MainActor () -> Void = {}
    @ObservationIgnored private var onRecentItemsChanged: @MainActor ([ClipItem]) -> Void = { _ in }
    @ObservationIgnored private var cycleIndex = 0
    @ObservationIgnored private var lastCycleAt = Date.distantPast

    public init(
        store: any ClipboardStore,
        usageStore: (any ReuseUsageStoring)?,
        rememberSearches: Bool,
        deletionCoordinator: DeletionCoordinator = DeletionCoordinator(),
        onRememberSearchesChanged: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.store = store
        self.usageStore = usageStore
        self.rememberSearches = rememberSearches
        self.deletionCoordinator = deletionCoordinator
        self.onRememberSearchesChanged = onRememberSearchesChanged
    }

    /// Installs the shell's report for a failed search-history erase. Settable
    /// for the same reason as `setRecentItemsObserver`: the composition root
    /// cannot capture itself until every stored dependency is initialized.
    public func setSearchHistoryClearFailureObserver(
        _ observer: @escaping @MainActor () -> Void
    ) {
        onSearchHistoryClearFailed = observer
    }

    /// Installs the shell effect that mirrors the newest visible clips to the
    /// menu-bar menu. Kept settable because the AppModel composition root
    /// cannot capture itself until all stored dependencies are initialized.
    public func setRecentItemsObserver(
        _ observer: @escaping @MainActor ([ClipItem]) -> Void
    ) {
        onRecentItemsChanged = observer
    }

    /// Reloads the first metadata page and keeps clips in their undo window
    /// hidden even when an unrelated capture triggers a refresh.
    public func refreshRecents() async {
        let items = (try? await store.items(offset: 0, limit: 50)) ?? []
        updateRecentItems(
            deletionCoordinator.hasPending
                ? items.filter { !deletionCoordinator.isPending($0.id) } : items)
    }

    /// Records the local ranking/search signals after a delivery succeeds and
    /// reconciles the visible page from the store of record. `pasted` stamps
    /// the paste time "Move pasted item to top" orders by.
    @discardableResult
    public func recordPaste(
        of item: ClipItem, pasted: Bool, now: Date = .now
    ) async -> ClipItem? {
        let suggestion = await recordUseAndSnippetSuggestion(for: item, now: now, isPaste: pasted)
        await rememberActiveSearch(now: now)
        await refreshRecents()
        return suggestion
    }

    /// A successful drag is a reuse signal but must not reorder the list under
    /// the pointer, so it records usage/search without refreshing the page.
    @discardableResult
    public func recordDragDelivery(of item: ClipItem, now: Date = .now) async -> ClipItem? {
        let suggestion = await recordUseAndSnippetSuggestion(for: item, now: now, isPaste: false)
        await rememberActiveSearch(now: now)
        return suggestion
    }

    /// Text derived from a clip was pasted: it moves under "Move pasted item to
    /// top" but is not a use of the clip. Skipped while the clip awaits deletion.
    public func recordDerivedPaste(of id: UUID, now: Date = .now) async {
        guard !deletionCoordinator.isPending(id) else { return }
        try? await usageStore?.recordDerivedPaste(id: id, now: now)
        await refreshRecents()
    }

    /// Snippet insertion bumps frecency and refreshes, but it does not consume
    /// the panel's search query. `pasted` as in `recordPaste`.
    public func recordSnippetPaste(of item: ClipItem, pasted: Bool, now: Date = .now) async {
        _ = await recordUseAndSnippetSuggestion(for: item, now: now, isPaste: pasted)
        await refreshRecents()
    }

    public func recentSearches(limit: Int = 5) async -> [String] {
        (try? await usageStore?.recentSearches(limit: limit)) ?? []
    }

    /// Returns the next history item, wrapping at the end and resetting to the
    /// top after eight seconds without a cycle command.
    public func nextCyclicItem(now: Date = .now) -> ClipItem? {
        if now.timeIntervalSince(lastCycleAt) > 8 { cycleIndex = 0 }
        lastCycleAt = now
        guard !recentItems.isEmpty else { return nil }
        let item = recentItems[cycleIndex % recentItems.count]
        cycleIndex += 1
        return item
    }

    public var pasteStackEntries: [PasteStack.Entry] { stack.entries }
    /// The whole queue with its cursor, for surfaces that show a run.
    public var pasteStack: PasteStack { stack }

    public func pushToStack(_ item: ClipItem) {
        stack.push(item)
    }

    public func pushToStack(_ items: [ClipItem]) {
        stack.push(contentsOf: items)
    }

    public func clearStack() {
        stack.clear()
    }

    public func removeFromStack(entryID: Int) {
        stack.remove(entryID: entryID)
    }

    public func removeFromStack(clipIDs: Set<UUID>) {
        stack.remove(ids: clipIDs)
    }

    public func moveInStack(fromOffsets source: IndexSet, toOffset destination: Int) {
        stack.move(fromOffsets: source, toOffset: destination)
    }

    public func popNextFromStack() -> ClipItem? {
        stack.takeNext()
    }

    /// Hands `deliver` the next stack clip that can still be pasted, or nil.
    /// Presses run one at a time, so pastes keep the stack's order.
    @discardableResult
    public func pasteNextFromStack(
        isPendingDeletion: @escaping (UUID) -> Bool,
        contentExists: @escaping (UUID) async throws -> Bool,
        deliver: @escaping (ClipItem?) -> Void
    ) -> Task<Void, Never> {
        let previous = stackPasteTask
        let task = Task {
            await previous?.value
            deliver(
                await takeNextPasteableFromStack(
                    isPendingDeletion: isPendingDeletion, contentExists: contentExists))
        }
        stackPasteTask = task
        return task
    }

    /// Skips entries being deleted or whose content is gone. A read that fails
    /// stops the run and keeps the entry, so the next press retries it.
    private func takeNextPasteableFromStack(
        isPendingDeletion: (UUID) -> Bool,
        contentExists: (UUID) async throws -> Bool
    ) async -> ClipItem? {
        while let item = stack.next?.clip {
            guard !isPendingDeletion(item.id) else {
                stack.skip()
                continue
            }
            guard let exists = try? await contentExists(item.id) else { return nil }
            // The stack may have been edited during the read.
            guard stack.next?.clip.id == item.id else { continue }
            guard exists, !isPendingDeletion(item.id) else {
                stack.skip()
                continue
            }
            return stack.takeNext()
        }
        return nil
    }

    public func skipInStack() { stack.skip() }

    public func backInStack() { stack.back() }

    public func resetStack() { stack.reset() }

    public func endStackRun() { stack.endRun() }

    /// Hides the row immediately, then lets DeletionCoordinator preserve the
    /// six-second commit/undo ordering. The shell supplies the sync-aware store
    /// mutation; this controller owns the state and post-commit reconciliation.
    @discardableResult
    public func delete(
        _ item: ClipItem,
        performDelete: @escaping @MainActor (UUID) async -> Void
    ) -> DeletionTransaction {
        delete([item]) { ids in
            for id in ids { await performDelete(id) }
        }
    }

    /// Hides a visible-order batch immediately and commits it behind one grace
    /// timer, so the shell can surface exactly one Undo action.
    @discardableResult
    public func delete(
        _ items: [ClipItem],
        performDelete: @escaping @MainActor ([UUID]) async -> Void
    ) -> DeletionTransaction {
        let ids = items.map(\.id)
        let idSet = Set(ids)
        updateRecentItems(recentItems.filter { !idSet.contains($0.id) })
        return deletionCoordinator.beginDeletion(
            ids,
            savedAt: Dictionary(items.map { ($0.id, $0.createdAt) }, uniquingKeysWith: max),
            performDelete: performDelete,
            didFinish: { [weak self] committedIDs in
                self?.stack.remove(ids: Set(committedIDs))
                await self?.refreshRecents()
            })
    }

    public func undoDeletion(_ id: UUID) {
        deletionCoordinator.undo(id) { [weak self] _ in await self?.refreshRecents() }
    }

    public func undoDeletion(_ transaction: DeletionTransaction) {
        deletionCoordinator.undo(transaction) { [weak self] _ in await self?.refreshRecents() }
    }

    public func isDeletionPending(_ id: UUID) -> Bool {
        deletionCoordinator.isPending(id)
    }

    /// The clips currently inside an undo window. A shell observes this to
    /// rebuild a cached list the moment a delete or an undo lands, instead of
    /// waiting for the refresh that follows.
    public var pendingDeletionIDs: Set<UUID> {
        deletionCoordinator.pendingIDs
    }

    /// See `DeletionCoordinator.cutoffs`.
    public var deletionCutoffs: [UUID: Date] { deletionCoordinator.cutoffs }

    private func rememberActiveSearch(now: Date) async {
        let query = activeSearchQuery
        activeSearchQuery = ""
        guard rememberSearches, !query.isEmpty else { return }
        try? await usageStore?.recordSearch(query, now: now)
    }

    private func recordUseAndSnippetSuggestion(
        for item: ClipItem, now: Date, isPaste: Bool
    ) async -> ClipItem? {
        try? await usageStore?.recordUseAndSnippetSuggestion(
            id: item.id, now: now,
            requiredUses: SnippetLimits.promotionSuggestionUseThreshold, isPaste: isPaste)
    }

    private func updateRecentItems(_ items: [ClipItem]) {
        recentItems = items
        onRecentItemsChanged(items)
    }
}
