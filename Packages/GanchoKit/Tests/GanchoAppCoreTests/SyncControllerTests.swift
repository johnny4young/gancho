import Foundation
import GanchoKit
import Synchronization
import Testing

@testable import GanchoAppCore

/// Drives the sync enablement state machine deterministically, with a fake
/// engine injected through the controller's `makeEngine` seam so no test ever
/// touches CloudKit. The controller only ever hands the store to `makeEngine`
/// (it never calls a store method itself), so the fake store is a trivial
/// conformer; the real behavior under test is the enable/disable transitions,
/// the engine swap, the raw idle assignment, and the status routing.
@Suite("Sync controller — engine lifecycle")
@MainActor
struct SyncControllerTests {
    @Test("A disabling tier leaves sync off and the engine unstarted")
    func disabledTierStaysOff() async {
        let fake = FakeSyncEngine()
        // Probes both say "sync is possible"; only the free tier blocks it — so
        // this proves the tier gate, not a missing account.
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: Self.tempURL(),
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            makeEngine: { _, _, _, _, _, _, _, _ in fake })

        controller.configure(tier: .free, optIn: .enabled)

        #expect(!controller.isEnabled)
        // The engine was never rebuilt (enable stayed false == initial), so it
        // is still the constructor's Noop, and the fake was never started.
        #expect(controller.engine is NoopSyncEngine)
        #expect(await fake.startCount == 0)
    }

    @Test(
        "Becoming Pro starts nothing until this device opts in",
        arguments: [SyncOptIn.notAsked, .disabled])
    func proAloneNeverStartsSync(optIn: SyncOptIn) async {
        var built = 0
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: Self.tempURL(),
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            makeEngine: { _, _, _, _, _, _, _, _ in
                built += 1
                return FakeSyncEngine()
            })

        controller.configure(tier: .free, optIn: optIn)
        controller.configure(tier: .pro, optIn: optIn)
        controller.reset(tier: .pro, optIn: optIn)
        await controller.settle()

        // It can be offered, but no engine exists to take an upload.
        #expect(controller.canSync(tier: .pro))
        #expect(!controller.isEnabled)
        #expect(controller.engine is NoopSyncEngine)
        #expect(built == 0)
    }

    @Test("Turning sync off while Pro stops the engine and leaves none to enqueue into")
    func optingOutWhileProDropsTheEngine() async {
        let fake = FakeSyncEngine()
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: Self.tempURL(),
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            makeEngine: { _, _, _, _, _, _, _, _ in fake })

        controller.configure(tier: .pro, optIn: .alreadySyncing)
        #expect(controller.isEnabled)
        controller.configure(tier: .pro, optIn: .disabled)

        #expect(!controller.isEnabled)
        #expect(controller.engine is NoopSyncEngine)
        await Self.until { await fake.stopCount == 1 }
        #expect(await fake.stopCount == 1)
    }

    @Test("Sync is offered only where it could run")
    func canSyncNeedsProAndAStore() {
        func controller(store: (any SyncLocalStore)?, iCloud: Bool) -> SyncController {
            SyncController(
                store: store,
                stateStoreURL: Self.tempURL(),
                iCloudAvailable: { iCloud },
                hasCloudKitEntitlement: { true },
                makeEngine: { _, _, _, _, _, _, _, _ in FakeSyncEngine() })
        }
        #expect(controller(store: FakeSyncLocalStore(), iCloud: true).canSync(tier: .pro))
        #expect(!controller(store: FakeSyncLocalStore(), iCloud: true).canSync(tier: .free))
        #expect(!controller(store: FakeSyncLocalStore(), iCloud: false).canSync(tier: .pro))
        #expect(!controller(store: nil, iCloud: true).canSync(tier: .pro))
    }

    @Test("Enabling flips isEnabled, arms the fake engine, and starts it")
    func enableFlipArmsAndStarts() async {
        let fake = FakeSyncEngine()
        var idleFired = false
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: Self.tempURL(),
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            onIdle: { idleFired = true },
            makeEngine: { _, _, _, _, _, _, _, _ in fake })

        controller.configure(tier: .pro, optIn: .enabled)

        #expect(controller.isEnabled)
        // The engine swap is synchronous, so this is race-free.
        #expect(controller.engine is FakeSyncEngine)
        // Enabling starts the engine and must NOT take the idle branch.
        #expect(!idleFired)
        await Self.until { await fake.startCount == 1 }
        #expect(await fake.startCount == 1)
        #expect(await fake.stopCount == 0)
    }

    @Test("Disabling stops the previous engine and takes the raw idle branch")
    func disableFlipStopsAndGoesIdle() async {
        let fake = FakeSyncEngine()
        var idleCount = 0
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: Self.tempURL(),
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            onIdle: { idleCount += 1 },
            makeEngine: { _, _, _, _, _, _, _, _ in fake })

        controller.configure(tier: .pro, optIn: .enabled)  // arm
        controller.configure(tier: .free, optIn: .enabled)  // disarm

        #expect(!controller.isEnabled)
        // The disable branch assigns `.idle` raw (via onIdle), never through the
        // status mapping — exactly once for this single flip.
        #expect(idleCount == 1)
        await Self.until { await fake.stopCount == 1 }
        #expect(await fake.stopCount == 1)
    }

    @Test("An engine status is routed to the shell's onStatus mapping")
    func statusRoutesToOnStatus() async {
        let fake = FakeSyncEngine()
        // Capture the @Sendable status sink the controller wires into make().
        var sink: (@Sendable (SyncStatus) -> Void)?
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: Self.tempURL(),
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            makeEngine: { _, _, _, _, _, onStatus, _, _ in
                sink = onStatus
                return fake
            })
        var received: [SyncStatus] = []
        controller.onStatus = { received.append($0) }

        controller.configure(tier: .pro, optIn: .enabled)
        // Simulate the engine emitting a settled status; the controller's sink
        // hops to the main actor and forwards to `onStatus`.
        sink?(.upToDate(at: nil))

        await Self.until { !received.isEmpty }
        #expect(received == [.upToDate(at: nil)])
    }

    @Test("The shell's diagnostics log is handed to the engine factory")
    func diagnosticsThreadThroughToTheFactory() async {
        let fake = FakeSyncEngine()
        let log = DiagnosticLog()
        var receivedLog: DiagnosticLog?
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: Self.tempURL(),
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            makeEngine: { _, _, _, _, _, _, diagnostics, _ in
                receivedLog = diagnostics
                return fake
            })
        // Set post-init, exactly like the shells wire it (beside onStatus).
        controller.diagnostics = log

        controller.configure(tier: .pro, optIn: .enabled)

        // The factory received the SAME log instance the shell surfaces in its
        // Privacy Center — the adapter's content-free entries land there.
        #expect(receivedLog === log)
    }

    @Test("reset() deletes the persisted state file and re-arms sync")
    func resetDeletesStateAndReconfigures() async {
        let fake = FakeSyncEngine()
        let url = Self.tempURL()
        try? Data("token".utf8).write(to: url)
        #expect(FileManager.default.fileExists(atPath: url.path))

        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: url,
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            makeEngine: { _, _, _, _, _, _, _, _ in fake })
        controller.configure(tier: .pro, optIn: .enabled)  // arm over the existing file

        controller.reset(tier: .pro, optIn: .enabled)
        await controller.settle()

        // The state file is gone and sync is armed again from scratch.
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(controller.isEnabled)
        #expect(controller.engine is FakeSyncEngine)
    }

    @Test("reset() stops the old engine before removing state, then starts the new one")
    func resetOrdersStopRemoveStart() async {
        let url = Self.tempURL()
        let events = EventLog()
        var built = 0
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: url,
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            makeEngine: { _, _, _, _, _, _, _, _ in
                built += 1
                return OrderedFakeEngine(name: "engine\(built)", stateURL: url, events: events)
            })
        controller.configure(tier: .pro, optIn: .enabled)
        await Self.until { await events.entries.count == 1 }

        controller.reset(tier: .pro, optIn: .enabled)
        await Self.until { await events.entries.count == 3 }

        // engine1 persists its state on stop; the reset must still start fresh.
        #expect(
            await events.entries == [
                "engine1 start (state: false)", "engine1 stop", "engine2 start (state: false)"
            ])
    }

    @Test("Retired engine status callbacks are ignored and probes evaluate once per reconfigure")
    func generationGuardDropsRetiredCallbacksAndEvaluatesProbesOnce() async {
        let iCloudCalls = Mutex(0)
        let entitlementCalls = Mutex(0)
        var sinks: [@Sendable (SyncStatus) -> Void] = []
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: Self.tempURL(),
            iCloudAvailable: {
                iCloudCalls.withLock { $0 += 1 }
                return true
            },
            hasCloudKitEntitlement: {
                entitlementCalls.withLock { $0 += 1 }
                return true
            },
            makeEngine: { _, _, _, _, _, onStatus, _, _ in
                sinks.append(onStatus)
                return FakeSyncEngine()
            })
        var received: [SyncStatus] = []
        controller.onStatus = { received.append($0) }

        controller.configure(tier: .pro, optIn: .enabled)
        #expect(iCloudCalls.withLock { $0 } == 1)
        #expect(entitlementCalls.withLock { $0 } == 1)
        #expect(sinks.count == 1)
        let firstSink = sinks[0]

        // Disable retires engine 1; late status from engine 1 must be ignored.
        controller.configure(tier: .free, optIn: .enabled)
        firstSink(.failed(.unknown))
        await Task.yield()
        await Task.yield()
        #expect(received.isEmpty)

        // Reset retires the previous generation; only the active generation's status lands.
        controller.reset(tier: .pro, optIn: .enabled)
        let activeSink = sinks.last
        firstSink(.syncing)
        activeSink?(.upToDate(at: nil))
        await Self.until { !received.isEmpty }
        #expect(received == [.upToDate(at: nil)])
    }

    @Test("pausedAfterPurge keeps sync disabled with a NoopSyncEngine")
    func pausedAfterPurgeStaysDisabled() async {
        let fake = FakeSyncEngine()
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: Self.tempURL(),
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            makeEngine: { _, _, _, _, _, _, _, _ in fake })

        controller.configure(tier: .pro, optIn: .pausedAfterPurge)
        #expect(!controller.isEnabled)
        #expect(controller.engine is NoopSyncEngine)
        #expect(await fake.startCount == 0)
    }

    @Test("resumeAfterPurge prepares the journal after stopping and before starting")
    func resumeAfterPurgeOrdering() async {
        let stateURL = Self.tempURL()
        defer { try? FileManager.default.removeItem(at: stateURL) }
        let events = EventLog()
        let preparedWithExistingState = Mutex<Bool?>(nil)
        var built = 0
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: stateURL,
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            prepareResumeAfterPurge: { state, _ in
                preparedWithExistingState.withLock { $0 = state.load() != nil }
                state.remove()
            },
            makeEngine: { _, _, _, _, _, _, _, _ in
                built += 1
                return OrderedFakeEngine(name: "e\(built)", stateURL: stateURL, events: events)
            })

        controller.configure(tier: .pro, optIn: .enabled)
        await controller.settle()
        await Self.until { await events.entries.count == 1 }

        controller.resumeAfterPurge(tier: .pro, optIn: .enabled)
        await controller.settle()
        await Self.until { await events.entries.count == 3 }

        #expect(preparedWithExistingState.withLock { $0 } == true)
        #expect(
            await events.entries == [
                "e1 start (state: false)",
                "e1 stop",
                "e2 start (state: false)"
            ])
    }

    @Test("resumeAfterPurge aborts start and surfaces failure when journal preparation throws")
    func resumeAfterPurgeFailureDisarms() async {
        struct JournalError: Error {}
        let stopEntered = Mutex(false)
        let stopRelease = AsyncStream<Void>.makeStream()
        let first = SuspendedStopEngine(
            onStop: { stopEntered.withLock { $0 = true } },
            release: stopRelease.stream)
        let fake = FakeSyncEngine()
        var built = 0
        var statuses: [SyncStatus] = []
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: Self.tempURL(),
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            onStatus: { statuses.append($0) },
            prepareResumeAfterPurge: { _, _ in throw JournalError() },
            makeEngine: { _, _, _, _, _, _, _, _ in
                built += 1
                return built == 1 ? first : fake
            })

        controller.configure(tier: .pro, optIn: .enabled)
        await controller.settle()

        var preparedResults: [Bool] = []
        var optIn: SyncOptIn = .pausedAfterPurge
        controller.resumeAfterPurge(tier: .pro, optIn: .enabled) { ready in
            preparedResults.append(ready)
            if ready { optIn = .enabled }
        }
        await Self.until { stopEntered.withLock { $0 } }
        let forced = Task { await controller.forceSync() }
        await Task.yield()
        stopRelease.continuation.finish()
        await forced.value
        await controller.settle()
        await Self.until { !statuses.isEmpty && !preparedResults.isEmpty }

        #expect(!controller.isEnabled)
        #expect(controller.engine is NoopSyncEngine)
        #expect(await fake.startCount == 0)
        #expect(await fake.stopCount == 1)
        #expect(preparedResults == [false])
        #expect(optIn == .pausedAfterPurge)
        #expect(statuses == [.failed(.unknown)])
    }

    @Test("resumeAfterPurge runs onPrepared(true) before forceSync or syncNow starts the engine")
    func resumeAfterPurgeOnPreparedPrecedesForcedStart() async {
        let stopEntered = Mutex(false)
        let stopRelease = AsyncStream<Void>.makeStream()
        let first = SuspendedStopEngine(
            onStop: { stopEntered.withLock { $0 = true } },
            release: stopRelease.stream)
        let trace = Mutex<[String]>([])
        let second = TracingStartEngine(onStart: { trace.withLock { $0.append("start") } })
        var built = 0
        let controller = SyncController(
            store: FakeSyncLocalStore(),
            stateStoreURL: Self.tempURL(),
            iCloudAvailable: { true },
            hasCloudKitEntitlement: { true },
            prepareResumeAfterPurge: { _, _ in },
            makeEngine: { _, _, _, _, _, _, _, _ in
                built += 1
                return built == 1 ? first : second
            })

        controller.configure(tier: .pro, optIn: .enabled)
        await controller.settle()

        controller.resumeAfterPurge(tier: .pro, optIn: .enabled) { ready in
            #expect(ready)
            trace.withLock { $0.append("onPrepared(true)") }
        }
        await Self.until { stopEntered.withLock { $0 } }
        let forced = Task { await controller.forceSync() }
        controller.syncNow()
        await Task.yield()
        stopRelease.continuation.finish()
        await forced.value
        await controller.settle()
        await Self.until { trace.withLock { $0.contains("start") } }

        let recorded = trace.withLock { $0 }
        #expect(recorded.first == "onPrepared(true)")
        #expect(recorded.contains("start"))
    }

    /// A unique, unused temp path for the injected state store.
    private static func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("sync-\(UUID().uuidString).plist")
    }

    /// Spin the cooperative pool until `condition` holds or a bound is reached,
    /// so a fire-and-forget `Task { … start() }` can be observed without an
    /// arbitrary sleep and without risking an unbounded hang on failure.
    private static func until(_ condition: () async -> Bool) async {
        for _ in 0..<1_000 {
            if await condition() { return }
            await Task.yield()
        }
    }
}

/// Records the lifecycle calls the controller fires fire-and-forget. An actor
/// so the counters are read race-free from the test's main-actor assertions.
private actor FakeSyncEngine: SyncEngine {
    private(set) var startCount = 0
    private(set) var stopCount = 0

    func start() async throws { startCount += 1 }
    func stop() async { stopCount += 1 }
    func enqueue(_ items: [ClipItem]) async {}
    func enqueueDeletion(ids: [UUID]) async {}
    func enqueue(boards: [Pinboard]) async {}
    func enqueueBoardDeletion(ids: [UUID]) async {}
}

private actor SuspendedStopEngine: SyncEngine {
    let onStop: @Sendable () -> Void
    let release: AsyncStream<Void>

    init(onStop: @escaping @Sendable () -> Void, release: AsyncStream<Void>) {
        self.onStop = onStop
        self.release = release
    }

    func start() async throws {}
    func stop() async {
        onStop()
        for await _ in release { break }
    }
    func enqueue(_ items: [ClipItem]) async {}
    func enqueueDeletion(ids: [UUID]) async {}
    func enqueue(boards: [Pinboard]) async {}
    func enqueueBoardDeletion(ids: [UUID]) async {}
}

private actor TracingStartEngine: SyncEngine {
    let onStart: @Sendable () -> Void

    init(onStart: @escaping @Sendable () -> Void) {
        self.onStart = onStart
    }

    func start() async throws { onStart() }
    func stop() async {}
    func enqueue(_ items: [ClipItem]) async {}
    func enqueueDeletion(ids: [UUID]) async {}
    func enqueue(boards: [Pinboard]) async {}
    func enqueueBoardDeletion(ids: [UUID]) async {}
}

/// Minimal conformer — the controller only forwards it to `makeEngine`, so no
/// method here is ever called; they exist solely to satisfy the protocol.
private struct FakeSyncLocalStore: SyncLocalStore {
    func pendingUploads() async throws -> [(item: ClipItem, content: ClipContent?)] { [] }
    func pendingUploadCount() async throws -> Int { 0 }
    func pendingUploadIDs() async throws -> [UUID] { [] }
    func pendingUpload(id: UUID) async throws -> (item: ClipItem, content: ClipContent?)? { nil }
    func pendingDeletionRecordIDs() async throws -> [String] { [] }
    func markUploaded(id: UUID, systemFields: Data, uploadedAt: Date?) async throws {}
    func systemFields(for id: UUID) async throws -> Data? { nil }
    func markNeedsUpload(id: UUID) async throws {}
    func applyRemoteUpsert(
        _ item: ClipItem, content: ClipContent?, systemFields: Data
    ) async throws -> Bool { true }
    func applyRemoteDeletion(recordID: String) async throws {}
    func clearTombstone(recordID: String) async throws {}
    func forgetAllSyncFields() async throws {}
    func boardIDs(forClip clipID: UUID) async throws -> Set<UUID> { [] }
    func setBoardMembership(clipID: UUID, boardIDs: Set<UUID>) async throws {}
    func pendingBoardUploads() async throws -> [Pinboard] { [] }
    func markBoardNeedsUpload(id: UUID) async throws {}
    func markBoardUploaded(id: UUID, systemFields: Data, uploaded: Pinboard?) async throws {}
    func boardSystemFields(for id: UUID) async throws -> Data? { nil }
    func applyRemoteBoardUpsert(_ board: Pinboard, systemFields: Data) async throws {}
    func forgetAllBoardSyncFields() async throws {}
    func pendingBoardDeletionRecordIDs() async throws -> [String] { [] }
    func applyRemoteBoardDeletion(recordID: String) async throws {}
    func clearBoardTombstone(recordID: String) async throws {}
}

private actor EventLog {
    private(set) var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
}

/// Writes a state file on stop, like an engine flushing its last serialization.
private actor OrderedFakeEngine: SyncEngine {
    let name: String
    let stateURL: URL
    let events: EventLog

    init(name: String, stateURL: URL, events: EventLog) {
        self.name = name
        self.stateURL = stateURL
        self.events = events
    }

    func start() async throws {
        let exists = FileManager.default.fileExists(atPath: stateURL.path)
        await events.append("\(name) start (state: \(exists))")
    }
    func stop() async {
        try? Data("state".utf8).write(to: stateURL)
        await events.append("\(name) stop")
    }
    func enqueue(_ items: [ClipItem]) async {}
    func enqueueDeletion(ids: [UUID]) async {}
    func enqueue(boards: [Pinboard]) async {}
    func enqueueBoardDeletion(ids: [UUID]) async {}
}
