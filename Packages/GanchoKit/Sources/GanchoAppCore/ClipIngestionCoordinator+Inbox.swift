import ClipboardCore
import Foundation
import GanchoKit

extension ClipIngestionCoordinator {
    public enum InboxResult: Sendable {
        case inserted(Outcome)
        /// The row may be gone after a user deletion; never recreate it.
        case replayed(Outcome?)
        /// Skipped because the payload exceeded capture size limits. Returned
        /// instead of thrown so the inbox drainer acknowledges and removes the
        /// queued file rather than retrying it forever.
        case skippedOversized(OversizedCapture)
    }

    /// A receipt replay never reinserts or bumps recency. It does retry sync
    /// scheduling and eligible enrichment before the caller acknowledges the
    /// file, closing the crash window immediately after the SQLite commit.
    /// A new item that `accepting` turns down throws and is not stored.
    public func ingestInbox(
        _ delivery: SharedInbox.Delivery,
        configuration: Configuration,
        store: any InboxClipIngesting,
        syncEngine: any SyncEngine,
        accepting: @escaping @Sendable (ClipItem) -> Bool = { _ in true }
    ) async throws -> InboxResult {
        // Before the capture is classified, and before the size cap: a delivery
        // committed before the cap existed is a replay, not a size skip.
        if try await store.hasInboxDelivery(id: delivery.id) {
            return try await replay(
                delivery, configuration: configuration, store: store, syncEngine: syncEngine)
        }
        do {
            let outcome = try await ingest(
                delivery.prepared.capture, configuration: configuration,
                store: ReceiptStore(store: store, deliveryID: delivery.id, accepting: accepting),
                syncEngine: syncEngine)
            return .inserted(outcome)
        } catch let oversized as OversizedCapture {
            return .skippedOversized(oversized)
        } catch ReceiptStore.Replay.alreadyCommitted {
            return try await replay(
                delivery, configuration: configuration, store: store, syncEngine: syncEngine)
        }
    }

    public struct Landing: Sendable, Equatable {
        public var landed = 0
        /// Stored earlier, perhaps by another process; the app has yet to finish them.
        public var alreadyStored = 0

        public init(landed: Int = 0, alreadyStored: Int = 0) {
            self.landed = landed
            self.alreadyStored = alreadyStored
        }
    }

    /// Stores waiting captures so the keyboard, a widget or an intent can show them
    /// before the app opens. Files stay for the app's drain, which finds the
    /// receipt, applies the share sheet's choices, enriches, syncs and removes them.
    ///
    /// Sensitive and masked items stay sealed: stored here, they could expire
    /// before the person ever opens the app. Landing text takes about ten times its
    /// file size in memory and a widget gets 30 MB, hence the small file limit.
    /// Cancelling or running out of time keeps what already landed.
    @discardableResult
    public func landPending(
        from inbox: SharedInbox, maxFileBytes: Int = 256 * 1024,
        timeBudget: Duration = .seconds(2), configuration: Configuration,
        store: any InboxClipIngesting
    ) async -> Landing {
        var result = Landing()
        let deadline = ContinuousClock.now + timeBudget
        for url in (try? inbox.pendingFiles(maxFileBytes: maxFileBytes)) ?? [] {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
            guard let file = inbox.load(url),
                let isStored = try? await store.hasInboxDelivery(id: file.id)
            else { continue }
            guard !isStored else {
                result.alreadyStored += 1
                continue
            }
            guard let delivery = inbox.open(file) else { continue }
            // A failure leaves its own file for the app and never stops the rest.
            switch try? await ingestInbox(
                delivery, configuration: configuration.classified(as: delivery.prepared.kind),
                store: store, syncEngine: NoopSyncEngine(),
                accepting: { !ClipSafePresentation.requiresMasking($0) })
            {
            case .inserted: result.landed += 1
            case .replayed: result.alreadyStored += 1
            case .skippedOversized, nil: break
            }
        }
        return result
    }

    public struct SensitiveClear: Sendable, Equatable {
        public var removed = 0
        /// Files that could hold a secret but could not be read, or that would merge
        /// into a copy saved as plain text, which the person may have kept on purpose.
        public var unchecked = 0

        public init() {}
    }

    /// Discards the sensitive items still waiting in the inbox without ever storing
    /// them. Each leaves a receipt first, which stops an app drain that already
    /// read the file from bringing it back.
    public func discardSensitive(
        in inbox: SharedInbox, configuration: Configuration, store: any InboxClipIngesting
    ) async throws -> SensitiveClear {
        var result = SensitiveClear()
        for url in try inbox.pendingFiles() {
            try Task.checkCancellation()
            guard let file = inbox.load(url) else {
                // Gone means the app just finished it.
                if FileManager.default.fileExists(atPath: url.path) { result.unchecked += 1 }
                continue
            }
            do {
                if try await !store.hasInboxDelivery(id: file.id) {
                    guard let delivery = inbox.open(file) else { throw InboxRefusal.unusable }
                    _ = try await ingest(
                        delivery.prepared.capture,
                        configuration: configuration.classified(as: delivery.prepared.kind),
                        store: DiscardingStore(store: store, deliveryID: file.id),
                        syncEngine: NoopSyncEngine())
                    result.removed += 1
                }
                if try await store.itemForInboxDelivery(id: file.id) == nil {
                    try? inbox.remove(url, id: file.id)
                }
            } catch InboxRefusal.unwanted {
                continue
            } catch {
                result.unchecked += 1
            }
        }
        return result
    }

    private func replay(
        _ delivery: SharedInbox.Delivery, configuration: Configuration,
        store: any InboxClipIngesting, syncEngine: any SyncEngine
    ) async throws -> InboxResult {
        guard let item = try await store.itemForInboxDelivery(id: delivery.id) else {
            return .replayed(nil)
        }
        await syncEngine.enqueue([item])
        return .replayed(
            replayOutcome(
                for: item, capture: delivery.prepared.capture, configuration: configuration))
    }
}

extension ClipIngestionCoordinator.Configuration {
    fileprivate func classified(as kind: ClipContentKind?) -> Self {
        var copy = self
        copy.precomputedKind = kind
        return copy
    }
}

enum InboxRefusal: Error {
    case unwanted
    case unusable
}

private struct DiscardingStore: ClipIngesting {
    let store: any InboxClipIngesting
    let deliveryID: String

    func insert(_ item: ClipItem, content: ClipContent?) async throws -> ClipItem {
        guard item.isSensitive else { throw InboxRefusal.unwanted }
        guard try await store.discardInboxDelivery(id: deliveryID, of: item) else {
            throw InboxRefusal.unusable
        }
        return item
    }
}

private struct ReceiptStore: ClipIngesting {
    enum Replay: Error { case alreadyCommitted }
    let store: any InboxClipIngesting
    let deliveryID: String
    let accepting: @Sendable (ClipItem) -> Bool

    func insert(_ item: ClipItem, content: ClipContent?) async throws -> ClipItem {
        guard accepting(item) else { throw InboxRefusal.unwanted }
        switch try await store.insertInboxDelivery(id: deliveryID, item: item, content: content) {
        case .inserted(let stored): return stored
        case .alreadyCommitted: throw Replay.alreadyCommitted
        }
    }
}
