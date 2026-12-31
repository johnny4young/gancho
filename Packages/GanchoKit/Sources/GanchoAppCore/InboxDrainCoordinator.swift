import ClipboardCore
import Foundation
import GanchoKit
import Synchronization

/// Shared inbox drain, ingest, and share-choice orchestration used by the iOS
/// host app (foreground and background) and its extensions.
public struct InboxDrainCoordinator: Sendable {
    public typealias Store =
        any InboxClipIngesting & ClipReading & ClipEnriching & BoardStoring & ClipMutating
        & StoreStatsProviding

    public enum Event: Sendable {
        case insertedNew
        case insertedExisting
        case skippedOversized
    }

    public enum LimitNote: Sendable {
        case pinLimitReached
        case boardLimitReached
    }

    public struct Hooks: Sendable {
        public var onEvent: (@Sendable (Event) async -> Void)?
        public var onInserted:
            (@Sendable (ClipIngestionCoordinator.Outcome, PasteboardCapture) async -> Void)?
        public var onOversized: (@Sendable (PasteboardCapture) async -> Void)?
        public var onLimitNote: (@Sendable (LimitNote) async -> Void)?
        public var onChoicesApplied: (@Sendable () async -> Void)?
        public var onLockChange: (@Sendable (Bool) -> Void)?
        public var prunesReceipts: Bool

        public init(
            onEvent: (@Sendable (Event) async -> Void)? = nil,
            onInserted:
                (@Sendable (ClipIngestionCoordinator.Outcome, PasteboardCapture) async -> Void)? =
                nil,
            onOversized: (@Sendable (PasteboardCapture) async -> Void)? = nil,
            onLimitNote: (@Sendable (LimitNote) async -> Void)? = nil,
            onChoicesApplied: (@Sendable () async -> Void)? = nil,
            onLockChange: (@Sendable (Bool) -> Void)? = nil,
            prunesReceipts: Bool = false
        ) {
            self.onEvent = onEvent
            self.onInserted = onInserted
            self.onOversized = onOversized
            self.onLimitNote = onLimitNote
            self.onChoicesApplied = onChoicesApplied
            self.onLockChange = onLockChange
            self.prunesReceipts = prunesReceipts
        }
    }

    private enum ShareChoiceError: Error {
        case entitlementUnavailable
        case transientFailure
    }

    private let inbox: SharedInbox
    private let drainer: SharedInboxDrainer
    private let store: Store
    private let syncEngine: any SyncEngine
    private let ingestionCoordinator: ClipIngestionCoordinator
    private let configurationProvider:
        @Sendable (SharedInbox.PreparedCapture) async -> ClipIngestionCoordinator.Configuration
    private let resolveConfirmedTier: @Sendable () async -> UserTier?
    private let deferHostEnrichment: Bool
    private let postLockEnrich: (@Sendable (ClipIngestionCoordinator.Outcome) async -> Void)?
    private let hooks: Hooks
    private let receiptLifetime: TimeInterval

    public init(
        inbox: SharedInbox,
        drainer: SharedInboxDrainer,
        store: Store,
        syncEngine: any SyncEngine,
        ingestionCoordinator: ClipIngestionCoordinator = ClipIngestionCoordinator(),
        configurationProvider:
            @escaping @Sendable (SharedInbox.PreparedCapture) async ->
            ClipIngestionCoordinator.Configuration,
        resolveConfirmedTier: @escaping @Sendable () async -> UserTier?,
        deferHostEnrichment: Bool = false,
        postLockEnrich: (@Sendable (ClipIngestionCoordinator.Outcome) async -> Void)? = nil,
        hooks: Hooks = Hooks(),
        receiptLifetime: TimeInterval = InboxReceiptRetention.lifetime
    ) {
        self.inbox = inbox
        self.drainer = drainer
        self.store = store
        self.syncEngine = syncEngine
        self.ingestionCoordinator = ingestionCoordinator
        self.configurationProvider = configurationProvider
        self.resolveConfirmedTier = resolveConfirmedTier
        self.deferHostEnrichment = deferHostEnrichment
        self.postLockEnrich = postLockEnrich
        self.hooks = hooks
        self.receiptLifetime = receiptLifetime
    }

    private struct PreparedStep: Sendable {
        let deferred: Bool
        let configuration: ClipIngestionCoordinator.Configuration?
        let confirmedTier: UserTier?
    }

    private struct CommittedStep: Sendable {
        let result: ClipIngestionCoordinator.InboxResult
        let limitNotes: [LimitNote]
        let appliedChoices: Bool

        var outcome: ClipIngestionCoordinator.Outcome? {
            switch result {
            case .inserted(let outcome): outcome
            case .replayed(let outcome): outcome
            case .skippedOversized: nil
            }
        }
    }

    private final class StepBox<Value: Sendable>: Sendable {
        let mutex = Mutex<Value?>(nil)

        func set(_ value: Value?) {
            mutex.withLock { $0 = value }
        }

        func take() -> Value? {
            mutex.withLock { value in
                let current = value
                value = nil
                return current
            }
        }
    }

    public func drain() async throws -> SharedInboxDrainer.Report {
        let preparedBox = StepBox<PreparedStep>()
        let committedBox = StepBox<CommittedStep>()
        let bufferedSync = BufferingSyncEngine()
        let report: SharedInboxDrainer.Report
        do {
            report = try await drainer.drain(
                inbox,
                onLockChange: hooks.onLockChange,
                beforeLock: { delivery in
                    await bufferedSync.flush(to: syncEngine)
                    committedBox.set(nil)
                    preparedBox.set(await prepare(delivery))
                },
                commit: { delivery in
                    let prepared = preparedBox.take()
                    committedBox.set(nil)
                    let (disposition, committed) = try await commitInsideLock(
                        delivery, prepared: prepared, bufferedSync: bufferedSync)
                    committedBox.set(committed)
                    return disposition
                },
                afterUnlock: { delivery in
                    guard let committed = committedBox.take() else { return }
                    await finishOutsideLock(
                        delivery, committed: committed, bufferedSync: bufferedSync)
                })
        } catch {
            await bufferedSync.flush(to: syncEngine)
            throw error
        }
        await bufferedSync.flush(to: syncEngine)
        if hooks.prunesReceipts, !report.isBusy, !report.lockedByOtherProcess,
            (try? inbox.hasPendingFiles()) == false
        {
            _ = try? await store.pruneInboxReceipts(
                committedBefore: Date(timeIntervalSinceNow: -receiptLifetime))
        }
        return report
    }

    /// Retries cross-process contention with bounded backoff, summing progress
    /// so deliveries committed on earlier attempts are never lost from totals.
    public func drainRetryingContention(
        maxAttempts: Int = 4,
        baseDelay: Duration = .milliseconds(150)
    ) async throws -> SharedInboxDrainer.Report {
        var total = SharedInboxDrainer.Report()
        let attempts = max(1, maxAttempts)
        for attempt in 1...attempts {
            let report = try await drain()
            total.accumulate(report)
            guard report.lockedByOtherProcess, !report.isBusy, attempt < attempts,
                !Task.isCancelled
            else {
                return total
            }
            try? await Task.sleep(for: baseDelay * attempt)
        }
        return total
    }

    private func prepare(_ delivery: SharedInbox.Delivery) async -> PreparedStep {
        if deferHostEnrichment, Self.isImageDelivery(delivery.prepared) {
            return PreparedStep(deferred: true, configuration: nil, confirmedTier: nil)
        }
        let configuration = await configurationProvider(delivery.prepared)
        let confirmedTier =
            Self.needsTierLookup(delivery.prepared.choices)
            ? await resolveConfirmedTier() : nil
        return PreparedStep(
            deferred: false, configuration: configuration, confirmedTier: confirmedTier)
    }

    private func commitInsideLock(
        _ delivery: SharedInbox.Delivery,
        prepared: PreparedStep?,
        bufferedSync: BufferingSyncEngine
    ) async throws -> (SharedInboxDrainer.CommitDisposition, CommittedStep?) {
        if prepared?.deferred == true
            || (deferHostEnrichment && Self.isImageDelivery(delivery.prepared))
        {
            return (.deferDelivery, nil)
        }
        guard let configuration = prepared?.configuration else {
            return (.deferDelivery, nil)
        }
        let result = try await ingestionCoordinator.ingestInbox(
            delivery, configuration: configuration, store: store, syncEngine: bufferedSync)
        var limitNotes: [LimitNote] = []
        var appliedChoices = false
        switch result {
        case .inserted(let outcome):
            if let choices = delivery.prepared.choices {
                limitNotes = try await applyShareChoices(
                    choices, to: outcome.item, isNew: outcome.isNew,
                    confirmedTier: prepared?.confirmedTier, syncEngine: bufferedSync)
                appliedChoices = true
            }
        case .replayed(let outcome):
            if let outcome, let choices = delivery.prepared.choices {
                limitNotes = try await applyShareChoices(
                    choices, to: outcome.item, isNew: outcome.isNew,
                    confirmedTier: prepared?.confirmedTier, syncEngine: bufferedSync)
                appliedChoices = true
            }
        case .skippedOversized:
            break
        }
        let committed = CommittedStep(
            result: result, limitNotes: limitNotes, appliedChoices: appliedChoices)
        return (.acknowledge, committed)
    }

    private func finishOutsideLock(
        _ delivery: SharedInbox.Delivery,
        committed: CommittedStep,
        bufferedSync: BufferingSyncEngine
    ) async {
        await bufferedSync.flush(to: syncEngine)
        switch committed.result {
        case .inserted(let outcome):
            await hooks.onInserted?(outcome, delivery.prepared.capture)
            for note in committed.limitNotes {
                await hooks.onLimitNote?(note)
            }
            if committed.appliedChoices {
                await hooks.onChoicesApplied?()
            }
            await hooks.onEvent?(outcome.isNew ? .insertedNew : .insertedExisting)
        case .replayed:
            for note in committed.limitNotes {
                await hooks.onLimitNote?(note)
            }
            if committed.appliedChoices {
                await hooks.onChoicesApplied?()
            }
        case .skippedOversized:
            await hooks.onOversized?(delivery.prepared.capture)
            await hooks.onEvent?(.skippedOversized)
        }
        if let outcome = committed.outcome, let enrich = postLockEnrich {
            await enrich(outcome)
        }
    }

    private static func isImageDelivery(_ prepared: SharedInbox.PreparedCapture) -> Bool {
        if prepared.kind == .image { return true }
        if case .image = prepared.capture.payload { return true }
        return false
    }

    private static func needsTierLookup(_ choices: SharedInbox.ShareChoices?) -> Bool {
        guard let choices else { return false }
        if choices.isPinned { return true }
        let boardName = choices.newBoardName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return boardName?.isEmpty == false
    }

    private func applyShareChoices(
        _ choices: SharedInbox.ShareChoices,
        to item: ClipItem,
        isNew: Bool,
        confirmedTier: UserTier?,
        syncEngine: any SyncEngine
    ) async throws -> [LimitNote] {
        let existing = try await store.pinboards()
        let plan = ShareChoicesPlan(choices, existing: existing, item: item, isNew: isNew)
        var limitNotes: [LimitNote] = []
        if let title = plan.title {
            let outcome = await ClipEditingController().updateTitle(
                item, title: title, store: store, engine: syncEngine)
            if outcome == .failed { throw ShareChoiceError.transientFailure }
        }
        if plan.pins {
            if let note = try await applyPinChoice(
                item, confirmedTier: confirmedTier, syncEngine: syncEngine)
            {
                limitNotes.append(note)
            }
        }
        if let name = plan.newBoardName {
            if let note = try await applyNewBoardChoice(
                name, filing: item, existing: existing, confirmedTier: confirmedTier,
                syncEngine: syncEngine)
            {
                limitNotes.append(note)
            }
        }
        for board in plan.boards {
            let ok = await BoardsController().setBoardMembership(
                item, board: board, member: true, store: store, engine: syncEngine)
            if !ok { throw ShareChoiceError.transientFailure }
        }
        return limitNotes
    }

    private func applyPinChoice(
        _ item: ClipItem,
        confirmedTier: UserTier?,
        syncEngine: any SyncEngine
    ) async throws -> LimitNote? {
        let pinCount = try await store.pinnedCount()
        if !PinLimits.canPin(currentPinCount: pinCount, isPro: false), confirmedTier == nil {
            throw ShareChoiceError.entitlementUnavailable
        }
        let result = try await ClipPinning.perform(
            .pin, clipID: item.id, tier: confirmedTier ?? .free, store: store)
        switch result {
        case .pinned:
            await syncEngine.enqueue([item])
            return nil
        case .freeLimitReached:
            return .pinLimitReached
        case .alreadyPinned, .alreadyUnpinned, .unpinned, .clipUnavailable:
            return nil
        }
    }

    private func applyNewBoardChoice(
        _ name: String,
        filing item: ClipItem,
        existing: [Pinboard],
        confirmedTier: UserTier?,
        syncEngine: any SyncEngine
    ) async throws -> LimitNote? {
        let userBoardCount = existing.filter { !$0.isSystem }.count
        if !PinLimits.canCreatePinboard(currentBoardCount: userBoardCount, isPro: false),
            confirmedTier == nil
        {
            throw ShareChoiceError.entitlementUnavailable
        }
        let outcome = await BoardsController().createBoard(
            name: name, filing: item, store: store, engine: syncEngine,
            isPro: confirmedTier == .pro,
            onFreeLimit: {},
            onAssigned: {})
        switch outcome {
        case .created(_, filedClip: true), .noName:
            return nil
        case .blocked:
            return .boardLimitReached
        case .created(_, filedClip: false), .failed:
            throw ShareChoiceError.transientFailure
        }
    }
}

private final class BufferingSyncEngine: SyncEngine {
    enum Operation: Sendable {
        case enqueueItems([ClipItem])
        case enqueueDeletion([UUID])
        case enqueueBoards([Pinboard])
        case enqueueBoardDeletion([UUID])
    }

    private let operations = Mutex<[Operation]>([])

    func start() async throws {}
    func stop() async {}

    func enqueue(_ items: [ClipItem]) async {
        operations.withLock { $0.append(.enqueueItems(items)) }
    }

    func enqueueDeletion(ids: [UUID]) async {
        operations.withLock { $0.append(.enqueueDeletion(ids)) }
    }

    func enqueue(boards: [Pinboard]) async {
        operations.withLock { $0.append(.enqueueBoards(boards)) }
    }

    func enqueueBoardDeletion(ids: [UUID]) async {
        operations.withLock { $0.append(.enqueueBoardDeletion(ids)) }
    }

    func flush(to target: any SyncEngine) async {
        let pending = operations.withLock { current -> [Operation] in
            let copy = current
            current.removeAll()
            return copy
        }
        for operation in pending {
            switch operation {
            case .enqueueItems(let items):
                await target.enqueue(items)
            case .enqueueDeletion(let ids):
                await target.enqueueDeletion(ids: ids)
            case .enqueueBoards(let boards):
                await target.enqueue(boards: boards)
            case .enqueueBoardDeletion(let ids):
                await target.enqueueBoardDeletion(ids: ids)
            }
        }
    }
}
