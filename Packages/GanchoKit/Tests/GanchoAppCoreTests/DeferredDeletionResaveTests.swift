import ClipboardCore
import Foundation
import GanchoKit
import Testing

@testable import GanchoAppCore

private actor DeletionRecorder: SyncEngine {
    private(set) var deleted: [UUID] = []

    func start() async throws {}
    func stop() async {}
    func enqueue(_: [ClipItem]) async {}
    func enqueueDeletion(ids: [UUID]) async { deleted += ids }
    func enqueue(boards _: [Pinboard]) async {}
    func enqueueBoardDeletion(ids _: [UUID]) async {}
}

/// A delete waits for its undo window while every other process still sees the
/// row, so what happens to the row meanwhile decides what the commit may remove.
@Suite("Deferred deletion — what happens to the row while it waits")
@MainActor
struct DeferredDeletionResaveTests {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("deferred-deletion-\(UUID())")
    private let coordinator = DeletionCoordinator(grace: .seconds(60))
    private let engine = DeletionRecorder()

    @discardableResult
    private func save(_ text: String, from process: GRDBClipboardStore) async throws -> ClipItem {
        let outcome = await IntentionalCaptureCoordinator.save(
            .captured(PasteboardCapture(text: text), changeCount: 1),
            configuration: .init(
                sensitiveLifetime: 120, tier: .free, intelligence: .init(),
                sourceDeviceName: "Synthetic device"),
            openStore: { process })
        guard case .saved(let saved) = outcome else { throw CocoaError(.fileWriteUnknown) }
        return saved.item
    }

    private func beginDeletion(
        of item: ClipItem, in store: GRDBClipboardStore, syncEnabled: Bool
    ) {
        coordinator.beginDeletion(
            [item.id], savedAt: [item.id: item.createdAt],
            performDelete: { [coordinator, engine] ids in
                _ = await ClipDeletionWorkflow().delete(
                    ids: ids, store: store, syncStore: store, engine: engine,
                    syncEnabled: syncEnabled, cutoffs: coordinator.cutoffs)
            }, didFinish: { _ in })
    }

    @Test("The same content saved by another process survives the commit", arguments: [true, false])
    func resavedClipSurvives(syncEnabled: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try GRDBClipboardStore(directory: root)
        let keyboard = try GRDBClipboardStore(directory: root)
        let item = try await save("synthetic text", from: app)
        try await Task.sleep(for: .milliseconds(5))
        beginDeletion(of: item, in: app, syncEnabled: syncEnabled)
        try await Task.sleep(for: .milliseconds(5))

        let again = try await save("synthetic text", from: keyboard)
        #expect(again.id == item.id, "the save must land on the waiting row")
        await coordinator.commitPending()

        #expect(try await app.item(id: item.id) != nil)
        #expect(await engine.deleted.isEmpty, "a kept clip must stay on the other devices too")
    }

    @Test("Using a clip meanwhile, or a creation date in the future, does not keep it")
    func onlyANewSaveKeepsTheClip() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GRDBClipboardStore(directory: root)
        let stored = try await store.insert(
            ClipItem(
                createdAt: .now.addingTimeInterval(3_600), preview: "fast clock",
                contentHash: "fast-clock"),
            content: .text("fast clock"))
        // As a list holds it: the store rounds dates to the millisecond.
        let item = try #require(try await store.item(id: stored.id))
        beginDeletion(of: item, in: store, syncEnabled: true)

        try await store.recordUse(id: item.id, now: .now.addingTimeInterval(7_200))
        await coordinator.commitPending()

        #expect(try await store.item(id: item.id) == nil)
        #expect(await engine.deleted == [item.id])
    }

    @Test("Marking a clip as a secret meanwhile does not keep it")
    func aClipMarkedSecretIsStillDeleted() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GRDBClipboardStore(directory: root)
        let item = try await save("synthetic text", from: store)
        beginDeletion(of: item, in: store, syncEnabled: true)

        // Restarts the countdown, and with it `createdAt`.
        let later = Date.now.addingTimeInterval(1)
        try #require(
            try await store.markSensitive(
                id: item.id, kind: .secret, preview: "masked",
                expiresAt: later.addingTimeInterval(600), now: later) != nil)
        await coordinator.commitPending()

        #expect(try await store.item(id: item.id) == nil)
    }

    @Test("An interrupted delete of an unconfirmed upload does not return from iCloud")
    func interruptedDeleteLeavesATombstone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "pending-deletions-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let journal = PendingDeletionJournal(defaults: defaults)
        let store = try GRDBClipboardStore(directory: root)
        // Uploaded, but the process died before the server's fields were stored.
        let item = try await save("synthetic text", from: store)
        DeletionCoordinator(grace: .seconds(60), journal: journal)
            .beginDeletion([item.id], performDelete: { _ in }, didFinish: { _ in })

        let relaunched = DeletionCoordinator(journal: journal)
        await relaunched.commitInterrupted(
            performDelete: { [engine] ids in
                _ = await ClipDeletionWorkflow().delete(
                    ids: ids, store: store, syncStore: store, engine: engine,
                    syncEnabled: SyncOptIn.enabled.allowsSync, cutoffs: relaunched.cutoffs)
            }, didFinish: { _ in })
        try await store.applyRemoteUpsert(
            item, content: .text("synthetic text"), systemFields: Data([1]))

        #expect(try await store.item(id: item.id) == nil)
    }

    @Test("The in-memory store keeps a clip saved again too")
    func inMemoryStoreKeepsAResavedClip() async throws {
        let store = InMemoryClipboardStore()
        let began = Date.now.addingTimeInterval(-30)
        let item = try await store.insert(
            ClipItem(
                createdAt: began.addingTimeInterval(-30), preview: "a", contentHash: "a"),
            content: nil)
        try await store.insert(
            ClipItem(createdAt: .now, preview: "a", contentHash: "a"), content: nil)

        #expect(try await store.delete(id: item.id, unlessSavedAfter: began) == false)
        #expect(try await store.delete(id: item.id, unlessSavedAfter: .now))
        #expect(try await store.count() == 0)
    }
}
