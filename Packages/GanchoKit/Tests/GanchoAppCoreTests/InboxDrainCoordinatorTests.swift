import Foundation
import GanchoKit
import Synchronization
import Testing

@testable import ClipboardCore
@testable import GanchoAppCore

private actor CoordinatorSyncSpy: SyncEngine {
    private(set) var enqueued: [UUID] = []
    private(set) var boards: [Pinboard] = []
    func start() async throws {}
    func stop() async {}
    func enqueue(_ items: [ClipItem]) async { enqueued.append(contentsOf: items.map(\.id)) }
    func enqueueDeletion(ids: [UUID]) async {}
    func enqueue(boards: [Pinboard]) async { self.boards.append(contentsOf: boards) }
    func enqueueBoardDeletion(ids: [UUID]) async {}
}

private final class FailingBoardCreateStore: InboxClipIngesting, ClipReading, ClipEnriching,
    BoardStoring, ClipMutating, StoreStatsProviding, @unchecked Sendable
{
    let base: GRDBClipboardStore
    let failCreateBoard: Bool
    let failAssign: Bool
    let onCreateBoard: (@Sendable (String) -> Void)?

    init(
        base: GRDBClipboardStore,
        failCreateBoard: Bool = false,
        failAssign: Bool = false,
        onCreateBoard: (@Sendable (String) -> Void)? = nil
    ) {
        self.base = base
        self.failCreateBoard = failCreateBoard
        self.failAssign = failAssign
        self.onCreateBoard = onCreateBoard
    }

    func insertInboxDelivery(
        id: String, item: ClipItem, content: ClipContent?
    ) async throws -> InboxInsertResult {
        try await base.insertInboxDelivery(id: id, item: item, content: content)
    }
    func itemForInboxDelivery(id: String) async throws -> ClipItem? {
        try await base.itemForInboxDelivery(id: id)
    }
    func hasInboxDelivery(id: String) async throws -> Bool {
        try await base.hasInboxDelivery(id: id)
    }
    func pruneInboxReceipts(committedBefore date: Date) async throws -> Int {
        try await base.pruneInboxReceipts(committedBefore: date)
    }
    func items(offset: Int, limit: Int) async throws -> [ClipItem] {
        try await base.items(offset: offset, limit: limit)
    }
    func items(ids: [UUID]) async throws -> [ClipItem] { try await base.items(ids: ids) }
    func recentForBrowse(offset: Int, limit: Int) async throws -> [ClipItem] {
        try await base.recentForBrowse(offset: offset, limit: limit)
    }
    func recentByLastUse(offset: Int, limit: Int) async throws -> [ClipItem] {
        try await base.recentByLastUse(offset: offset, limit: limit)
    }
    func recentForQuickPaste(limit: Int, orderByLastUsed: Bool) async throws -> [ClipItem] {
        try await base.recentForQuickPaste(limit: limit, orderByLastUsed: orderByLastUsed)
    }
    func item(id: UUID) async throws -> ClipItem? { try await base.item(id: id) }
    func visibleItem(id: UUID, now: Date) async throws -> ClipItem? {
        try await base.visibleItem(id: id, now: now)
    }
    func content(for id: UUID) async throws -> ClipContent? { try await base.content(for: id) }
    func count() async throws -> Int { try await base.count() }
    func thumbnailData(for id: UUID) async throws -> Data? {
        try await base.thumbnailData(for: id)
    }
    func updateTitle(id: UUID, title: String) async throws {
        try await base.updateTitle(id: id, title: title)
    }
    func updateTitleIfEmpty(id: UUID, title: String) async throws -> Bool {
        try await base.updateTitleIfEmpty(id: id, title: title)
    }
    func attachExtractedText(id: UUID, text: String) async throws {
        try await base.attachExtractedText(id: id, text: text)
    }
    func updateClipText(id: UUID, text: String) async throws {
        try await base.updateClipText(id: id, text: text)
    }
    func saveEmbedding(clipID: UUID, vector: [Float]) async throws {
        try await base.saveEmbedding(clipID: clipID, vector: vector)
    }
    func pinboards() async throws -> [Pinboard] { try await base.pinboards() }
    func createPinboard(name: String, sfSymbol: String) async throws -> Pinboard {
        if failCreateBoard { throw CocoaError(.fileWriteUnknown) }
        let board = try await base.createPinboard(name: name, sfSymbol: sfSymbol)
        onCreateBoard?(name)
        return board
    }
    func renameBoard(id: UUID, name: String) async throws {
        try await base.renameBoard(id: id, name: name)
    }
    func updateBoardIdentity(id: UUID, colorHex: String?, emoji: String?) async throws {
        try await base.updateBoardIdentity(id: id, colorHex: colorHex, emoji: emoji)
    }
    func deletePinboard(id: UUID) async throws { try await base.deletePinboard(id: id) }
    func deletePinboardForSync(id: UUID, now: Date) async throws {
        try await base.deletePinboardForSync(id: id, now: now)
    }
    func assign(clipID: UUID, toBoard boardID: UUID) async throws {
        if failAssign { throw CocoaError(.fileWriteUnknown) }
        try await base.assign(clipID: clipID, toBoard: boardID)
    }
    func unassign(clipID: UUID, fromBoard boardID: UUID) async throws {
        try await base.unassign(clipID: clipID, fromBoard: boardID)
    }
    func setBoardMembership(clipIDs: [UUID], boardID: UUID, member: Bool) async throws {
        if failAssign { throw CocoaError(.fileWriteUnknown) }
        try await base.setBoardMembership(clipIDs: clipIDs, boardID: boardID, member: member)
    }
    func setBoardMembership(clipID: UUID, boardIDs: Set<UUID>) async throws {
        try await base.setBoardMembership(clipID: clipID, boardIDs: boardIDs)
    }
    func removeFromAllBoards(clipID: UUID) async throws {
        try await base.removeFromAllBoards(clipID: clipID)
    }
    func boardIDs(forClip clipID: UUID) async throws -> Set<UUID> {
        try await base.boardIDs(forClip: clipID)
    }
    func items(inBoard boardID: UUID, offset: Int, limit: Int) async throws -> [ClipItem] {
        try await base.items(inBoard: boardID, offset: offset, limit: limit)
    }
    func count(inBoard boardID: UUID) async throws -> Int {
        try await base.count(inBoard: boardID)
    }
    func insert(_ item: ClipItem, content: ClipContent?) async throws -> ClipItem {
        try await base.insert(item, content: content)
    }
    func setPinned(id: UUID, _ pinned: Bool) async throws {
        try await base.setPinned(id: id, pinned)
    }
    func delete(id: UUID) async throws { try await base.delete(id: id) }
    func deleteForSync(id: UUID, now: Date) async throws {
        try await base.deleteForSync(id: id, now: now)
    }
    func deleteAllSensitive() async throws -> Int { try await base.deleteAllSensitive() }
    func recordUse(id: UUID, now: Date) async throws { try await base.recordUse(id: id, now: now) }
    func pinnedCount() async throws -> Int { try await base.pinnedCount() }
    func sensitiveCount() async throws -> Int { try await base.sensitiveCount() }
    func archivedCount() async throws -> Int { try await base.archivedCount() }
    func syncedCount() async throws -> Int { try await base.syncedCount() }
    func purgedItemCount(since date: Date) async throws -> Int {
        try await base.purgedItemCount(since: date)
    }
}

@Suite("InboxDrainCoordinator — shared drain orchestration", .timeLimit(.minutes(1)))
struct InboxDrainCoordinatorTests {
    fileprivate func makeFixture() throws -> (URL, SharedInbox, GRDBClipboardStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "inbox-coord-\(UUID())")
        let inbox = SharedInbox(
            directory: root.appendingPathComponent("inbox"), key: Data(repeating: 0xD4, count: 32))
        let store = try GRDBClipboardStore(directory: root.appendingPathComponent("store"))
        return (root, inbox, store)
    }

    @Test("Two coordinators on separate handles produce one row and zero pending files")
    func receiptIdempotencyAcrossHandles() async throws {
        let (root, inbox, storeA) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeB = try GRDBClipboardStore(directory: root.appendingPathComponent("store"))
        try inbox.deposit(.init(capture: PasteboardCapture(text: "shared-once"), kind: .text))
        let sync = CoordinatorSyncSpy()
        let config:
            @Sendable (SharedInbox.PreparedCapture) async ->
                ClipIngestionCoordinator.Configuration = { prepared in
                    .init(precomputedKind: prepared.kind, tier: .free, intelligence: .init())
                }
        let coordA = InboxDrainCoordinator(
            inbox: inbox, drainer: SharedInboxDrainer(), store: storeA, syncEngine: sync,
            configurationProvider: config, resolveConfirmedTier: { .free })
        let coordB = InboxDrainCoordinator(
            inbox: inbox, drainer: SharedInboxDrainer(), store: storeB, syncEngine: sync,
            configurationProvider: config, resolveConfirmedTier: { .free })
        async let reportA = coordA.drain()
        async let reportB = coordB.drain()
        let (a, b) = try await (reportA, reportB)
        #expect(a.acknowledged + b.acknowledged >= 1)
        #expect(try await storeA.count() == 1)
        #expect(try inbox.pendingFileCount() == 0)
    }

    @Test("Bounded maxDeliveries drains exact subset with ShareChoices applied")
    func boundedMaxDeliveriesWithChoices() async throws {
        let (root, inbox, store) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<6 {
            try inbox.deposit(
                .init(
                    capture: PasteboardCapture(text: "choice-\(index)"), kind: .text,
                    choices: .init(title: "Title \(index)", isPinned: index == 0)))
        }
        let drainer = SharedInboxDrainer(batchSize: 1, maxDeliveries: 4)
        let coord = InboxDrainCoordinator(
            inbox: inbox, drainer: drainer, store: store, syncEngine: NoopSyncEngine(),
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .pro, intelligence: .init())
            },
            resolveConfirmedTier: { .pro })
        let first = try await coord.drain()
        #expect(first.acknowledged == 4)
        #expect(try inbox.pendingFileCount() == 2)
        let second = try await coord.drain()
        #expect(second.acknowledged == 2)
        #expect(try inbox.pendingFileCount() == 0)
        let all = try await store.items(offset: 0, limit: 10)
        #expect(all.count == 6)
        #expect(all.allSatisfy { !$0.title.isEmpty })
    }

    @Test("ShareChoices handles confirmed free limit, unknown tier, and blank names")
    func shareChoicesLimitOutcomes() async throws {
        let (root, inbox, store) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<PinLimits.freeMaxPins {
            let item = ClipItem(contentHash: "pin-\(index)", isPinned: true)
            _ = try await store.insert(item, content: .text("pin-\(index)"))
        }
        for index in 0..<PinLimits.freeMaxPinboards {
            _ = try await store.createPinboard(name: "Board \(index)")
        }

        try inbox.deposit(
            .init(
                capture: PasteboardCapture(text: "free-limit-item"), kind: .text,
                choices: .init(newBoardName: "Overflow", isPinned: true)))
        let limits = Mutex<[InboxDrainCoordinator.LimitNote]>([])
        let unknownTierCoord = InboxDrainCoordinator(
            inbox: inbox, drainer: SharedInboxDrainer(batchSize: 1), store: store,
            syncEngine: NoopSyncEngine(),
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .free, intelligence: .init())
            },
            resolveConfirmedTier: { nil })
        let unknownReport = try await unknownTierCoord.drain()
        #expect(unknownReport.failed == 1)
        #expect(try inbox.pendingFileCount() == 1)

        let confirmedFreeCoord = InboxDrainCoordinator(
            inbox: inbox, drainer: SharedInboxDrainer(batchSize: 1), store: store,
            syncEngine: NoopSyncEngine(),
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .free, intelligence: .init())
            },
            resolveConfirmedTier: { .free },
            hooks: .init(onLimitNote: { note in limits.withLock { $0.append(note) } }))
        let freeReport = try await confirmedFreeCoord.drain()
        #expect(freeReport.acknowledged == 1)
        #expect(try inbox.pendingFileCount() == 0)
        #expect(limits.withLock { $0 }.contains(.pinLimitReached))
        #expect(limits.withLock { $0 }.contains(.boardLimitReached))

        try inbox.deposit(
            .init(
                capture: PasteboardCapture(text: "blank-board"), kind: .text,
                choices: .init(newBoardName: "   ")))
        #expect(try await confirmedFreeCoord.drain().acknowledged == 1)
    }

    @Test("ShareChoices keeps transient failures queued and clears deleted replays")
    func shareChoicesFailuresAndDeletedReplay() async throws {
        let (root, inbox, store) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try inbox.deposit(
            .init(
                capture: PasteboardCapture(text: "create-fail"), kind: .text,
                choices: .init(newBoardName: "RetryMe")))
        let failCreate = FailingBoardCreateStore(base: store, failCreateBoard: true)
        let failCreateCoord = InboxDrainCoordinator(
            inbox: inbox, drainer: SharedInboxDrainer(batchSize: 1), store: failCreate,
            syncEngine: NoopSyncEngine(),
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .pro, intelligence: .init())
            },
            resolveConfirmedTier: { .pro })
        #expect(try await failCreateCoord.drain().failed == 1)
        #expect(try inbox.pendingFileCount() == 1)

        let failAssign = FailingBoardCreateStore(base: store, failAssign: true)
        let failAssignCoord = InboxDrainCoordinator(
            inbox: inbox, drainer: SharedInboxDrainer(batchSize: 1), store: failAssign,
            syncEngine: NoopSyncEngine(),
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .pro, intelligence: .init())
            },
            resolveConfirmedTier: { .pro })
        #expect(try await failAssignCoord.drain().failed == 1)
        #expect(try inbox.pendingFileCount() == 1)

        let delivery = try #require(inbox.readPending().deliveries.first)
        if case .inserted(let inserted) = try await store.insertInboxDelivery(
            id: delivery.id, item: ClipItem(contentHash: "deleted-choice"),
            content: .text("create-fail"))
        {
            try await store.delete(id: inserted.id)
        }
        let replayCoord = InboxDrainCoordinator(
            inbox: inbox, drainer: SharedInboxDrainer(batchSize: 1), store: store,
            syncEngine: NoopSyncEngine(),
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .free, intelligence: .init())
            },
            resolveConfirmedTier: { .free })
        #expect(try await replayCoord.drain().acknowledged == 1)
        #expect(try inbox.pendingFileCount() == 0)
    }

    @Test("Foreground cancel before postLockEnrich leaves file queued and replays enrichment")
    func foregroundCancelReplaysEnrichment() async throws {
        let (root, inbox, store) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try inbox.deposit(.init(capture: PasteboardCapture(text: "enrich-me"), kind: .text))
        let enrichCalls = Mutex(0)
        let firstCoord = InboxDrainCoordinator(
            inbox: inbox, drainer: SharedInboxDrainer(batchSize: 1), store: store,
            syncEngine: NoopSyncEngine(),
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .pro, intelligence: .init())
            },
            resolveConfirmedTier: { .pro },
            postLockEnrich: { _ in
                enrichCalls.withLock { $0 += 1 }
                withUnsafeCurrentTask { $0?.cancel() }
            })
        let firstTask = Task { try await firstCoord.drain() }
        let first = try await firstTask.value
        #expect(first.acknowledged == 0)
        #expect(enrichCalls.withLock { $0 } == 1)
        #expect(try inbox.pendingFileCount() == 1)

        let replayCoord = InboxDrainCoordinator(
            inbox: inbox, drainer: SharedInboxDrainer(batchSize: 1), store: store,
            syncEngine: NoopSyncEngine(),
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .pro, intelligence: .init())
            },
            resolveConfirmedTier: { .pro },
            postLockEnrich: { _ in enrichCalls.withLock { $0 += 1 } })
        let second = try await replayCoord.drain()
        #expect(second.acknowledged == 1)
        #expect(enrichCalls.withLock { $0 } == 2)
        #expect(try await store.count() == 1)
        #expect(try inbox.pendingFileCount() == 0)
    }

    @Test("deferHostEnrichment skips images without inserting or failing while draining text")
    func deferHostEnrichmentSkipsImages() async throws {
        let (root, inbox, store) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try inbox.deposit(
            .init(
                capture: PasteboardCapture(
                    payload: .image(data: Data([1, 2, 3]), typeIdentifier: "public.png")),
                kind: .image))
        try inbox.deposit(
            .init(capture: PasteboardCapture(text: "https://example.com"), kind: .url))
        let coord = InboxDrainCoordinator(
            inbox: inbox, drainer: SharedInboxDrainer(batchSize: 1), store: store,
            syncEngine: NoopSyncEngine(),
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .free, intelligence: .init())
            },
            resolveConfirmedTier: { .free },
            deferHostEnrichment: true)
        let report = try await coord.drain()
        #expect(report.acknowledged == 1)
        #expect(report.deferred == 1)
        #expect(report.failed == 0)
        #expect(try await store.count() == 1)
        #expect(try inbox.pendingFileCount() == 1)
    }

    @Test("Host contention retry sums partial reports and finishes once released")
    func hostContentionRetrySumsReports() async throws {
        let (root, inbox, store) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try inbox.deposit(.init(capture: PasteboardCapture(text: "item-1"), kind: .text))
        try inbox.deposit(.init(capture: PasteboardCapture(text: "item-2"), kind: .text))
        let lockFile = root.appendingPathComponent("inbox/.drain.lock")
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        holder.arguments = [
            "python3", "-c",
            """
            import fcntl, os, sys
            fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            sys.stdout.write("LOCKED\\n")
            sys.stdout.flush()
            sys.stdin.read()
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
            """,
            lockFile.path
        ]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        holder.standardInput = stdinPipe
        holder.standardOutput = stdoutPipe
        try holder.run()
        var line = Data()
        while let byte = try stdoutPipe.fileHandleForReading.read(upToCount: 1), !byte.isEmpty {
            line.append(byte)
            if byte == Data([0x0A]) { break }
        }
        #expect(String(data: line, encoding: .utf8) == "LOCKED\n")
        defer {
            try? stdinPipe.fileHandleForWriting.close()
            holder.waitUntilExit()
        }
        Task.detached {
            try? await Task.sleep(for: .milliseconds(90))
            try? stdinPipe.fileHandleForWriting.close()
        }
        let coord = InboxDrainCoordinator(
            inbox: inbox, drainer: SharedInboxDrainer(batchSize: 1), store: store,
            syncEngine: NoopSyncEngine(),
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .free, intelligence: .init())
            },
            resolveConfirmedTier: { .free })
        let report = try await coord.drainRetryingContention(
            maxAttempts: 6, baseDelay: .milliseconds(50))
        #expect(report.acknowledged == 2)
        #expect(!report.lockedByOtherProcess)
        #expect(try inbox.pendingFileCount() == 0)
    }

    @Test("Config, tier, sync enqueue, and hooks run with .drain.lock released")
    func slowWorkRunsOutsideDrainLock() async throws {
        let (root, inbox, store) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let lockPath = root.appendingPathComponent("inbox/.drain.lock").path
        let isLockFree: @Sendable () -> Bool = {
            let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return false }
            defer { _ = close(fd) }
            let free = flock(fd, LOCK_EX | LOCK_NB) == 0
            if free { _ = flock(fd, LOCK_UN) }
            return free
        }

        try inbox.deposit(
            .init(
                capture: PasteboardCapture(text: "unlock-check"), kind: .text,
                choices: .init(title: "Custom", isPinned: true)))
        for index in 0..<PinLimits.freeMaxPins {
            let item = ClipItem(contentHash: "unlock-pin-\(index)", isPinned: true)
            _ = try await store.insert(item, content: .text("unlock-pin-\(index)"))
        }
        let checked = Mutex<[String: Bool]>([:])
        let record: @Sendable (String) -> Void = { name in
            let free = isLockFree()
            checked.withLock { $0[name] = free }
        }
        actor LockCheckingSync: SyncEngine {
            let check: @Sendable () -> Void
            init(check: @escaping @Sendable () -> Void) { self.check = check }
            func start() async throws {}
            func stop() async {}
            func enqueue(_ items: [ClipItem]) async { check() }
            func enqueueDeletion(ids: [UUID]) async {}
            func enqueue(boards: [Pinboard]) async { check() }
            func enqueueBoardDeletion(ids: [UUID]) async {}
        }
        let coord = InboxDrainCoordinator(
            inbox: inbox,
            drainer: SharedInboxDrainer(batchSize: 1),
            store: store,
            syncEngine: LockCheckingSync(check: { record("sync") }),
            configurationProvider: { prepared in
                record("config")
                return .init(precomputedKind: prepared.kind, tier: .free, intelligence: .init())
            },
            resolveConfirmedTier: {
                record("tier")
                return .free
            },
            hooks: .init(
                onEvent: { _ in record("event") },
                onInserted: { _, _ in record("inserted") },
                onLimitNote: { _ in record("limitNote") },
                onChoicesApplied: { record("choicesApplied") }))
        let report = try await coord.drain()
        #expect(report.acknowledged == 1)
        let results = checked.withLock { $0 }
        for stage in ["config", "tier", "sync", "event", "inserted", "limitNote", "choicesApplied"]
        {
            #expect(results[stage] == true, "Expected lock free during \(stage)")
        }
    }

    @Test("Background drain keeps detected secret sensitive and skips share-sheet title and pin")
    func secretSkipsShareChoicesOnDrain() async throws {
        let (root, inbox, store) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let token = "sk-" + "abcdefghijklmnopqrstuvwxyz" + "123456"
        let secret = "OPENAI_API_KEY=" + token
        try inbox.deposit(
            .init(
                capture: PasteboardCapture(text: secret), kind: .text,
                choices: .init(title: "ShouldSkipTitle", isPinned: true)))
        let coord = InboxDrainCoordinator(
            inbox: inbox,
            drainer: SharedInboxDrainer(batchSize: 1),
            store: store,
            syncEngine: NoopSyncEngine(),
            configurationProvider: { prepared in
                .init(
                    detectSecrets: true, precomputedKind: prepared.kind, tier: .pro,
                    intelligence: .init())
            },
            resolveConfirmedTier: { .pro },
            deferHostEnrichment: true)
        let report = try await coord.drain()
        #expect(report.acknowledged == 1)
        let saved = try #require(try await store.items(offset: 0, limit: 10).first)
        #expect(saved.isSensitive)
        #expect(saved.title.isEmpty)
        #expect(!saved.isPinned)
    }
}

extension InboxDrainCoordinatorTests {
    @Test("Created board sync enqueue flushes even on partial throw or post-unlock cancellation")
    func bufferedBoardSyncFlushesOnPartialThrowAndCancel() async throws {
        let (root, inbox, store) = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }

        // Case 1: createBoard succeeds, then assign fails (partial throw inside applyShareChoices).
        try inbox.deposit(
            .init(
                capture: PasteboardCapture(text: "partial-throw"), kind: .text,
                choices: .init(newBoardName: "ThrowBoard")))
        let syncThrow = CoordinatorSyncSpy()
        let failAssignStore = FailingBoardCreateStore(base: store, failAssign: true)
        let throwCoord = InboxDrainCoordinator(
            inbox: inbox,
            drainer: SharedInboxDrainer(batchSize: 1),
            store: failAssignStore,
            syncEngine: syncThrow,
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .pro, intelligence: .init())
            },
            resolveConfirmedTier: { .pro })
        let throwReport = try await throwCoord.drain()
        #expect(throwReport.failed == 1)
        let throwBoards = await syncThrow.boards
        #expect(throwBoards.map(\.name) == ["ThrowBoard"])

        // Case 2: createBoard succeeds and task is cancelled before afterUnlock runs.
        try inbox.deposit(
            .init(
                capture: PasteboardCapture(text: "cancel-after-board"), kind: .text,
                choices: .init(newBoardName: "CancelBoard")))
        let cancelStore = FailingBoardCreateStore(
            base: store,
            onCreateBoard: { name in
                if name == "CancelBoard" {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            })
        let syncCancel = CoordinatorSyncSpy()
        let cancelCoord = InboxDrainCoordinator(
            inbox: inbox,
            drainer: SharedInboxDrainer(batchSize: 1, order: .newestFirst),
            store: cancelStore,
            syncEngine: syncCancel,
            configurationProvider: {
                .init(precomputedKind: $0.kind, tier: .pro, intelligence: .init())
            },
            resolveConfirmedTier: { .pro })
        _ = try? await cancelCoord.drain()
        let cancelBoards = await syncCancel.boards
        #expect(cancelBoards.map(\.name) == ["CancelBoard"])
    }
}
