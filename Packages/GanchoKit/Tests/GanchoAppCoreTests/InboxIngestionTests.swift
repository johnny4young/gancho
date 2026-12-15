import Foundation
import GanchoKit
import Synchronization
import Testing

@testable import ClipboardCore
@testable import GanchoAppCore

private actor InboxSyncSpy: SyncEngine {
    private(set) var enqueued = 0
    func start() async throws {}
    func stop() async {}
    func enqueue(_ items: [ClipItem]) async { enqueued += items.count }
    func enqueueDeletion(ids: [UUID]) async {}
    func enqueue(boards: [Pinboard]) async {}
    func enqueueBoardDeletion(ids: [UUID]) async {}
}

@Suite("Inbox ingestion — durable restart and effect replay")
struct InboxIngestionTests {
    @Test("Crash between commit and ack replays receipt without sync or resurrection")
    func crashBeforeAcknowledgement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-end-to-end-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = SharedInbox(
            directory: root.appendingPathComponent("inbox"), key: Data(repeating: 0xC3, count: 32))
        try inbox.deposit(
            .init(capture: PasteboardCapture(text: "synthetic shared item"), kind: .text))
        let delivery = try #require(inbox.readPending().deliveries.first)
        let store = try GRDBClipboardStore(directory: root.appendingPathComponent("store"))
        let sync = InboxSyncSpy()
        let coordinator = ClipIngestionCoordinator()
        let configuration = ClipIngestionCoordinator.Configuration(
            tier: .free, intelligence: .init())
        let firstResult = try await coordinator.ingestInbox(
            delivery, configuration: configuration, store: store, syncEngine: sync)
        guard case .inserted(let first) = firstResult else {
            Issue.record("first delivery must insert")
            return
        }
        #expect(await sync.enqueued == 1)
        #expect(try inbox.readPending().deliveries.count == 1)
        // The process dies here, before acknowledgement. User deletion must
        // also survive a replay; a content-hash-only dedupe would resurrect it.
        try await store.delete(id: first.item.id)
        let reopened = try GRDBClipboardStore(directory: root.appendingPathComponent("store"))
        let report = try await SharedInboxDrainer().drain(inbox) { retry in
            let duplicate = try await coordinator.ingestInbox(
                retry, configuration: configuration, store: reopened, syncEngine: sync)
            guard case .replayed(nil) = duplicate else {
                Issue.record("deleted clip must not be recreated")
                return
            }
        }
        #expect(report.acknowledged == 1)
        #expect(await sync.enqueued == 1)
        #expect(try await reopened.items(offset: 0, limit: 10).isEmpty)
        #expect(try inbox.readPending().deliveries.isEmpty)
    }

    @Test("Crash immediately after receipt commit retries effects without reinsertion")
    func crashImmediatelyAfterCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-early-crash-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = SharedInbox(
            directory: root.appendingPathComponent("inbox"), key: Data(repeating: 0xC3, count: 32))
        try inbox.deposit(.init(capture: PasteboardCapture(text: "synthetic replay"), kind: .text))
        let delivery = try #require(inbox.readPending().deliveries.first)
        let store = try GRDBClipboardStore(directory: root.appendingPathComponent("store"))
        let item = ClipItem(contentHash: "synthetic-replay")
        guard
            case .inserted(let stored) = try await store.insertInboxDelivery(
                id: delivery.id, item: item, content: .text("synthetic replay"))
        else {
            Issue.record("initial transaction must insert")
            return
        }
        let before = try await store.item(id: stored.id)
        let sync = InboxSyncSpy()
        let report = try await SharedInboxDrainer().drain(inbox) { retry in
            let result = try await ClipIngestionCoordinator().ingestInbox(
                retry, configuration: .init(tier: .pro, intelligence: .init()),
                store: store, syncEngine: sync)
            guard case .replayed(let outcome?) = result else {
                Issue.record("committed row must be available for effect retry")
                return
            }
            #expect(outcome.item.id == stored.id)
            #expect(!outcome.isNew)
            #expect(!outcome.enrichment.isEmpty)
        }
        #expect(report.acknowledged == 1)
        #expect(await sync.enqueued == 1)
        #expect(try await store.item(id: stored.id) == before)
        #expect(try await store.items(offset: 0, limit: 10).count == 1)
    }

    @Test("Oversized shared inbox item is skipped and acknowledged without stalling the inbox")
    func oversizedSharedItemDrainsCleanly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-oversized-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = SharedInbox(
            directory: root.appendingPathComponent("inbox"), key: Data(repeating: 0xC3, count: 32))
        let bigText = String(repeating: "a", count: 128)
        try inbox.deposit(.init(capture: PasteboardCapture(text: bigText), kind: .text))
        try inbox.deposit(.init(capture: PasteboardCapture(text: "small"), kind: .text))

        let store = try GRDBClipboardStore(directory: root.appendingPathComponent("store"))
        let sync = InboxSyncSpy()
        let coordinator = ClipIngestionCoordinator()
        let config = ClipIngestionCoordinator.Configuration(
            tier: .pro,
            intelligence: .init(),
            sizeLimits: CaptureSizeLimits(
                maxTextBytes: 32, maxRichPayloadBytes: 64, maxImageBytes: 64))

        let counts = Mutex((skipped: 0, inserted: 0))
        let report = try await SharedInboxDrainer().drain(inbox) { delivery in
            let result = try await coordinator.ingestInbox(
                delivery, configuration: config, store: store, syncEngine: sync)
            switch result {
            case .skippedOversized(let info):
                #expect(info.kind == .text)
                #expect(info.byteCount == 128)
                #expect(info.limitBytes == 32)
                counts.withLock { $0.skipped += 1 }
            case .inserted:
                counts.withLock { $0.inserted += 1 }
            case .replayed:
                Issue.record("unexpected replay")
            }
        }
        let totals = counts.withLock { $0 }
        #expect(totals.skipped == 1)
        #expect(totals.inserted == 1)
        #expect(report.acknowledged == 2)
        #expect(report.failed == 0)
        #expect(try inbox.hasPendingFiles() == false)
        #expect(try await store.count() == 1)
        #expect(await sync.enqueued == 1)
    }

    @Test(
        "An oversized delivery committed before the cap replays, even once deleted, never as a skip"
    )
    func oversizedCommittedDeliveryReplays() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-oversized-replay-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = SharedInbox(
            directory: root.appendingPathComponent("inbox"), key: Data(repeating: 0xC3, count: 32))
        let bigText = String(repeating: "a", count: 128)
        try inbox.deposit(.init(capture: PasteboardCapture(text: bigText), kind: .text))
        let delivery = try #require(inbox.readPending().deliveries.first)
        let store = try GRDBClipboardStore(directory: root.appendingPathComponent("store"))
        guard
            case .inserted(let stored) = try await store.insertInboxDelivery(
                id: delivery.id, item: ClipItem(contentHash: "pre-cap"), content: .text(bigText))
        else {
            Issue.record("initial transaction must insert")
            return
        }
        let sync = InboxSyncSpy()
        let configuration = ClipIngestionCoordinator.Configuration(
            tier: .pro, intelligence: .init(),
            sizeLimits: CaptureSizeLimits(
                maxTextBytes: 32, maxRichPayloadBytes: 64, maxImageBytes: 64))
        let result = try await ClipIngestionCoordinator().ingestInbox(
            delivery, configuration: configuration, store: store, syncEngine: sync)
        guard case .replayed(let outcome?) = result else {
            Issue.record("a committed row must replay, got \(result)")
            return
        }
        #expect(outcome.item.id == stored.id)
        #expect(await sync.enqueued == 1)

        try await store.delete(id: stored.id)
        let afterDeletion = try await ClipIngestionCoordinator().ingestInbox(
            delivery, configuration: configuration, store: store, syncEngine: sync)
        guard case .replayed(nil) = afterDeletion else {
            Issue.record("a deleted committed row must replay as gone, got \(afterDeletion)")
            return
        }
        #expect(await sync.enqueued == 1)
    }
}
