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
            configuration: .init(sensitiveLifetime: 60),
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
                    exceedsFreePinLimit: false))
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
            configuration: .init(sensitiveLifetime: 90),
            store: store)

        let summary = try await coordinator.execute(plan, store: store, syncEngine: sync)

        #expect(
            summary
                == .init(
                    importedCount: 2,
                    skippedDuplicates: 0,
                    unsupportedCount: 0,
                    protectedCount: 1,
                    pinnedCount: 1))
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
            configuration: .init(sensitiveLifetime: 90),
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
            configuration: .init(sensitiveLifetime: 90),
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

    @Test("Configuration uses RetentionPolicy as the single source of truth for sensitiveLifetime")
    func configurationSingleSourceOfTruth() {
        let custom = RetentionPolicy(global: .month, sensitiveLifetime: 180)
        var config = ClipMigrationCoordinator.Configuration(retentionPolicy: custom)
        #expect(config.sensitiveLifetime == 180)
        #expect(config.retentionPolicy.sensitiveLifetime == 180)

        config.sensitiveLifetime = 45
        #expect(config.retentionPolicy.sensitiveLifetime == 45)

        let overridden = ClipMigrationCoordinator.Configuration(
            sensitiveLifetime: 90, retentionPolicy: custom)
        #expect(overridden.sensitiveLifetime == 90)
        #expect(overridden.retentionPolicy.sensitiveLifetime == 90)
    }

    @Test(
        "Historical copiedAt stays retention-safe and tier-safe on unpinned clips while pins keep history dates"
    )
    func retentionAndTierSafeCopiedAt() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("migration-retention-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBClipboardStore(directory: dir)
        let now = Date()
        let day: TimeInterval = 86_400

        let withinWindowDate = now.addingTimeInterval(-5 * day)
        let olderThanMonthDate = now.addingTimeInterval(-60 * day)
        let olderThanFreeYearDate = now.addingTimeInterval(-(FreeTierLimits.historyDays + 30 * day))

        let document = ClipImporter.Document(candidates: [
            .init(text: "recent unpinned", copiedAt: withinWindowDate),
            .init(text: "old unpinned", copiedAt: olderThanMonthDate),
            .init(text: "ancient pinned", isPinned: true, copiedAt: olderThanFreeYearDate)
        ])

        let policy = RetentionPolicy(global: .month)
        let coordinator = ClipMigrationCoordinator()
        let plan = try await coordinator.preview(
            document,
            sourceName: "Storage.sqlite",
            configuration: .init(retentionPolicy: policy, tier: .free),
            store: store,
            now: now)
        _ = try await coordinator.execute(plan, store: store, syncEngine: ImportSyncSpy())

        let purgeSummary = try await RetentionEngine(store: store).runPurge(
            policy: policy, now: now.addingTimeInterval(300))
        let tierSummary = try await TierEnforcement(store: store).enforce(
            tier: .free, now: now.addingTimeInterval(300))

        #expect(purgeSummary.totalRowsPurged == 0)
        #expect(tierSummary.archived == 0)
        let items = try await store.items()
        #expect(items.count == 3)

        let recent = try #require(items.first { $0.preview == "recent unpinned" })
        #expect(abs(recent.createdAt.timeIntervalSince(withinWindowDate)) < 1)

        let oldUnpinned = try #require(items.first { $0.preview == "old unpinned" })
        #expect(abs(oldUnpinned.createdAt.timeIntervalSince(now)) < 5)

        let ancientPinned = try #require(items.first { $0.preview == "ancient pinned" })
        #expect(ancientPinned.isPinned)
        #expect(abs(ancientPinned.createdAt.timeIntervalSince(olderThanFreeYearDate)) < 1)
    }

    @Test("Free tier prevents unpinned clips older than historyDays from archiving after import")
    func freeTierHistoryDaysClampsOldUnpinnedCopiedAt() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("migration-free-days-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBClipboardStore(directory: dir)
        let now = Date()
        let tooOldForFree = now.addingTimeInterval(-(FreeTierLimits.historyDays + 10 * 86_400))

        let document = ClipImporter.Document(candidates: [
            .init(text: "older than free year", copiedAt: tooOldForFree)
        ])
        let coordinator = ClipMigrationCoordinator()
        let plan = try await coordinator.preview(
            document,
            sourceName: "Storage.sqlite",
            configuration: .init(retentionPolicy: RetentionPolicy(global: .never), tier: .free),
            store: store,
            now: now)
        _ = try await coordinator.execute(plan, store: store, syncEngine: ImportSyncSpy())

        let tierSummary = try await TierEnforcement(store: store).enforce(
            tier: .free, now: now.addingTimeInterval(300))
        #expect(tierSummary.archived == 0)
        let items = try await store.items()
        #expect(items.count == 1)
        #expect(abs(items[0].createdAt.timeIntervalSince(now)) < 5)
    }

    @Test(
        "Sensitive and protected imported rows ignore historical copiedAt so secrets keep full lifetime"
    )
    func sensitiveCopiedAtIgnored() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("migration-secret-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try GRDBClipboardStore(directory: dir)
        let now = Date()
        let historical = now.addingTimeInterval(-10 * 86_400)
        let lifetime: TimeInterval = 120
        let policy = RetentionPolicy(global: .year, sensitiveLifetime: lifetime)
        let syntheticSecret = "OPENAI_API_KEY=sk-abcdefghijkl" + "mnopqrstuvwxyz123456"

        let document = ClipImporter.Document(candidates: [
            .init(
                text: syntheticSecret,
                isPinned: true,
                copiedAt: historical),
            .init(
                text: "ordinary with secret title",
                title: syntheticSecret,
                isPinned: true,
                copiedAt: historical)
        ])

        let coordinator = ClipMigrationCoordinator()
        let plan = try await coordinator.preview(
            document,
            sourceName: "Storage.sqlite",
            configuration: .init(retentionPolicy: policy, tier: .pro),
            store: store,
            now: now)
        _ = try await coordinator.execute(plan, store: store, syncEngine: ImportSyncSpy())

        let beforeExpiry = try await RetentionEngine(store: store).runPurge(
            policy: policy, now: now.addingTimeInterval(lifetime - 10))
        #expect(beforeExpiry.totalRowsPurged == 0)
        #expect(try await store.count() == 2)

        let itemsBefore = try await store.items()
        let secret = try #require(itemsBefore.first { $0.isSensitive })
        #expect(abs(secret.createdAt.timeIntervalSince(now)) < 5)
        let ordinary = try #require(itemsBefore.first { !$0.isSensitive })
        #expect(abs(ordinary.createdAt.timeIntervalSince(now)) < 5)

        let afterExpiry = try await RetentionEngine(store: store).runPurge(
            policy: policy, now: now.addingTimeInterval(lifetime + 10))
        #expect(afterExpiry.totalRowsPurged == 1)
        #expect(try await store.count() == 1)
    }

    @Test("Preview and summary pinnedCount exclude duplicates and protected rows")
    func pinnedCountExcludesDuplicatesAndProtected() async throws {
        let store = InMemoryClipboardStore()
        let existing = ClipItem(
            preview: "already-here",
            contentHash: ClipItem.hash(of: "already-here", kind: .text))
        _ = try await store.insert(existing, content: .text("already-here"))

        let syntheticSecret = "OPENAI_API_KEY=sk-abcdefghijkl" + "mnopqrstuvwxyz123456"
        let document = ClipImporter.Document(candidates: [
            .init(text: "already-here", isPinned: true),
            .init(text: "fresh-pin", isPinned: true),
            .init(text: "fresh-pin", isPinned: true),
            .init(text: syntheticSecret, isPinned: true),
            .init(
                text: "ordinary-secret-title",
                title: syntheticSecret,
                isPinned: true)
        ])

        let coordinator = ClipMigrationCoordinator()
        let plan = try await coordinator.preview(
            document,
            sourceName: "Storage.sqlite",
            configuration: .init(tier: .free),
            store: store)
        #expect(plan.preview.pinnedCount == 1)
        #expect(plan.preview.duplicateCount == 2)
        #expect(plan.preview.protectedCount == 2)

        let summary = try await coordinator.execute(plan, store: store, syncEngine: ImportSyncSpy())
        #expect(summary.pinnedCount == 1)
    }

    @Test("Free tier grandfathers all imported pins above the cap and raises preview notice")
    func freeTierGrandfathersPins() async throws {
        let store = InMemoryClipboardStore()
        let existingCount = PinLimits.freeMaxPins - 1
        for index in 0..<existingCount {
            let text = "existing-pin-\(index)"
            let item = ClipItem(
                preview: text,
                contentHash: ClipItem.hash(of: text, kind: .text),
                isPinned: true)
            _ = try await store.insert(item, content: .text(text))
        }

        let coordinator = ClipMigrationCoordinator()
        let incoming = ClipImporter.Document(candidates: [
            .init(text: "imported-pin-1", isPinned: true),
            .init(text: "imported-pin-2", isPinned: true),
            .init(text: "imported-pin-3", isPinned: true)
        ])

        let freePlan = try await coordinator.preview(
            incoming,
            sourceName: "Storage.sqlite",
            configuration: .init(tier: .free),
            store: store)
        #expect(freePlan.preview.pinnedCount == 3)
        #expect(freePlan.preview.exceedsFreePinLimit == true)

        // Pro never shows the Free pin notice.
        let proPlan = try await coordinator.preview(
            incoming,
            sourceName: "Storage.sqlite",
            configuration: .init(tier: .pro),
            store: store)
        #expect(proPlan.preview.pinnedCount == 3)
        #expect(proPlan.preview.exceedsFreePinLimit == false)

        // Zero incoming pins never shows the notice even near/at cap.
        let noPinsPlan = try await coordinator.preview(
            ClipImporter.Document(candidates: [.init(text: "plain-only")]),
            sourceName: "Storage.sqlite",
            configuration: .init(tier: .free),
            store: store)
        #expect(noPinsPlan.preview.pinnedCount == 0)
        #expect(noPinsPlan.preview.exceedsFreePinLimit == false)

        // Execute grandfathers ALL imported pins (14 + 3 = 17).
        let summary = try await coordinator.execute(
            freePlan, store: store, syncEngine: ImportSyncSpy())
        #expect(summary.pinnedCount == 3)
        #expect(try await store.pinnedCount() == existingCount + 3)
    }

    @Test("Free pin limit notice triggers at exact ceiling and stays off below it")
    func freePinLimitNoticeBoundaries() async throws {
        let store = InMemoryClipboardStore()
        for index in 0..<(PinLimits.freeMaxPins - 2) {
            let text = "pin-\(index)"
            let item = ClipItem(
                preview: text,
                contentHash: ClipItem.hash(of: text, kind: .text),
                isPinned: true)
            _ = try await store.insert(item, content: .text(text))
        }

        let coordinator = ClipMigrationCoordinator()
        let belowCap = try await coordinator.preview(
            ClipImporter.Document(candidates: [.init(text: "one-more", isPinned: true)]),
            sourceName: "Storage.sqlite",
            configuration: .init(tier: .free),
            store: store)
        #expect(belowCap.preview.pinnedCount == 1)
        #expect(belowCap.preview.exceedsFreePinLimit == false)

        let atCap = try await coordinator.preview(
            ClipImporter.Document(candidates: [
                .init(text: "one-more", isPinned: true),
                .init(text: "hits-cap", isPinned: true)
            ]),
            sourceName: "Storage.sqlite",
            configuration: .init(tier: .free),
            store: store)
        #expect(atCap.preview.pinnedCount == 2)
        #expect(atCap.preview.exceedsFreePinLimit == true)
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
