import Foundation
import Observation
import Synchronization

/// One reversible delete operation. A transaction can carry one clip (the
/// historical path) or a visible-order batch, but it always owns one grace
/// timer and one Undo action.
public struct DeletionTransaction: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let clipIDs: [UUID]

    fileprivate init(id: UUID = UUID(), clipIDs: [UUID]) {
        self.id = id
        self.clipIDs = clipIDs
    }
}

/// Owns the undo-window deletion STATE MACHINE that used to be inlined in the
/// macOS `AppModel` (`pendingDeletionIDs`/`deletionTasks` plus `delete`/
/// `undoDelete`/`commitDeletion`): the pending set, the per-id grace timer, and
/// the "commit only if still pending" boundary check. Living in the package
/// keeps the timing/state logic reachable by `swift test`.
///
/// The platform shell keeps the user-facing Undo (a toast on macOS, a banner
/// on iOS), hides the pending clips from its lists, and supplies the concrete
/// sync-aware store mutation as a closure. iOS also calls `commitPending` when
/// it leaves the foreground, because a suspended app runs no timer, and passes a
/// journal so a delete the process did not live to commit runs at the next launch.
///
/// The grace is injectable so tests drive the commit deterministically instead
/// of waiting the real window; production keeps the shell's `.seconds(6)`.
///
/// Explicitly `@MainActor`: the extracted bodies ran on the shell's main actor,
/// and SwiftPM targets do not default to main-actor isolation the way the app
/// targets do. Annotating it preserves the execution context — and the ordering
/// against the shell's own main-actor state — exactly as it was, without an
/// AppKit/UIKit import.
@Observable
@MainActor
public final class DeletionCoordinator {
    /// Clips whose delete is in the undo window: still on disk, but held out of
    /// the list until the grace commits (or an Undo reclaims them). Mirrors the
    /// shell's former `pendingDeletionIDs`. Observable so a list can hide a clip
    /// the instant its delete begins (and show it again on Undo) — reading
    /// `isPending`/`hasPending` from a SwiftUI body tracks this set.
    private var pending: Set<UUID> = []
    /// One grace timer per user-visible transaction. Not observed — it is
    /// bookkeeping, and Tasks are not a view input.
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var transactions: [UUID: DeletionTransaction] = [:]
    /// What commits each open transaction, kept so `commitPending` can run it
    /// before its timer does.
    @ObservationIgnored private var commits: [UUID: Commit] = [:]
    /// Clip IDs currently inside `performDelete`: their undo window is closed,
    /// so new delete requests ignore them and concurrent finishes never clear
    /// another active transaction's pending state.
    @ObservationIgnored private var inFlight: [UUID: [UUID]] = [:]
    /// When each pending clip's delete began; a later save keeps the clip.
    @ObservationIgnored public private(set) var cutoffs: [UUID: Date] = [:] {
        didSet { if cutoffs != oldValue { saveJournal() } }
    }
    /// What an earlier process left behind and no delete has settled yet.
    @ObservationIgnored private var interrupted: [UUID: Date] = [:] {
        didSet { if interrupted != oldValue { saveJournal() } }
    }
    @ObservationIgnored private let journal: PendingDeletionJournal?
    /// Commits running now, and the `commitPending` callers waiting for them.
    @ObservationIgnored private var runningCommits = 0
    @ObservationIgnored private var commitWaiters: [CheckedContinuation<Void, Never>] = []
    /// Creation order per transaction. `transactions` is a Dictionary, whose
    /// iteration order is not stable, so folding overlapping transactions must
    /// sort by this — otherwise the folded `clipIDs` order (and with it the
    /// delete/undo order) would vary run to run, breaking the visible-order
    /// batch guarantee.
    @ObservationIgnored private var sequences: [UUID: UInt64] = [:]
    @ObservationIgnored private var nextSequence: UInt64 = 0

    /// The undo window length. Injectable so tests need not wait real seconds;
    /// the default is the shell's production value.
    private let grace: Duration

    public init(grace: Duration = .seconds(6), journal: PendingDeletionJournal? = nil) {
        self.grace = grace
        self.journal = journal
        interrupted = journal?.load() ?? [:]
        pending = Set(interrupted.keys)
    }

    private func saveJournal() {
        journal?.save(interrupted.merging(cutoffs) { _, current in current })
    }

    /// Runs the deletes an earlier process hid but did not live to commit. They
    /// stay hidden until then. One that fails shows its clip again and is
    /// forgotten: a later launch must not delete a clip the user may have kept.
    public func commitInterrupted(
        performDelete: @escaping @MainActor ([UUID]) async -> Void,
        didFinish: @escaping @MainActor ([UUID]) async -> Void
    ) async {
        guard !interrupted.isEmpty else { return }
        cutoffs.merge(interrupted) { current, _ in current }
        await run(
            Commit(performDelete: performDelete, didFinish: didFinish),
            on: Array(interrupted.keys), as: UUID())
    }

    /// Whether `id`'s delete is still in its undo window — drives the reuse
    /// controller's per-row filter in `refreshRecents`.
    public func isPending(_ id: UUID) -> Bool {
        pending.contains(id)
    }

    /// Whether any delete is pending — lets the reuse controller skip the filter
    /// entirely when the list is unfiltered (the former
    /// `pendingDeletionIDs.isEmpty`).
    public var hasPending: Bool {
        !pending.isEmpty
    }

    /// The pending set itself, so a shell can drive a cached list off the
    /// CHANGE rather than off a per-row question.
    ///
    /// `hasPending` is not a substitute: it stays `true` across a second delete
    /// arriving while the first is still in its window, so a view keyed on it
    /// would miss that transition. This is the whole set precisely so equality
    /// moves whenever any clip enters or leaves the undo window.
    ///
    /// Nor is `recentItems`: a delete filters it synchronously, but an UNDO
    /// only schedules an async refresh, so a shell watching the list alone
    /// never learns that a clip came back until the store answers.
    public var pendingIDs: Set<UUID> {
        pending
    }

    /// Begins a deferred, reversible delete: marks `id` pending, cancels any
    /// prior timer for it (a repeated delete restarts the window), and schedules
    /// the commit after the grace. If the app stops mid-window, the journal lets
    /// the next launch finish the delete; without one the clip is kept.
    ///
    /// CRITICAL ORDER, preserved from the original `commitDeletion`: a late Undo
    /// may reclaim the clip at the window boundary, so re-check `pending` first;
    /// then drop the timer, run the store delete, remove from `pending`, and only
    /// THEN fire `didFinish`. The remove happens BEFORE `didFinish` on purpose —
    /// the shell's `didFinish` reconciles the list from the store of record, so a
    /// FAILED store delete honestly reappears while a mid-commit refresh cannot
    /// flash the clip back (it stays filtered until the delete lands).
    @discardableResult
    public func beginDeletion(
        _ id: UUID,
        performDelete: @escaping @MainActor (UUID) async -> Void,
        didFinish: @escaping @MainActor (UUID) async -> Void
    ) -> DeletionTransaction {
        beginDeletion(
            [id],
            performDelete: { ids in
                guard let id = ids.first else { return }
                await performDelete(id)
            },
            didFinish: { ids in
                guard let id = ids.first else { return }
                await didFinish(id)
            })
    }

    /// Begins one reversible batch. Every id hides immediately, then the whole
    /// visible-order group commits behind one timer. If a requested id already
    /// belongs to a pending transaction, that transaction is folded into this
    /// one and its window restarts; no clip is accidentally released.
    ///
    /// Folding is deterministic: older pending transactions contribute their
    /// clips first (in their own visible order), then the newly requested ids.
    ///
    /// `savedAt` carries each clip's `createdAt`: one from a device with a fast
    /// clock can lie in the future, which is not a later save.
    @discardableResult
    public func beginDeletion(
        _ ids: [UUID],
        savedAt: [UUID: Date] = [:],
        performDelete: @escaping @MainActor ([UUID]) async -> Void,
        didFinish: @escaping @MainActor ([UUID]) async -> Void
    ) -> DeletionTransaction {
        let inFlightIDs = Set(inFlight.values.flatMap { $0 })
        let requested = unique(ids).filter { !inFlightIDs.contains($0) }
        guard !requested.isEmpty else { return DeletionTransaction(clipIDs: []) }

        let requestedSet = Set(requested)
        let overlapping = transactions.values
            .filter { !requestedSet.isDisjoint(with: $0.clipIDs) }
            .sorted { (sequences[$0.id] ?? 0) < (sequences[$1.id] ?? 0) }
        var combined = overlapping.flatMap(\.clipIDs)
        combined.append(contentsOf: requested)
        let clipIDs = unique(combined)
        for transaction in overlapping {
            tasks[transaction.id]?.cancel()
            tasks[transaction.id] = nil
            transactions[transaction.id] = nil
            commits[transaction.id] = nil
            sequences[transaction.id] = nil
            pending.subtract(transaction.clipIDs)
        }

        let transaction = DeletionTransaction(clipIDs: clipIDs)
        transactions[transaction.id] = transaction
        commits[transaction.id] = Commit(performDelete: performDelete, didFinish: didFinish)
        sequences[transaction.id] = nextSequence
        nextSequence += 1
        pending.formUnion(clipIDs)
        let now = Date.now
        cutoffs.merge(
            requested.map { ($0, max(now, savedAt[$0] ?? now)) },
            uniquingKeysWith: { old, _ in old }
        )
        let grace = grace
        tasks[transaction.id] = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            await self?.commit(transaction.id)
        }
        return transaction
    }

    /// Commits every open undo window now, oldest first, instead of waiting for
    /// its timer, and returns once no commit is still running. For a shell about
    /// to stop, or about to save content that a pending clip may already hold.
    public func commitPending() async {
        let open = transactions.keys.sorted { (sequences[$0] ?? 0) < (sequences[$1] ?? 0) }
        for id in open {
            tasks[id]?.cancel()
            await commit(id)
        }
        // A timer may have closed a window just before, and still be deleting.
        if runningCommits > 0 {
            await withCheckedContinuation { commitWaiters.append($0) }
        }
    }

    /// `commitPending` for a process about to exit, which can't suspend: blocks
    /// the main thread for at most `limit`, so `performDelete` must never need the
    /// main actor. It returns the ids it could not delete; those, and any that
    /// don't finish in time, stay in the journal for the next launch.
    public func commitPendingBeforeExit(
        upTo limit: DispatchTimeInterval = .seconds(2),
        performDelete: @escaping @Sendable ([UUID], [UUID: Date]) async -> Set<UUID>
    ) {
        // What an earlier launch left may belong to a store this one could not open.
        let ids = pending.filter { interrupted[$0] == nil }
        guard !ids.isEmpty else { return }
        let cutoffs = cutoffs
        let failed = Mutex<Set<UUID>>([])
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            let result = await performDelete(Array(ids), cutoffs)
            failed.withLock { $0 = result }
            done.signal()
        }
        guard done.wait(timeout: .now() + limit) == .success else { return }
        release(ids.subtracting(failed.withLock { $0 }))
    }

    private func commit(_ id: UUID) async {
        guard let transaction = transactions[id], let commit = commits[id] else { return }
        // Close the undo window BEFORE the delete suspends: an undo accepted
        // mid-delete would show the clip again and then lose it anyway.
        tasks[id] = nil
        transactions[id] = nil
        commits[id] = nil
        sequences[id] = nil
        await run(commit, on: transaction.clipIDs, as: id)
    }

    private func run(_ commit: Commit, on ids: [UUID], as id: UUID) async {
        inFlight[id] = ids
        runningCommits += 1
        // Its own task: the caller may be cancelled, and a cancelled store delete
        // fails, which would bring the clips back.
        await Task {
            await commit.performDelete(ids)
            inFlight[id] = nil
            let stillHeld = Set(transactions.values.flatMap(\.clipIDs))
                .union(inFlight.values.flatMap { $0 })
            release(Set(ids).subtracting(stillHeld))
            await commit.didFinish(ids)
        }.value
        runningCommits -= 1
        if runningCommits == 0 {
            for waiter in commitWaiters { waiter.resume() }
            commitWaiters = []
        }
    }

    /// Reverses a pending delete before its window closes: cancel and drop the
    /// timer, clear the hold, then run `then` (the shell refreshes so the clip —
    /// still in the store — reappears in place). Mirrors the former `undoDelete`.
    public func undo(_ id: UUID, then: @escaping @MainActor (UUID) async -> Void) {
        guard let transaction = transactions.values.first(where: { $0.clipIDs.contains(id) }) else {
            return
        }
        undo(transaction) { _ in
            await then(id)
        }
    }

    /// Reverses every clip in one pending transaction with one user action.
    public func undo(
        _ transaction: DeletionTransaction,
        then: @escaping @MainActor ([UUID]) async -> Void
    ) {
        guard let current = transactions[transaction.id] else { return }
        tasks[current.id]?.cancel()
        tasks[current.id] = nil
        transactions[current.id] = nil
        commits[current.id] = nil
        sequences[current.id] = nil
        release(Set(current.clipIDs))
        Task { await then(current.clipIDs) }
    }

    private func release(_ ids: Set<UUID>) {
        pending.subtract(ids)
        cutoffs = cutoffs.filter { !ids.contains($0.key) }
        interrupted = interrupted.filter { !ids.contains($0.key) }
    }

    private struct Commit {
        let performDelete: @MainActor ([UUID]) async -> Void
        let didFinish: @MainActor ([UUID]) async -> Void
    }

    private func unique(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return ids.filter { seen.insert($0).inserted }
    }
}
