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
        public var onLockChange: (@Sendable (Bool) -> Void)?
        public var prunesReceipts: Bool

        public init(
            onEvent: (@Sendable (Event) async -> Void)? = nil,
            onInserted:
                (@Sendable (ClipIngestionCoordinator.Outcome, PasteboardCapture) async -> Void)? =
                nil,
            onOversized: (@Sendable (PasteboardCapture) async -> Void)? = nil,
            onLimitNote: (@Sendable (LimitNote) async -> Void)? = nil,
            onLockChange: (@Sendable (Bool) -> Void)? = nil,
            prunesReceipts: Bool = false
        ) {
            self.onEvent = onEvent
            self.onInserted = onInserted
            self.onOversized = onOversized
            self.onLimitNote = onLimitNote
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

    private final class PendingOutcomeBox: Sendable {
        let mutex = Mutex<ClipIngestionCoordinator.Outcome?>(nil)

        func set(_ outcome: ClipIngestionCoordinator.Outcome?) {
            mutex.withLock { $0 = outcome }
        }

        func take() -> ClipIngestionCoordinator.Outcome? {
            mutex.withLock { value in
                let current = value
                value = nil
                return current
            }
        }
    }

    public func drain() async throws -> SharedInboxDrainer.Report {
        let pendingOutcome = PendingOutcomeBox()
        let afterUnlock: (@Sendable (SharedInbox.Delivery) async -> Void)?
        if let enrich = postLockEnrich {
            afterUnlock = { _ in
                guard let outcome = pendingOutcome.take() else { return }
                await enrich(outcome)
            }
        } else {
            afterUnlock = nil
        }
        let report = try await drainer.drain(
            inbox,
            onLockChange: hooks.onLockChange,
            commit: { delivery in
                pendingOutcome.set(nil)
                let (disposition, outcome) = try await process(delivery)
                if let outcome {
                    pendingOutcome.set(outcome)
                }
                return disposition
            },
            afterUnlock: afterUnlock)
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

    private func process(
        _ delivery: SharedInbox.Delivery
    ) async throws -> (SharedInboxDrainer.CommitDisposition, ClipIngestionCoordinator.Outcome?) {
        if deferHostEnrichment, Self.isImageDelivery(delivery.prepared) {
            return (.deferDelivery, nil)
        }
        let configuration = await configurationProvider(delivery.prepared)
        let result = try await ingestionCoordinator.ingestInbox(
            delivery, configuration: configuration, store: store, syncEngine: syncEngine)
        switch result {
        case .inserted(let outcome):
            await hooks.onInserted?(outcome, delivery.prepared.capture)
            if let choices = delivery.prepared.choices {
                try await applyShareChoices(choices, to: outcome.item, isNew: outcome.isNew)
            }
            await hooks.onEvent?(outcome.isNew ? .insertedNew : .insertedExisting)
            return (.acknowledge, outcome)
        case .replayed(let outcome):
            if let outcome, let choices = delivery.prepared.choices {
                try await applyShareChoices(choices, to: outcome.item, isNew: outcome.isNew)
            }
            return (.acknowledge, outcome)
        case .skippedOversized:
            await hooks.onOversized?(delivery.prepared.capture)
            await hooks.onEvent?(.skippedOversized)
            return (.acknowledge, nil)
        }
    }

    private static func isImageDelivery(_ prepared: SharedInbox.PreparedCapture) -> Bool {
        if prepared.kind == .image { return true }
        if case .image = prepared.capture.payload { return true }
        return false
    }

    private func applyShareChoices(
        _ choices: SharedInbox.ShareChoices, to item: ClipItem, isNew: Bool
    ) async throws {
        let existing = try await store.pinboards()
        let plan = ShareChoicesPlan(choices, existing: existing, item: item, isNew: isNew)
        var confirmedTier: UserTier?
        if plan.pins || plan.newBoardName != nil {
            confirmedTier = await resolveConfirmedTier()
        }
        if let title = plan.title {
            let outcome = await ClipEditingController().updateTitle(
                item, title: title, store: store, engine: syncEngine)
            if outcome == .failed { throw ShareChoiceError.transientFailure }
        }
        if plan.pins {
            try await applyPinChoice(item, confirmedTier: confirmedTier)
        }
        if let name = plan.newBoardName {
            try await applyNewBoardChoice(
                name, filing: item, existing: existing, confirmedTier: confirmedTier)
        }
        for board in plan.boards {
            let ok = await BoardsController().setBoardMembership(
                item, board: board, member: true, store: store, engine: syncEngine)
            if !ok { throw ShareChoiceError.transientFailure }
        }
    }

    private func applyPinChoice(_ item: ClipItem, confirmedTier: UserTier?) async throws {
        let pinCount = try await store.pinnedCount()
        if !PinLimits.canPin(currentPinCount: pinCount, isPro: false), confirmedTier == nil {
            throw ShareChoiceError.entitlementUnavailable
        }
        let result = try await ClipPinning.perform(
            .pin, clipID: item.id, tier: confirmedTier ?? .free, store: store)
        switch result {
        case .pinned:
            await syncEngine.enqueue([item])
        case .freeLimitReached:
            await hooks.onLimitNote?(.pinLimitReached)
        case .alreadyPinned, .alreadyUnpinned, .unpinned, .clipUnavailable:
            break
        }
    }

    private func applyNewBoardChoice(
        _ name: String,
        filing item: ClipItem,
        existing: [Pinboard],
        confirmedTier: UserTier?
    ) async throws {
        let userBoardCount = existing.filter { !$0.isSystem }.count
        if !PinLimits.canCreatePinboard(currentBoardCount: userBoardCount, isPro: false),
            confirmedTier == nil
        {
            throw ShareChoiceError.entitlementUnavailable
        }
        let hitLimit = Mutex(false)
        let outcome = await BoardsController().createBoard(
            name: name, filing: item, store: store, engine: syncEngine,
            isPro: confirmedTier == .pro,
            onFreeLimit: { hitLimit.withLock { $0 = true } },
            onAssigned: {})
        switch outcome {
        case .created(_, filedClip: true), .noName:
            break
        case .blocked:
            await hooks.onLimitNote?(.boardLimitReached)
        case .created(_, filedClip: false), .failed:
            throw ShareChoiceError.transientFailure
        }
    }
}
