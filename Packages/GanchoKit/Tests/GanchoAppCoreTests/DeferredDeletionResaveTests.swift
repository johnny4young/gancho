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
        let item = try await store.insert(
            ClipItem(
                createdAt: .now.addingTimeInterval(3_600), preview: "fast clock",
                contentHash: "fast-clock"),
            content: .text("fast clock"))
        beginDeletion(of: item, in: store, syncEnabled: true)

        try await store.recordUse(id: item.id, now: .now.addingTimeInterval(7_200))
        await coordinator.commitPending()

        #expect(try await store.item(id: item.id) == nil)
        #expect(await engine.deleted == [item.id])
    }

    @Test("The in-memory store keeps a clip saved again too")
    func inMemoryStoreKeepsAResavedClip() async throws {
        let store = InMemoryClipboardStore()
        let item = try await store.insert(
            ClipItem(createdAt: .now, preview: "a", contentHash: "a"), content: nil)

        #expect(
            try await store.delete(
                id: item.id, unlessSavedAfter: item.createdAt.addingTimeInterval(-1)) == false)
        #expect(try await store.delete(id: item.id, unlessSavedAfter: item.createdAt))
        #expect(try await store.count() == 0)
    }
}
