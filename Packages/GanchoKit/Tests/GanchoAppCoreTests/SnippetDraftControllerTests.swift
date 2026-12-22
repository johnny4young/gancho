import Foundation
import GRDB
@_spi(GanchoInternal) import GanchoKit
import Testing

@testable import GanchoAppCore

private actor EnqueueSpy: SyncEngine {
    private(set) var enqueued: [[UUID]] = []

    func start() async throws {}
    func stop() async {}
    func enqueue(_ items: [ClipItem]) async { enqueued.append(items.map(\.id)) }
    func enqueueDeletion(ids _: [UUID]) async {}
    func enqueue(boards _: [Pinboard]) async {}
    func enqueueBoardDeletion(ids _: [UUID]) async {}
}

@Suite("Snippet draft controller — write, then sync")
struct SnippetDraftControllerTests {
    private func makeStore() throws -> GRDBClipboardStore {
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(),
            blobs: BlobStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("snippet-draft-\(UUID().uuidString)")))
        try store.migrate()
        return store
    }

    @Test("A saved draft is written, then enqueued for sync")
    func savedDraftIsEnqueued() async throws {
        let store = try makeStore()
        let engine = EnqueueSpy()
        let snippet = try await store.saveSnippet(title: "Before", text: "Before")

        let saved = try await SnippetDraftController().save(
            id: snippet.id, fields: .init(title: "After", keyword: "", body: "After"),
            store: store, engine: engine)

        #expect(saved)
        #expect(try await store.content(for: snippet.id) == .text("After"))
        #expect(await engine.enqueued == [[snippet.id]])
    }

    @Test("A draft whose snippet is gone writes and enqueues nothing")
    func missingSnippetIsNotEnqueued() async throws {
        let store = try makeStore()
        let engine = EnqueueSpy()
        let snippet = try await store.saveSnippet(title: "Gone", text: "Gone")
        try await store.delete(id: snippet.id)

        let saved = try await SnippetDraftController().save(
            id: snippet.id, fields: .init(title: "Late", keyword: "", body: "Late"),
            store: store, engine: engine)

        #expect(!saved)
        #expect(await engine.enqueued.isEmpty)
    }

    @Test("A recovered snippet is inserted, then enqueued for sync")
    func recoveredSnippetIsEnqueued() async throws {
        let store = try makeStore()
        let engine = EnqueueSpy()
        let prepared = try SnippetDraftRecovery.prepare(
            .init(title: "Recovered", body: "body"), sensitiveLifetime: 600,
            detectSecrets: true, fallbackTitle: "Recovered")

        let recovered = try await SnippetDraftController().saveRecovered(
            item: prepared.item, text: prepared.text, keyword: nil, isPro: true,
            store: store, engine: engine)

        #expect(try await store.snippets().map(\.id) == [recovered.id])
        #expect(await engine.enqueued == [[recovered.id]])
    }

    @Test("Saving and recovering persist isLiteralText")
    func literalTextRoundTripsThroughController() async throws {
        let store = try makeStore()
        let engine = EnqueueSpy()
        let prepared = try SnippetDraftRecovery.prepare(
            .init(title: "Literal", body: "Hello {name}", isLiteralText: true),
            sensitiveLifetime: 600, detectSecrets: false, fallbackTitle: "Literal")

        let recovered = try await SnippetDraftController().saveRecovered(
            item: prepared.item, text: prepared.text, keyword: "lit", isPro: true,
            store: store, engine: engine)
        #expect(recovered.isLiteralText)
        #expect(try await store.item(id: recovered.id)?.isLiteralText == true)

        let saved = try await SnippetDraftController().save(
            id: recovered.id,
            fields: .init(
                title: "Literal", keyword: "lit", body: "Hello {name}", isLiteralText: false),
            store: store, engine: engine)
        #expect(saved)
        #expect(try await store.item(id: recovered.id)?.isLiteralText == false)
    }

    @Test("Overlapping save + toggle coalesces through SnippetDraftController and stops on error")
    func concurrentCoalescingAndFailureStop() async throws {
        let id = UUID()
        let doubleStore = BlockingSnippetDraftStore(id: id)
        let engine = EnqueueSpy()
        let controller = SnippetDraftController()
        var queue = SnippetDraftSaveQueue()
        var draft = SnippetDraft(
            snippetID: id,
            stored: .init(title: "T", keyword: "", body: "initial", isLiteralText: false))

        draft.edited.body = "edited"
        let startedFirst = queue.enqueue(isSaving: false, draft: draft)
        #expect(startedFirst)
        let firstFields = draft.edited
        let firstTask = Task {
            try await controller.save(
                id: id, fields: firstFields, store: doubleStore, engine: engine)
        }
        await doubleStore.waitUntilFirstWriteStarted()

        // Toggle arrives while first save is blocked.
        draft.edited.isLiteralText = true
        let startedOverlap = queue.enqueue(isSaving: true, draft: draft)
        #expect(!startedOverlap)
        await doubleStore.releaseWrites()
        let firstSucceeded = try await firstTask.value
        #expect(firstSucceeded)
        draft.markSaved(snippetID: id, firstFields)

        // Queue requests exactly one follow-up save with the toggled flag.
        let needsFollowUp = queue.complete(succeeded: firstSucceeded, snippetID: id, draft: draft)
        #expect(needsFollowUp)
        let startedSecond = queue.enqueue(isSaving: false, draft: draft)
        #expect(startedSecond)
        let secondFields = draft.edited
        let secondSucceeded = try await controller.save(
            id: id, fields: secondFields, store: doubleStore, engine: engine)
        #expect(secondSucceeded)
        draft.markSaved(snippetID: id, secondFields)
        let needsThird = queue.complete(succeeded: secondSucceeded, snippetID: id, draft: draft)
        #expect(!needsThird)
        #expect(await doubleStore.writes == [firstFields, secondFields])
    }
}

private actor BlockingSnippetDraftStore: SnippetDraftStoring, ClipReading {
    let id: UUID
    private(set) var writes: [SnippetDraft.Fields] = []
    private var started = false
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false

    init(id: UUID) { self.id = id }

    func waitUntilFirstWriteStarted() async {
        if started { return }
        await withCheckedContinuation { startedWaiter = $0 }
    }

    func releaseWrites() {
        released = true
        gate?.resume()
        gate = nil
    }

    func updateSnippetDraft(
        id _: UUID, title: String, text: String, keyword: String?, isLiteralText: Bool
    ) async throws -> Bool {
        if !started {
            started = true
            startedWaiter?.resume()
            startedWaiter = nil
            if !released {
                await withCheckedContinuation { gate = $0 }
            }
        }
        writes.append(
            SnippetDraft.Fields(
                title: title, keyword: keyword ?? "", body: text, isLiteralText: isLiteralText))
        return true
    }

    func saveRecoveredSnippet(
        item: ClipItem, text _: String, keyword _: String?, isPro _: Bool
    ) async throws -> ClipItem {
        item
    }

    func items(offset _: Int, limit _: Int) async throws -> [ClipItem] { [] }
    func items(ids _: [UUID]) async throws -> [ClipItem] { [] }
    func recentForBrowse(offset _: Int, limit _: Int) async throws -> [ClipItem] { [] }
    func item(id: UUID) async throws -> ClipItem? {
        id == self.id ? ClipItem(id: id, preview: "p") : nil
    }
    func content(for _: UUID) async throws -> ClipContent? { nil }
    func thumbnailData(for _: UUID) async throws -> Data? { nil }
    func search(_: ClipSearchQuery, limit _: Int) async throws -> [ClipItem] { [] }
    func count() async throws -> Int { 0 }
}
