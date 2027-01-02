import ClipboardCore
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
    public func ingestInbox(
        _ delivery: SharedInbox.Delivery,
        configuration: Configuration,
        store: any InboxClipIngesting,
        syncEngine: any SyncEngine
    ) async throws -> InboxResult {
        do {
            let outcome = try await ingest(
                delivery.prepared.capture, configuration: configuration,
                store: ReceiptStore(store: store, deliveryID: delivery.id), syncEngine: syncEngine)
            return .inserted(outcome)
        } catch let oversized as OversizedCapture {
            // A delivery committed before the cap existed replays; it is not a size skip.
            guard try await store.hasInboxDelivery(id: delivery.id) else {
                return .skippedOversized(oversized)
            }
            return try await replay(
                delivery, configuration: configuration, store: store, syncEngine: syncEngine)
        } catch ReceiptStore.Replay.alreadyCommitted {
            return try await replay(
                delivery, configuration: configuration, store: store, syncEngine: syncEngine)
        }
    }

    /// Stores the waiting captures so the keyboard, a widget or an intent can show
    /// them before the app opens; returns how many were new to the store. Each
    /// file stays for the app's drain, which finds the receipt and only then
    /// applies the share sheet's choices, enriches, syncs and removes it. A clip
    /// that is already gone needs none of that, so its file goes now.
    @discardableResult
    public func landPending(
        from inbox: SharedInbox, maxFileBytes: Int = .max, configuration: Configuration,
        store: any InboxClipIngesting & PrivateActivityReceiptStoring
    ) async throws -> Int {
        var landed = 0
        try await inbox.visitPending(maxFileBytes: maxFileBytes) { delivery in
            let prepared = delivery.prepared
            // A board keeps a bare token past its short life, and only the app files it.
            if prepared.kind == .jwt, let choices = prepared.choices,
                !choices.boardIDs.isEmpty || choices.newBoardName != nil
            {
                return
            }
            var configuration = configuration
            configuration.precomputedKind = prepared.kind
            // One failure leaves its own file for the app and never stops the rest.
            switch try? await ingestInbox(
                delivery, configuration: configuration, store: store, syncEngine: NoopSyncEngine())
            {
            case .inserted:
                landed += 1
                try? await store.recordPrivateCapture(
                    sourceAppBundleID: prepared.capture.sourceAppBundleID, count: 1,
                    at: prepared.capture.capturedAt)
            case .replayed(nil):
                try? inbox.acknowledge(delivery)
            case .replayed, .skippedOversized, nil:
                break
            }
        }
        return landed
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

private struct ReceiptStore: ClipIngesting {
    enum Replay: Error { case alreadyCommitted }
    let store: any InboxClipIngesting
    let deliveryID: String

    func insert(_ item: ClipItem, content: ClipContent?) async throws -> ClipItem {
        switch try await store.insertInboxDelivery(id: deliveryID, item: item, content: content) {
        case .inserted(let stored): return stored
        case .alreadyCommitted: throw Replay.alreadyCommitted
        }
    }
}
