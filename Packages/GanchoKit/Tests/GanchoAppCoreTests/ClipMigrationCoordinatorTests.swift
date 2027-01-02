import Foundation
import GanchoAppCore
import GanchoKit
import Testing

@Suite("Clip migration coordinator")
struct ClipMigrationCoordinatorTests {
    @Test("Dry run reports destination and source duplicates without writing")
    func previewCounts() async throws {
        let store = InMemoryClipboardStore()
        let existing = ClipItem(
            preview: "existing",
            contentHash: ClipItem.hash(of: "existing", kind: .text))
        _ = try await store.insert(existing, content: .text("existing"))
        let document = ClipImporter.Document(
            candidates: [
                .init(text: "existing"),
                .init(text: "fresh", title: "Fresh title", isPinned: true),
                .init(text: "fresh"),
                .init(text: "OPENAI_API_KEY=sk-abcdefghijklmnopqrstuvwxyz123456")
            ],
            unsupportedCount: 2)

        let plan = try await ClipMigrationCoordinator().preview(
            document,
            sourceName: "migration.csv",
            configuration: .init(retentionPolicy: .init(sensitiveLifetime: 60)),
            store: store)

        #expect(
            plan.preview
                == .init(
                    sourceName: "migration.csv",
                    totalCount: 6,
                    readyCount: 2,
                    duplicateCount: 2,
                    unsupportedCount: 2,
                    protectedCount: 1,
                    pinnedCount: 1,
                    reachesFreePinLimit: false))
        #expect(try await store.count() == 1)
        #expect(try await store.itemForTest(existing.id)?.lastUsedAt == nil)
    }

    @Test("Approved import is atomic, syncs new rows, and applies secret policy")
    func execute() async throws {
        let store = InMemoryClipboardStore()
        let sync = ImportSyncSpy()
        let document = ClipImporter.Document(candidates: [
            .init(text: "ordinary text", title: "Reference", isPinned: true),
            .init(text: "OPENAI_API_KEY=sk-abcdefghijklmnopqrstuvwxyz123456", isPinned: true)
        ])
        let coordinator = ClipMigrationCoordinator()
        let plan = try await coordinator.preview(
            document,
            sourceName: "migration.csv",
            configuration: .init(retentionPolicy: .init(sensitiveLifetime: 90)),
            store: store)

        let summary = try await coordinator.execute(plan, store: store, syncEngine: sync)

        #expect(
            summary
                == .init(
                    importedCount: 2,
                    skippedDuplicates: 0,
                    unsupportedCount: 0,
                    protectedCount: 1))
        #expect(await sync.enqueuedCount == 2)
        let items = try await store.items()
        let ordinary = try #require(items.first { !$0.isSensitive })
        #expect(ordinary.title == "Reference")
        #expect(ordinary.isPinned)
        let secret = try #require(items.first { $0.isSensitive })
        #expect(secret.kind == .secret)
        #expect(!secret.isPinned)
        #expect(secret.title.isEmpty)
        let lifetime = try #require(secret.expiresAt).timeIntervalSince(secret.createdAt)
        #expect(abs(lifetime - 90) < 5, "an imported secret gets the configured lifetime")
        #expect(!secret.preview.contains("sk-"))
    }

    @Test("Protected accounting follows the duplicate row that is actually approved")
    func protectedDuplicateAccounting() async throws {
        let store = InMemoryClipboardStore()
        let coordinator = ClipMigrationCoordinator()
        let document = ClipImporter.Document(candidates: [
            .init(text: "shared text", title: "Reference", isPinned: true),
            .init(
                text: "shared text",
                title: "OPENAI_API_KEY=sk-abcdefghijklmnopqrstuvwxyz123456",
                isPinned: true)
        ])

        let plan = try await coordinator.preview(
            document,
            sourceName: "migration.csv",
            configuration: .init(retentionPolicy: .init(sensitiveLifetime: 90)),
            store: store)

        #expect(plan.preview.readyCount == 1)
        #expect(plan.preview.duplicateCount == 1)
        #expect(plan.preview.protectedCount == 0)

        let summary = try await coordinator.execute(
            plan,
            store: store,
            syncEngine: ImportSyncSpy())
        #expect(summary.protectedCount == 0)
        let imported = try #require(await store.items().first)
        #expect(imported.title == "Reference")
        #expect(imported.isPinned)
        #expect(!imported.isSensitive)
    }

    @Test("An imported bare JWT stays masked without receiving the 30-minute capture expiry")
    func importedBareJWTHasNoCaptureExpiry() async throws {
        func base64URL(_ text: String) -> String {
            Data(text.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let jwt = [
            base64URL(#"{"alg":"HS256","typ":"JWT"}"#),
            base64URL(#"{"sub":"1234567890","name":"Test User"}"#),
            base64URL("synthetic-test-signature")
        ].joined(separator: ".")
        let store = InMemoryClipboardStore()
        let coordinator = ClipMigrationCoordinator()
        let document = ClipImporter.Document(candidates: [.init(text: jwt)])

        let plan = try await coordinator.preview(
            document, sourceName: "migration.csv",
            configuration: .init(retentionPolicy: .init(sensitiveLifetime: 90)), store: store)
        _ = try await coordinator.execute(plan, store: store, syncEngine: ImportSyncSpy())

        let imported = try #require(await store.items().first)
        #expect(imported.kind == .jwt)
        #expect(!imported.isSensitive)
        #expect(imported.expiresAt == nil)
        #expect(imported.preview.hasPrefix("●●●●"))
    }

    @Test("A secret in source metadata does not shorten ordinary content retention")
    func sensitiveTitleProtectsMetadataOnly() async throws {
        let store = InMemoryClipboardStore()
        let coordinator = ClipMigrationCoordinator()
        let document = ClipImporter.Document(candidates: [
            .init(
                text: "ordinary text",
                title: "OPENAI_API_KEY=sk-abcdefghijklmnopqrstuvwxyz123456",
                isPinned: true)
        ])

        let plan = try await coordinator.preview(
            document,
            sourceName: "migration.csv",
            configuration: .init(retentionPolicy: .init(sensitiveLifetime: 90)),
            store: store)

        #expect(plan.preview.protectedCount == 1)
        let summary = try await coordinator.execute(
            plan,
            store: store,
            syncEngine: ImportSyncSpy())
        #expect(summary.protectedCount == 1)
        let imported = try #require(await store.items().first)
        #expect(imported.title.isEmpty)
        #expect(!imported.isPinned)
        #expect(!imported.isSensitive)
        #expect(imported.kind == .text)
        #expect(imported.expiresAt == nil)
        #expect(imported.preview == "ordinary text")
    }

    @Test("A cancelled batch leaves the destination unchanged")
    func cancellationRollsBack() async throws {
        let store = InMemoryClipboardStore()
        let gate = MigrationCancellationGate()
        let record = ClipImportBatchItem(
            item: ClipItem(
                preview: "candidate",
                contentHash: ClipItem.hash(of: "candidate", kind: .text)),
            text: "candidate")
        let task = Task {
            await gate.wait()
            return try await store.importTextBatch([record])
        }
        await gate.waitUntilBlocked()
        task.cancel()
        await gate.open()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(try await store.count() == 0)
    }

    @Test("Cancelling a CSV load stops before decoding")
    func csvLoadCancellation() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cancelled-\(UUID().uuidString).csv")
        try Data("text\nnot imported".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = MigrationCancellationGate()
        let task = Task {
            await gate.wait()
            return try await ClipMigrationCoordinator().load(.csv(url))
        }
        await gate.waitUntilBlocked()
        task.cancel()
        await gate.open()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("Copy dates survive import unless the next cleanup would remove the clip")
    func copyDatesStayInsideHistoryWindows() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("migration-dates-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBClipboardStore(directory: dir)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func daysAgo(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
        let document = ClipImporter.Document(candidates: [
            .init(text: "old pin", isPinned: true, copiedAt: daysAgo(900)),
            .init(text: "recent", copiedAt: daysAgo(5)),
            .init(text: "past Free history", copiedAt: daysAgo(400)),
            .init(text: "older still", copiedAt: daysAgo(500))
        ])
        let coordinator = ClipMigrationCoordinator()

        for (window, keepsDates) in [(RetentionPolicy.Window.never, true), (.month, false)] {
            let store = InMemoryClipboardStore()
            let plan = try await coordinator.preview(
                document, sourceName: "Storage.sqlite",
                configuration: .init(retentionPolicy: .init(global: window), tier: .pro),
                store: store, now: now)
            _ = try await coordinator.execute(plan, store: store, syncEngine: ImportSyncSpy())
            let oldest = try #require(await store.items().first { $0.preview == "older still" })
            #expect((oldest.createdAt == daysAgo(500)) == keepsDates)
        }

        let plan = try await coordinator.preview(
            document, sourceName: "Storage.sqlite",
            configuration: .init(retentionPolicy: .init(global: .never), tier: .free),
            store: store, now: now)
        _ = try await coordinator.execute(plan, store: store, syncEngine: ImportSyncSpy())
        let archived = try await TierEnforcement(store: store).enforce(tier: .free, now: now)
        #expect(archived.archived == 0)

        let items = try await store.items()
        #expect(items.map(\.preview) == ["old pin", "past Free history", "older still", "recent"])
        #expect(items.first?.createdAt == daysAgo(900))
        #expect(items.last?.createdAt == daysAgo(5))
    }

    @Test("A new install keeps imported copy dates and clips older than 30 days")
    func freshInstallImportKeepsOlderClips() async throws {
        let suite = "com.johnny4young.gancho.tests.migration.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        RetentionPolicy.bootstrapIfNeeded(in: defaults, storeDirectory: nil)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("migration-fresh-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBClipboardStore(directory: dir)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let copied = now.addingTimeInterval(-200 * 86_400)
        let coordinator = ClipMigrationCoordinator()

        let plan = try await coordinator.preview(
            .init(candidates: [.init(text: "old note", copiedAt: copied)]),
            sourceName: "Storage.sqlite",
            configuration: .init(
                retentionPolicy: RetentionPolicy.effectivePolicyForRestore(in: defaults)),
            store: store, now: now)
        _ = try await RetentionPolicy.withRestorePolicy(
            in: defaults, syncIsOn: { false },
            { _ in
                try await coordinator.execute(plan, store: store, syncEngine: ImportSyncSpy())
            })
        let purge = try await RetentionEngine(store: store).runPurge(
            policy: RetentionPolicy.load(from: defaults), now: now)
        #expect(purge.totalRowsPurged == 0)
        #expect(try await store.items().map(\.createdAt) == [copied])
    }

    @Test("Protected rows ignore the source copy date, so secrets keep their full lifetime")
    func protectedRowsIgnoreCopyDate() async throws {
        let store = InMemoryClipboardStore()
        let secret = "OPENAI_API_KEY=sk-abcdefghijkl" + "mnopqrstuvwxyz123456"
        let historical = Date.now.addingTimeInterval(-10 * 86_400)
        let plan = try await ClipMigrationCoordinator().preview(
            ClipImporter.Document(candidates: [
                .init(text: secret, isPinned: true, copiedAt: historical),
                .init(text: "ordinary", title: secret, isPinned: true, copiedAt: historical)
            ]),
            sourceName: "Storage.sqlite", configuration: .init(), store: store)
        _ = try await ClipMigrationCoordinator().execute(
            plan, store: store, syncEngine: ImportSyncSpy())

        #expect(plan.preview.protectedCount == 2)
        #expect(plan.preview.pinnedCount == 0)
        let items = try await store.items()
        #expect(items.count == 2)
        #expect(items.allSatisfy { $0.createdAt > historical.addingTimeInterval(86_400) })
    }

    @Test("Dated protected rows keep the source order under the import date")
    func protectedRowsKeepSourceOrder() async throws {
        let store = InMemoryClipboardStore()
        let now = Date.now
        let secrets = ["newer", "older"].map {
            "OPENAI_API_KEY=sk-\($0)abcdefghijkl" + "mnopqrstuvwxyz123456"
        }
        let plan = try await ClipMigrationCoordinator().preview(
            ClipImporter.Document(
                candidates: secrets.enumerated().map {
                    .init(text: $1, copiedAt: now.addingTimeInterval(-86_400 * Double($0 + 1)))
                }),
            sourceName: "Storage.sqlite", configuration: .init(), store: store, now: now)
        _ = try await ClipMigrationCoordinator().execute(
            plan, store: store, syncEngine: ImportSyncSpy())

        var texts: [String] = []
        for item in try await store.items().sorted(by: { $0.createdAt > $1.createdAt }) {
            guard case .text(let text)? = try await store.content(for: item.id) else { continue }
            texts.append(text)
        }
        #expect(texts == secrets)
    }

    @Test("A source title holding a JWT never becomes the clip title")
    func tokenTitleIsDiscarded() async throws {
        let store = InMemoryClipboardStore()
        let token =
            "eyJhbGciOiJIUzI1NiJ9" + ".eyJzdWIiOiIxMjM0NTY3ODkwIn0" + ".c2lnbmF0dXJlLXZhbHVl"
        let plan = try await ClipMigrationCoordinator().preview(
            ClipImporter.Document(candidates: [.init(text: "ordinary", title: token)]),
            sourceName: "Storage.sqlite", configuration: .init(detectSecrets: false), store: store)
        _ = try await ClipMigrationCoordinator().execute(
            plan, store: store, syncEngine: ImportSyncSpy())

        #expect(plan.preview.protectedCount == 1)
        #expect(try await store.items().map(\.title) == [""])
    }

    @Test("The in-memory fallback lists an import like the durable store: pins, then newest first")
    func inMemoryImportOrder() async throws {
        let store = InMemoryClipboardStore()
        let now = Date.now
        func daysAgo(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
        let plan = try await ClipMigrationCoordinator().preview(
            ClipImporter.Document(candidates: [
                .init(text: "pin", isPinned: true, copiedAt: daysAgo(9)),
                .init(text: "newer", copiedAt: daysAgo(1)),
                .init(text: "older", copiedAt: daysAgo(2))
            ]),
            sourceName: "Storage.sqlite", configuration: .init(), store: store, now: now)
        _ = try await ClipMigrationCoordinator().execute(
            plan, store: store, syncEngine: ImportSyncSpy())
        #expect(try await store.items().map(\.preview) == ["pin", "newer", "older"])
    }

    @Test(
        "Free keeps every imported pin and the preview says when the limit is reached",
        arguments: [
            (tier: UserTier.free, pins: PinLimits.freeMaxPins - 2, reached: false),
            (tier: .free, pins: PinLimits.freeMaxPins - 1, reached: true),
            (tier: .free, pins: PinLimits.freeMaxPins + 1, reached: true),
            (tier: .free, pins: 0, reached: false),
            (tier: .pro, pins: PinLimits.freeMaxPins + 1, reached: false)
        ])
    func importedPinsAndFreeLimit(tier: UserTier, pins: Int, reached: Bool) async throws {
        let store = InMemoryClipboardStore()
        let existing = ClipItem(
            preview: "existing", contentHash: ClipItem.hash(of: "existing", kind: .text),
            isPinned: true)
        _ = try await store.insert(existing, content: .text("existing"))
        let document = ClipImporter.Document(
            candidates: [.init(text: "existing", isPinned: true), .init(text: "plain")]
                + (0..<pins).map { .init(text: "pin \($0)", isPinned: true) })
        let coordinator = ClipMigrationCoordinator()
        let plan = try await coordinator.preview(
            document, sourceName: "Storage.sqlite", configuration: .init(tier: tier), store: store)
        #expect(plan.preview.pinnedCount == pins)
        #expect(plan.preview.reachesFreePinLimit == reached)

        _ = try await coordinator.execute(plan, store: store, syncEngine: ImportSyncSpy())
        #expect(try await store.pinnedCount() == pins + 1)
    }
}

private actor ImportSyncSpy: SyncEngine {
    private(set) var enqueuedCount = 0

    func start() async throws {}
    func stop() async {}
    func enqueue(_ items: [ClipItem]) async { enqueuedCount += items.count }
    func enqueueDeletion(ids: [UUID]) async {}
    func enqueue(boards: [Pinboard]) async {}
    func enqueueBoardDeletion(ids: [UUID]) async {}
}

private actor MigrationCancellationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var blockedContinuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        blockedContinuation?.resume()
        blockedContinuation = nil
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilBlocked() async {
        guard continuation == nil else { return }
        await withCheckedContinuation { blockedContinuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

extension InMemoryClipboardStore {
    fileprivate func itemForTest(_ id: UUID) async throws -> ClipItem? {
        try await items().first { $0.id == id }
    }
}
