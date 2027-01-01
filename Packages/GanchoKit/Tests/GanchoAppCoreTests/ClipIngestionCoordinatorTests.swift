import ClipboardCore
import Foundation
import GanchoKit
import Synchronization
import Testing

@testable import GanchoAppCore

private enum IngestionStoreError: Error {
    case unavailable
}

private actor IngestionStoreSpy: ContentBoundTitleStoring, ClipIngesting, ClipEnriching {
    var returnedItem: ClipItem?
    var failsInsert = false
    private(set) var insertedItem: ClipItem?
    private(set) var insertedContent: ClipContent?
    private(set) var titleWrites = 0
    private(set) var extractedTextWrites = 0
    private(set) var embeddingWrites = 0

    func insert(_ item: ClipItem, content: ClipContent?) async throws -> ClipItem {
        guard !failsInsert else { throw IngestionStoreError.unavailable }
        insertedItem = item
        insertedContent = content
        return returnedItem ?? item
    }

    func updateTitle(id: UUID, title: String) async throws { titleWrites += 1 }
    func updateTitleIfEmpty(id: UUID, title: String) async throws -> Bool {
        titleWrites += 1
        return true
    }
    func updateTitleIfEmptyAndCurrent(
        id: UUID, title: String, expectedText: String
    ) async throws -> Bool {
        try await updateTitleIfEmpty(id: id, title: title)
    }
    func attachExtractedText(id: UUID, text: String) async throws {
        extractedTextWrites += 1
    }
    func updateClipText(id: UUID, text: String) async throws {}
    func saveEmbedding(clipID: UUID, vector: [Float]) async throws {
        embeddingWrites += 1
    }
}

private actor IngestionSyncSpy: SyncEngine {
    private(set) var enqueuedItems: [[ClipItem]] = []
    /// Set by the test before the call so `enqueue` can record whether the
    /// insert milestone had already fired by the time sync work began.
    var milestone: InsertMilestone?

    func start() async throws {}
    func stop() async {}
    func enqueue(_ items: [ClipItem]) async {
        milestone?.noteEnqueueStarted()
        enqueuedItems.append(items)
    }
    func enqueueDeletion(ids: [UUID]) async {}
    func enqueue(boards: [Pinboard]) async {}
    func enqueueBoardDeletion(ids: [UUID]) async {}

    func use(_ milestone: InsertMilestone) { self.milestone = milestone }
}

/// Records the `didFinishInsert` callback the way a signpost bracket consumes
/// it: how many times it fired, and whether it beat the sync enqueue. The
/// shells end an OS signpost interval in this callback, and ending one twice
/// is misuse, so "exactly once" is the contract under test, not a detail.
private final class InsertMilestone: @unchecked Sendable {
    private let lock = NSLock()
    private var _fires = 0
    private var _firedBeforeEnqueue: Bool?

    var fires: Int { lock.withLock { _fires } }
    var firedBeforeEnqueue: Bool? { lock.withLock { _firedBeforeEnqueue } }

    func noteInsertFinished() { lock.withLock { _fires += 1 } }
    func noteEnqueueStarted() {
        lock.withLock { if _firedBeforeEnqueue == nil { _firedBeforeEnqueue = _fires > 0 } }
    }
}

@Suite("ClipIngestionCoordinator — shared capture workflow")
struct ClipIngestionCoordinatorTests {
    private let coordinator = ClipIngestionCoordinator()

    private func configuration(
        tier: UserTier = .free,
        precomputedKind: ClipContentKind? = nil,
        allowsFreeTitle: Bool = false,
        intelligence: IntelligencePreferences = .init(),
        sourceDeviceName: String? = nil
    ) -> ClipIngestionCoordinator.Configuration {
        .init(
            sensitiveLifetime: 600,
            precomputedKind: precomputedKind,
            tier: tier,
            intelligence: intelligence,
            allowsFreeTitle: allowsFreeTitle,
            sourceDeviceName: sourceDeviceName)
    }

    @Test("The insert milestone fires once, before any sync work")
    func insertMilestoneClosesBeforeTheEnqueue() async throws {
        // The whole point of the callback: `ingest` keeps going after the
        // durable write, and the production enqueue builds `CKSyncEngine` and
        // awaits a database write. A caller bracketing the whole call would
        // report CloudKit setup as capture latency.
        let store = IngestionStoreSpy()
        let sync = IngestionSyncSpy()
        let milestone = InsertMilestone()
        await sync.use(milestone)

        _ = try await coordinator.ingest(
            PasteboardCapture(text: "hello"),
            configuration: configuration(),
            store: store,
            syncEngine: sync,
            didFinishInsert: { milestone.noteInsertFinished() })

        #expect(milestone.fires == 1, "ending a signpost interval twice is misuse")
        #expect(
            milestone.firedBeforeEnqueue == true,
            "the milestone landed after sync work had already started")
    }

    @Test("The insert milestone fires once even when the insert throws")
    func insertMilestoneFiresOnFailure() async throws {
        // The failure path has to close the interval too, or a failed capture
        // reads as an eternal one in Instruments. The shells rely on the
        // coordinator for this rather than closing it themselves, so that a
        // future throw between the insert and the return cannot double-end it.
        let store = IngestionStoreSpy()
        await store.setFailsInsert(true)
        let sync = IngestionSyncSpy()
        let milestone = InsertMilestone()

        await #expect(throws: (any Error).self) {
            _ = try await coordinator.ingest(
                PasteboardCapture(text: "hello"),
                configuration: configuration(),
                store: store,
                syncEngine: sync,
                didFinishInsert: { milestone.noteInsertFinished() })
        }

        #expect(milestone.fires == 1)
        #expect(await sync.enqueuedItems.isEmpty, "a failed insert must not enqueue")
    }

    @Test("New capture maps, persists, and enqueues")
    func newCapture() async throws {
        let store = IngestionStoreSpy()
        let sync = IngestionSyncSpy()
        let raw = "https://example.com/path?utm_source=mail&q=1"

        let outcome = try await coordinator.ingest(
            PasteboardCapture(text: raw),
            configuration: configuration(allowsFreeTitle: true),
            store: store,
            syncEngine: sync)

        #expect(outcome.isNew)
        #expect(outcome.item.kind == .url)
        #expect(outcome.content == .text("https://example.com/path?q=1"))
        #expect(outcome.enrichment.writesTitle)
        #expect(outcome.enrichment.usesFreeTitle)
        #expect(await store.insertedContent == outcome.content)
        #expect(await sync.enqueuedItems == [[outcome.item]])
    }

    @Test("Preclassified shared-inbox kind overrides local reclassification")
    func precomputedKind() async throws {
        let store = IngestionStoreSpy()
        let sync = IngestionSyncSpy()

        let outcome = try await coordinator.ingest(
            PasteboardCapture(text: "plain words"),
            configuration: configuration(precomputedKind: .code),
            store: store,
            syncEngine: sync)

        #expect(outcome.item.kind == .code)
        #expect(outcome.content == .text("plain words"))
    }

    @Test("The configuration's device name is stamped on the persisted clip")
    func deviceProvenanceReachesTheStore() async throws {
        let store = IngestionStoreSpy()
        let sync = IngestionSyncSpy()

        _ = try await coordinator.ingest(
            PasteboardCapture(text: "stamped"),
            configuration: configuration(
                sourceDeviceName: DeviceProvenance.currentDeviceName { "  Fixture Mac \n" }),
            store: store,
            syncEngine: sync)
        #expect(await store.insertedItem?.sourceDeviceName == "Fixture Mac")

        // Without a name (a pre-stamp shell, or a platform that yields none)
        // the clip keeps NULL provenance — nothing downstream invents one.
        _ = try await coordinator.ingest(
            PasteboardCapture(text: "unstamped"),
            configuration: configuration(),
            store: store,
            syncEngine: sync)
        #expect(await store.insertedItem?.sourceDeviceName == nil)
    }

    @Test("Deduplication uses and enqueues the durable row, not the proposed ID")
    func deduplicatedCapture() async throws {
        let store = IngestionStoreSpy()
        let sync = IngestionSyncSpy()
        var existing = ClipItem(kind: .text, preview: "existing", contentHash: "same")
        existing.title = "Existing title"
        await store.setReturnedItem(existing)
        let preferences = IntelligencePreferences(
            intelligentTitles: true,
            semanticSearch: true,
            searchableScreenshots: false)

        let outcome = try await coordinator.ingest(
            PasteboardCapture(text: "same"),
            configuration: configuration(tier: .pro, intelligence: preferences),
            store: store,
            syncEngine: sync)

        #expect(!outcome.isNew)
        #expect(outcome.item.id == existing.id)
        #expect(!outcome.enrichment.plan.runs(.title))
        #expect(outcome.enrichment.plan.runs(.embedding))
        #expect(await sync.enqueuedItems == [[existing]])
    }

    @Test("A recopy is judged by the current settings, not by how its row was saved")
    func recopyIsClassifiedAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try GRDBClipboardStore(directory: root)
        func copy(
            _ text: String, detectSecrets: Bool = true, policy: SecretDetectionPolicy = .default
        ) async throws -> ClipIngestionCoordinator.Outcome {
            try await coordinator.ingest(
                PasteboardCapture(text: text),
                configuration: .init(
                    detectSecrets: detectSecrets, tier: .free,
                    intelligence: .init(secretDetection: policy)),
                store: store, syncEngine: IngestionSyncSpy())
        }
        let token = "ghp_abcdefghijklmno" + "pqrstuvwxyz0123456789"

        #expect(try await !copy(token, detectSecrets: false).copyRequiresMasking)
        let nowSecret = try await copy(token)
        #expect(!nowSecret.isNew)
        #expect(nowSecret.copyRequiresMasking)

        let other = "ghp_zyxwvutsrqponml" + "kjihgfedcba9876543210"
        #expect(try await copy(other).copyRequiresMasking)
        var allowing = SecretDetectionPolicy(exceptionKey: .random())
        allowing.allow(fullText: other)
        for recopy in [
            try await copy(other, policy: allowing), try await copy(other, detectSecrets: false)
        ] {
            #expect(!recopy.isNew)
            #expect(!recopy.copyRequiresMasking)
        }
    }

    @Test("A failed write propagates and never enqueues a phantom clip")
    func failedWrite() async {
        let store = IngestionStoreSpy()
        let sync = IngestionSyncSpy()
        await store.setFailsInsert(true)

        await #expect(throws: IngestionStoreError.self) {
            _ = try await coordinator.ingest(
                PasteboardCapture(text: "not stored"),
                configuration: configuration(),
                store: store,
                syncEngine: sync)
        }
        #expect(await sync.enqueuedItems.isEmpty)
    }

    @Test("Sensitive captures veto Pro and free-title enrichment")
    func sensitiveVeto() async throws {
        let store = IngestionStoreSpy()
        let sync = IngestionSyncSpy()
        let token = "ghp_abcdefghijklmno" + "pqrstuvwxyz0123456789"

        let outcome = try await coordinator.ingest(
            PasteboardCapture(text: token),
            configuration: configuration(tier: .pro, allowsFreeTitle: true),
            store: store,
            syncEngine: sync)

        #expect(outcome.item.isSensitive)
        #expect(outcome.enrichment.isEmpty)
        #expect(!outcome.enrichment.usesFreeTitle)
    }

    @Test("Enrichment completion enqueues once more only when sync is enabled")
    func enrichmentSync() async throws {
        let store = IngestionStoreSpy()
        let sync = IngestionSyncSpy()
        let preferences = IntelligencePreferences(
            intelligentTitles: false,
            semanticSearch: false,
            searchableScreenshots: true)
        let outcome = try await coordinator.ingest(
            PasteboardCapture(
                payload: .image(data: Data([0x00]), typeIdentifier: "public.png")),
            configuration: configuration(tier: .pro, intelligence: preferences),
            store: store,
            syncEngine: sync)

        await coordinator.enrich(
            outcome,
            store: store,
            syncEngine: nil,
            onTitleWritten: {})
        #expect(await sync.enqueuedItems.count == 1)

        await coordinator.enrich(
            outcome,
            store: store,
            syncEngine: sync,
            onTitleWritten: {})

        #expect(await sync.enqueuedItems.count == 2)
        #expect(await sync.enqueuedItems.last == [outcome.item])
    }

    @Test("Embedding-only enrichment never schedules a second sync upload")
    func embeddingOnlyDoesNotReenqueue() async throws {
        let store = IngestionStoreSpy()
        let sync = IngestionSyncSpy()
        // A text clip that already carries a title: intelligent titles are on
        // but skipped (hasTitle), leaving embedding as the only planned stage.
        await store.setReturnedItem(
            ClipItem(kind: .text, title: "already titled", preview: "body"))
        let preferences = IntelligencePreferences(
            intelligentTitles: true,
            semanticSearch: true,
            searchableScreenshots: false)
        let outcome = try await coordinator.ingest(
            PasteboardCapture(text: "body"),
            configuration: configuration(tier: .pro, intelligence: preferences),
            store: store,
            syncEngine: sync)

        // Only the embedding stage is planned, and it writes solely to the
        // local clip_embedding table.
        #expect(outcome.enrichment.plan.runs(.embedding))
        #expect(!outcome.enrichment.plan.runs(.title))
        #expect(!outcome.enrichment.writesTitle)

        await coordinator.enrich(
            outcome,
            store: store,
            syncEngine: sync,
            onTitleWritten: {})

        // The initial capture enqueue stands; the embedding-only enrichment
        // must NOT add a second upload (embeddings never sync).
        #expect(await sync.enqueuedItems == [[outcome.item]])
    }

    @Test("Oversized capture skips persistence, closes didFinishInsert, and never enqueues sync")
    func oversizedCaptureSkipsInsertAndClosesSignpost() async {
        let store = IngestionStoreSpy()
        let sync = IngestionSyncSpy()
        let coordinator = ClipIngestionCoordinator()
        var config = configuration(tier: .pro, intelligence: .init())
        config.sizeLimits = CaptureSizeLimits(
            maxTextBytes: 16, maxRichPayloadBytes: 32, maxImageBytes: 32)

        let finishCount = Mutex(0)
        do {
            _ = try await coordinator.ingest(
                PasteboardCapture(text: String(repeating: "x", count: 40)),
                configuration: config,
                store: store,
                syncEngine: sync,
                didFinishInsert: { finishCount.withLock { $0 += 1 } })
            Issue.record("expected OversizedCapture error")
        } catch let error as OversizedCapture {
            #expect(error == OversizedCapture(kind: .text, byteCount: 40, limitBytes: 16))
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        #expect(finishCount.withLock { $0 } == 1)
        #expect(await store.insertedItem == nil)
        #expect(await sync.enqueuedItems.isEmpty)
    }

    @Test("Oversized RTF degrades to its plain-text companion, on insert and on replay")
    func oversizedRichTextDegradesToPlainText() async throws {
        let store = IngestionStoreSpy()
        let sync = IngestionSyncSpy()
        let coordinator = ClipIngestionCoordinator()
        var config = configuration(tier: .pro, intelligence: .init())
        config.sizeLimits = CaptureSizeLimits(
            maxTextBytes: 32, maxRichPayloadBytes: 16, maxImageBytes: 32)
        let capture = PasteboardCapture(
            payload: .richText(rtf: Data(repeating: 0x7B, count: 64), plainText: "clean copy"))

        let outcome = try await coordinator.ingest(
            capture,
            configuration: config,
            store: store,
            syncEngine: sync)

        #expect(outcome.item.kind == .text)
        #expect(outcome.content == .text("clean copy"))
        #expect(await sync.enqueuedItems == [[outcome.item]])
        let replayed = coordinator.replayOutcome(
            for: outcome.item, capture: capture, configuration: config)
        #expect(replayed.content == .text("clean copy"))
    }
}

extension IngestionStoreSpy {
    fileprivate func setReturnedItem(_ item: ClipItem) { returnedItem = item }
    fileprivate func setFailsInsert(_ fails: Bool) { failsInsert = fails }
}
