import CloudKit
import Foundation
import GanchoKit

// The adapter is the one actor that owns the engine's event stream, its poll
// tokens and its recovery state; splitting it would spread private state
// across files, so keep this file-length exception local.
// swiftlint:disable file_length

/// Drives CloudKit's `CKSyncEngine` over the private database — the live
/// implementation of the `SyncEngine` boundary, and (with `ClipRecordMapper`)
/// the only place the app talks to CloudKit. End-to-end encrypted: all
/// content rides `encryptedValues`/`CKAsset`, never plain fields.
///
/// An `actor` so the engine's serial event stream and the app's `enqueue`
/// calls share one consistent view. The `CKSyncEngine` is created lazily on
/// first use, so *constructing* the adapter never touches the network —
/// free-tier and signed-out paths build it and simply never call `start()`.
public actor CKSyncEngineAdapter: SyncEngine {
    private let store: any SyncLocalStore
    private let containerIdentifier: String
    private let stateStore: SyncStateStore
    private let maxAssetBytes: Int
    private let zoneID = CKRecordZone.ID(
        zoneName: ClipRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)
    /// Boards live in their own zone — cleaner separation, and the unit a
    /// future `CKShare` would share.
    private let boardZoneID = CKRecordZone.ID(
        zoneName: BoardRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)

    private var engine: CKSyncEngine?
    /// Set when CloudKit reports the account is out of storage; cleared on the
    /// next explicit `start()`. While paused we stop feeding new changes — the
    /// visible-sync-status work surfaces this to the user.
    private var isPaused = false
    /// Set by `stop()`; a stopped adapter never rebuilds its engine, so a stale
    /// reference held past a reconfiguration cannot revive sync.
    private var isStopped = false
    private var receiveHealth = SyncReceiveHealth()
    private var pollTask: Task<Void, any Error>?
    private var pollID: UUID?
    private var receiveRetryTask: Task<Void, Never>?
    private var receiveRetryID: UUID?
    private var statePersistenceFailed = false
    private var receiveGeneration = 0
    private var outboundFailures: Set<OutboundOperation> = []
    private var clipIntents: Set<UUID> = []
    private var boardIntents: Set<UUID> = []
    private var reportedUnreadableUploads: Set<CKRecord.ID> = []
    private var stagedAssetURLs: Set<URL> = []
    private var polledResetZones: Set<String> = []
    private var restoredUnreadableClips = false

    struct EngineBridge: Sendable {
        var hasEngine: @Sendable () -> Bool
        var addDatabaseChanges: @Sendable ([CKSyncEngine.PendingDatabaseChange]) -> Void
        var addRecordZoneChanges: @Sendable ([CKSyncEngine.PendingRecordZoneChange]) -> Void
        var removeRecordZoneChanges: @Sendable ([CKSyncEngine.PendingRecordZoneChange]) -> Void
        var clearPendingChanges: @Sendable () -> Void
        var pendingRecordZoneChanges: @Sendable () -> [CKSyncEngine.PendingRecordZoneChange]
        var fetchChanges: @Sendable () async throws -> Void
        var sendChanges: @Sendable () async throws -> Void
    }

    struct PollHooks: Sendable {
        var databasePage: @Sendable (Data?) async throws -> SyncPullDriver.DatabasePage
        var zonePage: @Sendable (String, Data?) async throws -> SyncPullDriver.ZonePage
    }

    private let engineBridge: EngineBridge?
    private let pollHooks: PollHooks?

    private enum OutboundOperation: Hashable {
        case pending, preparation, reset
        case acknowledgement(CKRecord.ID)
        case conflict(CKRecord.ID)
        case intent(CKRecord.ID)
    }

    private var outbound: SyncOutboundWork {
        SyncOutboundWork(
            store: store, clipZone: zoneID, boardZone: boardZoneID,
            maxAssetBytes: maxAssetBytes)
    }

    private func failOutbound(_ operation: OutboundOperation) {
        guard !isStopped else { return }
        outboundFailures.insert(operation)
        diagnostics?.record(
            "Sync", "Local sync work could not be completed; retry remains pending.")
        emit(.failed(.unknown))
    }

    /// Consecutive polls that failed on a local apply. Past the limit a page is
    /// accepted with its failures counted, so one bad record cannot wedge a zone.
    private var applyFailureStreak = 0
    private static let applyRetryLimit = 4

    /// Status sink for the UI (set by the factory). Receives `SyncStatus`
    /// values only — state and counts, never clip content.
    private let onStatus: (@Sendable (SyncStatus) -> Void)?

    /// Content-free trail of sync trouble for the Privacy Center's "Recent
    /// issues" (categories + fixed messages + counts, never clip content).
    /// Without it a fetched record that fails to decode or apply vanishes
    /// silently — the failure mode that makes sync bugs undiagnosable.
    private let diagnostics: DiagnosticLog?

    /// Persistence for the explicit pull's change tokens (`pollRemoteChanges`)
    /// — a SEPARATE blob from the engine's opaque state. nil disables
    /// persistence: the poll then re-scans once per process, still correct
    /// (upserts are idempotent), just less efficient.
    private let pollStateStore: SyncStateStore?

    /// Fetches records by id for the unreadable-clip repair; nil uses the
    /// private database. Injected by tests, which never reach CloudKit.
    private let fetchRecords:
        (@Sendable ([CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, any Error>])?

    private let stateEncoder = PropertyListEncoder()
    private let stateDecoder = PropertyListDecoder()

    public init(
        store: any SyncLocalStore,
        containerIdentifier: String,
        stateStore: SyncStateStore,
        maxAssetBytes: Int = ClipRecordMapper.defaultMaxAssetBytes,
        onStatus: (@Sendable (SyncStatus) -> Void)? = nil,
        diagnostics: DiagnosticLog? = nil,
        pollStateStore: SyncStateStore? = nil,
        fetchRecords: (
            @Sendable ([CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, any Error>]
        )? = nil
    ) {
        self.store = store
        self.containerIdentifier = containerIdentifier
        self.stateStore = stateStore
        self.maxAssetBytes = maxAssetBytes
        self.onStatus = onStatus
        self.diagnostics = diagnostics
        self.pollStateStore = pollStateStore
        self.fetchRecords = fetchRecords
        self.engineBridge = nil
        self.pollHooks = nil
    }

    init(
        store: any SyncLocalStore,
        containerIdentifier: String,
        stateStore: SyncStateStore,
        maxAssetBytes: Int = ClipRecordMapper.defaultMaxAssetBytes,
        onStatus: (@Sendable (SyncStatus) -> Void)? = nil,
        diagnostics: DiagnosticLog? = nil,
        pollStateStore: SyncStateStore? = nil,
        fetchRecords: (
            @Sendable ([CKRecord.ID]) async throws -> [CKRecord.ID: Result<CKRecord, any Error>]
        )? = nil,
        engineBridge: EngineBridge? = nil,
        pollHooks: PollHooks? = nil
    ) {
        self.store = store
        self.containerIdentifier = containerIdentifier
        self.stateStore = stateStore
        self.maxAssetBytes = maxAssetBytes
        self.onStatus = onStatus
        self.diagnostics = diagnostics
        self.pollStateStore = pollStateStore
        self.fetchRecords = fetchRecords
        self.engineBridge = engineBridge
        self.pollHooks = pollHooks
    }

    /// Writes the one-shot resume journal before clearing the opaque engine
    /// blob so a journal write failure leaves the previous checkpoint intact.
    public static func prepareResumeAfterPurge(
        stateStore: SyncStateStore,
        pollStateStore: SyncStateStore
    ) throws {
        try SyncPollTokens(
            database: nil,
            zones: [:],
            identityResetZones: [ClipRecordMapper.zoneName, BoardRecordMapper.zoneName],
            resumingFromPurge: true
        ).save(to: pollStateStore)
        stateStore.remove()
    }

    // MARK: - SyncEngine boundary

    public func start() async throws {
        guard !isStopped else { throw CancellationError() }
        let generation = receiveGeneration
        isPaused = false
        polledResetZones = []
        ClipRecordMapper.sweepStagedAssets()
        var resetZonesThisCycle = try await completeIdentityReset()
        try await retryUploadIntents()
        guard !isStopped, generation == receiveGeneration else { throw CancellationError() }
        emit(.syncing)
        let receiveError = try await pollBeforeEngineStart(generation: generation)
        resetZonesThisCycle.formUnion(polledResetZones)
        guard !isStopped, generation == receiveGeneration else { throw CancellationError() }
        let serialization = loadSerialization()
        guard ensureEngine(serialization: serialization) else { throw CancellationError() }
        if let receiveError, !(receiveError is CancellationError) {
            scheduleReceiveRecovery(after: receiveError)
        }
        queueZonesAfterPoll(
            needsInitialZoneSave: serialization == nil && receiveError == nil,
            resetZones: resetZonesThisCycle)
        try await runStartSyncCycle(generation: generation, receiveError: receiveError)
        await emitCurrentStatus()
    }

    private func pollBeforeEngineStart(generation: Int) async throws -> (any Error)? {
        do {
            // Poll before creating the engine or queuing `.saveZone` so a
            // purged zone is detected before local clips can be uploaded.
            try await pollRemoteChanges()
            return nil
        } catch {
            if await handlePurgeErrorIfNeeded(error, generation: generation) {
                throw CancellationError()
            }
            return error
        }
    }

    private func runStartSyncCycle(generation: Int, receiveError: (any Error)?) async throws {
        do {
            try await reenqueuePendingWork()
            try await reconcilePendingChanges()
            outboundFailures.remove(.pending)
        } catch {
            failOutbound(.pending)
            throw error
        }
        guard !isStopped, generation == receiveGeneration else { throw CancellationError() }
        do {
            await restoreUnreadableSyncedClips(afterReceiveFailure: receiveError != nil)
            guard !isStopped, generation == receiveGeneration else { throw CancellationError() }
            try await reenqueuePendingWork()
            try await fetchEngineChanges()
            guard !isStopped, generation == receiveGeneration else { throw CancellationError() }
            try await sendEngineChanges()
            guard !isStopped, generation == receiveGeneration else { throw CancellationError() }
            if receiveError == nil { try clearResumingFromPurgeIfNeeded() }
            if let receiveError { throw receiveError }
        } catch {
            if await handlePurgeErrorIfNeeded(error, generation: generation) {
                throw CancellationError()
            }
            guard !isStopped, generation == receiveGeneration, !(error is CancellationError) else {
                throw CancellationError()
            }
            emit(.failed(CloudKitSyncPolicy.interruption(for: error)))
            throw error
        }
    }

    // MARK: - Explicit pull (hosts that receive no push)

    /// Actor-owned cache; ``SyncPollTokens`` handles persistence.
    private var pollTokens: SyncPollTokens?

    public func stop() async {
        isStopped = true
        interrupt()
    }

    /// Halts receive work and drops the engine without retiring the adapter
    /// (an account switch restarts the same adapter).
    private func interrupt() {
        receiveGeneration += 1
        pollTask?.cancel()
        pollTask = nil
        pollID = nil
        receiveRetryTask?.cancel()
        receiveRetryTask = nil
        receiveRetryID = nil
        // Dropping the engine ends its background sync; the persisted state
        // blob lets a later start() resume where we left off. Also breaks the
        // adapter ⇄ engine retain cycle (the engine holds this as its delegate).
        engine = nil
    }

    public func enqueue(_ items: [ClipItem]) async {
        // Protected clips stay on this device; queueing one would only retry forever.
        let items = items.filter { !ClipSafePresentation.requiresMasking($0) }
        let generation = receiveGeneration
        clipIntents.formUnion(items.map(\.id))
        do { try await retryUploadIntents() } catch { return }
        guard !isStopped, generation == receiveGeneration,
            loadPollTokens().identityResetZones == nil
        else {
            return
        }
        guard !isPaused, !outboundFailures.contains(.reset),
            ensureEngine(serialization: loadSerialization())
        else {
            return
        }
        addPendingRecordZoneChanges(items.map { .saveRecord(recordID(for: $0.id)) })
    }

    func retryUploadIntents() async throws {
        for id in clipIntents {
            let operation = OutboundOperation.intent(recordID(for: id))
            do { try await store.markNeedsUpload(id: id) } catch {
                failOutbound(operation)
                throw error
            }
            clipIntents.remove(id)
            outboundFailures.remove(operation)
        }
        for id in boardIntents {
            let operation = OutboundOperation.intent(boardRecordID(for: id))
            do { try await store.markBoardNeedsUpload(id: id) } catch {
                failOutbound(operation)
                throw error
            }
            boardIntents.remove(id)
            outboundFailures.remove(operation)
        }
    }

    public func enqueueDeletion(ids: [UUID]) async {
        guard !isStopped, !isPaused, !outboundFailures.contains(.reset),
            ensureEngine(serialization: loadSerialization())
        else {
            return
        }
        addPendingRecordZoneChanges(ids.map { .deleteRecord(recordID(for: $0)) })
    }

    public func enqueue(boards: [Pinboard]) async {
        let generation = receiveGeneration
        boardIntents.formUnion(boards.map(\.id))
        do { try await retryUploadIntents() } catch { return }
        guard !isStopped, generation == receiveGeneration,
            loadPollTokens().identityResetZones == nil
        else {
            return
        }
        guard !isPaused, !outboundFailures.contains(.reset),
            ensureEngine(serialization: loadSerialization())
        else {
            return
        }
        addPendingRecordZoneChanges(boards.map { .saveRecord(boardRecordID(for: $0.id)) })
    }

    public func enqueueBoardDeletion(ids: [UUID]) async {
        guard !isStopped, !isPaused, !outboundFailures.contains(.reset),
            ensureEngine(serialization: loadSerialization())
        else {
            return
        }
        addPendingRecordZoneChanges(ids.map { .deleteRecord(boardRecordID(for: $0)) })
    }

    private func resetPolledZones(_ zones: Set<String>, generation: Int) async throws {
        guard !isStopped, generation == receiveGeneration else { throw CancellationError() }
        try await beginIdentityReset(zones: zones, interruptReceive: false)
        guard !isStopped, generation == receiveGeneration else { throw CancellationError() }
        polledResetZones.formUnion(zones)
        if hasActiveEngine {
            addPendingDatabaseChanges(
                zones.map {
                    .saveZone(
                        CKRecordZone(
                            zoneID: .init(zoneName: $0, ownerName: CKCurrentUserDefaultName)))
                })
        }
    }

    func beginIdentityReset(zones: Set<String>, interruptReceive: Bool = true) async throws {
        if interruptReceive {
            receiveGeneration += 1
            pollTask?.cancel()
            pollTask = nil
            pollID = nil
            receiveRetryTask?.cancel()
            receiveRetryTask = nil
            receiveRetryID = nil
        }
        var tokens = loadPollTokens()
        tokens.database = nil
        for zone in zones { tokens.zones[zone] = nil }
        tokens.identityResetZones = (tokens.identityResetZones ?? []).union(zones)
        pollTokens = tokens
        _ = try await completeIdentityReset()
    }

    @discardableResult
    func completeIdentityReset() async throws -> Set<String> {
        let generation = receiveGeneration
        var tokens = loadPollTokens()
        guard let zones = tokens.identityResetZones, !zones.isEmpty else { return [] }
        do {
            try tokens.save(to: pollStateStore)  // Durable intent before local identity writes.
            if zones.contains(zoneID.zoneName) { try await store.forgetAllSyncFields() }
            if zones.contains(boardZoneID.zoneName) { try await store.forgetAllBoardSyncFields() }
            guard !isStopped, generation == receiveGeneration else { throw CancellationError() }
            tokens.identityResetZones = nil
            try savePollTokens(tokens)
            outboundFailures.remove(.reset)
            return zones
        } catch {
            if isStopped { throw CancellationError() }
            failOutbound(.reset)
            throw error
        }
    }

    // MARK: - Engine lifecycle

    private var hasActiveEngine: Bool {
        engine != nil || (engineBridge?.hasEngine() ?? false)
    }

    @discardableResult
    private func ensureEngine(serialization: CKSyncEngine.State.Serialization?) -> Bool {
        guard !isStopped else { return false }
        if engineBridge != nil { return true }
        if engine != nil { return true }
        let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        let configuration = CKSyncEngine.Configuration(
            database: database,
            stateSerialization: serialization,
            delegate: self)
        self.engine = CKSyncEngine(configuration)
        return true
    }

    private func recordID(for id: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: id.uuidString, zoneID: zoneID)
    }

    private func boardRecordID(for id: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: id.uuidString, zoneID: boardZoneID)
    }

}

// MARK: - Explicit pull (hosts that receive no push)

extension CKSyncEngineAdapter {
    private func loadPollTokens() -> SyncPollTokens {
        if let pollTokens { return pollTokens }
        let loaded = SyncPollTokens.load(from: pollStateStore)
        pollTokens = loaded
        return loaded
    }

    private func savePollTokens(_ tokens: SyncPollTokens) throws {
        try tokens.save(to: pollStateStore)
        pollTokens = tokens
    }

    /// Asks the SERVER whether our zones changed, and pulls + applies what did.
    /// One `databaseChanges` round-trip when idle; zone pulls only when the
    /// server reports news. Fetched batches flow through `applyFetched` — the
    /// exact code path the engine's own push-fed fetches use — so the two
    /// delivery mechanisms can never disagree on semantics. Zone-not-found is
    /// first-run (sendChanges creates the zones) and skips silently; an expired
    /// token drops to a full re-scan, which the LWW upserts make idempotent.
    private func pollRemoteChanges() async throws {
        if let pollTask { return try await pollTask.value }
        let id = UUID()
        let task = Task { try await self.performPoll() }
        pollID = id
        pollTask = task
        defer {
            if pollID == id {
                pollTask = nil
                pollID = nil
            }
        }
        try await task.value
    }

    private func performPoll() async throws {
        let generation = receiveGeneration
        let healthRevision = receiveHealth.revision
        // Finish an interrupted reset first rather than failing every poll.
        if loadPollTokens().identityResetZones != nil { _ = try await completeIdentityReset() }
        let driver = makePullDriver(generation: generation)
        do {
            let tokens = loadPollTokens()
            let candidate = try await driver.pull(
                from: tokens,
                zones: [zoneID.zoneName, boardZoneID.zoneName],
                ignorePurge: tokens.resumingFromPurge == true && tokens.database == nil)
            guard !isStopped, generation == receiveGeneration else { throw CancellationError() }
            try savePollTokens(candidate)
            applyFailureStreak = 0
            guard receiveHealth.recover(since: healthRevision) else {
                throw SyncReceiveFailure.interruptedByNewFailure
            }
        } catch {
            if await handlePurgeErrorIfNeeded(error, generation: generation) {
                throw CancellationError()
            }
            if case SyncReceiveFailure.apply = error { applyFailureStreak += 1 }
            if !isStopped, generation == receiveGeneration, !(error is CancellationError) {
                receiveHealth.fail(error)
                emit(.failed(receiveHealth.failure ?? .unknown))
            }
            throw error
        }
    }

    private func makePullDriver(generation: Int) -> SyncPullDriver {
        let databasePage: @Sendable (Data?) async throws -> SyncPullDriver.DatabasePage
        let zonePage: @Sendable (String, Data?) async throws -> SyncPullDriver.ZonePage
        if let pollHooks {
            databasePage = pollHooks.databasePage
            zonePage = pollHooks.zonePage
        } else {
            let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
            databasePage = { token in
                let page = try await database.databaseChanges(
                    since: SyncPollTokens.unarchive(token))
                let deleted = CloudKitSyncPolicy.mergeZoneDeletions(
                    page.deletions.map {
                        ($0.zoneID.zoneName, CloudKitSyncPolicy.zoneDeletionReason(from: $0.reason))
                    })
                return .init(
                    changedZones: Set(page.modifications.map { $0.zoneID.zoneName }),
                    deletedZones: deleted,
                    token: try Self.archiveCheckpoint(page.changeToken), moreComing: page.moreComing
                )
            }
            zonePage = { zone, token in
                let id = CKRecordZone.ID(zoneName: zone, ownerName: CKCurrentUserDefaultName)
                let page = try await database.recordZoneChanges(
                    inZoneWith: id, since: SyncPollTokens.unarchive(token))
                let records = page.modificationResultsByID.values.map { result in
                    result.map(\.record).mapError { $0 as any Error }
                }
                return .init(
                    records: records, deletions: page.deletions.map(\.recordID),
                    token: try Self.archiveCheckpoint(page.changeToken), moreComing: page.moreComing
                )
            }
        }
        return SyncPullDriver(
            databasePage: databasePage,
            zonePage: zonePage,
            apply: { [weak self] records, deletions in
                guard let self else { throw CancellationError() }
                try await self.applyPolled(
                    records: records, deletions: deletions, generation: generation)
            },
            resetZones: { [weak self] zones in
                guard let self else { throw CancellationError() }
                try await self.resetPolledZones(zones, generation: generation)
            },
            skipped: { [weak self] count in await self?.recordSkippedRecords(count) })
    }

    var hasReceiveRetryScheduled: Bool { receiveRetryTask != nil }

    private func scheduleReceiveRecovery(after error: any Error) {
        guard hasActiveEngine, receiveRetryTask == nil, SyncReceiveRecovery.shouldRetry(error)
        else {
            return
        }
        let id = UUID()
        receiveRetryID = id
        receiveRetryTask = Task { [weak self] in
            let recovered = await SyncReceiveRecovery.run(after: error) { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.pollRemoteChanges()
            }
            await self?.finishReceiveRecovery(id: id, recovered: recovered)
        }
    }

    private func finishReceiveRecovery(id: UUID, recovered: Bool) async {
        guard receiveRetryID == id else { return }
        receiveRetryTask = nil
        receiveRetryID = nil
        if recovered {
            if hasActiveEngine {
                do { try await reenqueuePendingWork() } catch { failOutbound(.pending) }
            }
            await emitCurrentStatus()
        }
    }

    private static func archiveCheckpoint(_ token: CKServerChangeToken) throws -> Data {
        guard let data = SyncPollTokens.archive(token) else {
            throw SyncReceiveFailure.checkpointEncoding
        }
        return data
    }

    private func recordSkippedRecords(_ count: Int) {
        diagnostics?.record("Sync", "\(count) fetched changes could not be read and were skipped.")
    }

    private func applyPolled(
        records: [CKRecord], deletions: [CKRecord.ID], generation: Int
    ) async throws {
        guard !isStopped, generation == receiveGeneration else { throw CancellationError() }
        try await applyFetched(
            records: records, deletions: deletions,
            retainingApplyFailures: applyFailureStreak < Self.applyRetryLimit)
    }

}

// MARK: - Engine bridge and purge handling

extension CKSyncEngineAdapter {
    private func addPendingDatabaseChanges(_ changes: [CKSyncEngine.PendingDatabaseChange]) {
        if let engineBridge {
            engineBridge.addDatabaseChanges(changes)
        } else {
            engine?.state.add(pendingDatabaseChanges: changes)
        }
    }

    private func addPendingRecordZoneChanges(_ changes: [CKSyncEngine.PendingRecordZoneChange]) {
        if let engineBridge {
            engineBridge.addRecordZoneChanges(changes)
        } else {
            engine?.state.add(pendingRecordZoneChanges: changes)
        }
    }

    private func removePendingRecordZoneChanges(_ changes: [CKSyncEngine.PendingRecordZoneChange]) {
        if let engineBridge {
            engineBridge.removeRecordZoneChanges(changes)
        } else {
            engine?.state.remove(pendingRecordZoneChanges: changes)
        }
    }

    private func currentPendingRecordZoneChanges() -> [CKSyncEngine.PendingRecordZoneChange] {
        if let engineBridge {
            return engineBridge.pendingRecordZoneChanges()
        }
        return engine?.state.pendingRecordZoneChanges ?? []
    }

    private func clearPendingEngineChanges() {
        if let engineBridge {
            engineBridge.clearPendingChanges()
            return
        }
        guard let engine else { return }
        let dbChanges = engine.state.pendingDatabaseChanges
        if !dbChanges.isEmpty { engine.state.remove(pendingDatabaseChanges: dbChanges) }
        let zoneChanges = engine.state.pendingRecordZoneChanges
        if !zoneChanges.isEmpty { engine.state.remove(pendingRecordZoneChanges: zoneChanges) }
    }

    private func fetchEngineChanges() async throws {
        if let engineBridge {
            try await engineBridge.fetchChanges()
        } else {
            try await engine?.fetchChanges()
        }
    }

    private func sendEngineChanges() async throws {
        if let engineBridge {
            try await engineBridge.sendChanges()
        } else {
            try await engine?.sendChanges()
        }
    }

    private func queueZonesAfterPoll(needsInitialZoneSave: Bool, resetZones: Set<String>) {
        let zonesToSave: [CKRecordZone.ID]
        if needsInitialZoneSave {
            zonesToSave = [zoneID, boardZoneID]
        } else if !resetZones.isEmpty {
            zonesToSave = resetZones.sorted().map {
                CKRecordZone.ID(zoneName: $0, ownerName: CKCurrentUserDefaultName)
            }
        } else {
            zonesToSave = []
        }
        guard !zonesToSave.isEmpty else { return }
        addPendingDatabaseChanges(zonesToSave.map { .saveZone(CKRecordZone(zoneID: $0)) })
    }

    private func clearResumingFromPurgeIfNeeded() throws {
        guard loadPollTokens().resumingFromPurge == true, !isPaused else { return }
        var tokens = loadPollTokens()
        tokens.resumingFromPurge = nil
        try savePollTokens(tokens)
    }

    private func handlePurgeErrorIfNeeded(_ error: any Error, generation: Int) async -> Bool {
        guard !isStopped, generation == receiveGeneration else { return isStopped }
        if case SyncReceiveFailure.zonePurged(let zones) = error {
            await handlePurgedZones(zones)
            return true
        }
        if CloudKitSyncPolicy.missingZoneKind(for: error) == .userDeleted {
            await handlePurgedZones([zoneID.zoneName, boardZoneID.zoneName])
            return true
        }
        return false
    }

    func handlePurgedZones(_ zones: Set<String>) async {
        guard !isStopped else { return }
        isStopped = true
        clearPendingEngineChanges()
        removeAllStagedAssets()
        interrupt()
        diagnostics?.record(
            "Sync",
            "iCloud data was deleted — sync turned off on this device; local clips remain.")
        emit(.paused(.iCloudDataDeleted))
    }

    func trackStagedAsset(for record: CKRecord) {
        if let asset = record["contentAsset"] as? CKAsset, let url = asset.fileURL {
            stagedAssetURLs.insert(url)
        }
    }

    private func removeStagedAsset(for record: CKRecord) {
        guard let asset = record["contentAsset"] as? CKAsset, let url = asset.fileURL else {
            return
        }
        stagedAssetURLs.remove(url)
        ClipRecordMapper.removeStagedAsset(at: url)
    }

    private func removeAllStagedAssets() {
        let urls = stagedAssetURLs
        stagedAssetURLs.removeAll()
        for url in urls { ClipRecordMapper.removeStagedAsset(at: url) }
    }

    var hasLiveEngine: Bool { engine != nil }

    /// The engine's persisted state, or nil to start from scratch. State that
    /// no longer decodes is not fatal (the engine re-fetches everything), but
    /// a full re-fetch must not happen without a trace.
    func loadSerialization() -> CKSyncEngine.State.Serialization? {
        guard let data = stateStore.load() else { return nil }
        do {
            return try stateDecoder.decode(CKSyncEngine.State.Serialization.self, from: data)
        } catch {
            diagnostics?.record(
                "Sync", "Saved sync state could not be read; starting with a fresh fetch.")
            return nil
        }
    }
}

// MARK: - Durable work and status

extension CKSyncEngineAdapter {
    private func emit(_ status: SyncStatus) {
        onStatus?(status)
    }

    /// Recompute and emit the resting status after a cycle: paused if CloudKit
    /// reported the account is full, otherwise pending(N) or up-to-date.
    func emitCurrentStatus() async {
        guard !isStopped else { return }
        if isPaused {
            emit(.paused(.iCloudFull))
            return
        }
        if let receiveFailure = receiveHealth.failure {
            emit(.failed(receiveFailure))
            return
        }
        if loadPollTokens().identityResetZones != nil {
            emit(outboundFailures.contains(.reset) ? .failed(.unknown) : .syncing)
            return
        }
        if statePersistenceFailed {
            emit(.failed(.unknown))
            return
        }
        if pollTask != nil {
            emit(.syncing)
            return
        }
        do {
            let pending = try await outbound.pendingCount()
            guard !isStopped else { return }
            outboundFailures.remove(.pending)
            if pending == 0 {
                outboundFailures = outboundFailures.filter {
                    switch $0 {
                    case .preparation, .acknowledgement, .conflict: return false
                    default: return true
                    }
                }
            }
            guard outboundFailures.isEmpty else {
                emit(.failed(.unknown))
                return
            }
            emit(pending > 0 ? .pending(pending) : .upToDate(at: Date()))
        } catch { failOutbound(.pending) }
    }

    /// Re-registers everything the local store still considers unsynced — used
    /// on a fresh start, after sign-in, and after a server zone reset.
    private func reenqueuePendingWork() async throws {
        let work = try await outbound.pending()
        guard !isStopped, hasActiveEngine else { throw CancellationError() }
        addRetries(work.changes(clipZoneID: zoneID, boardZoneID: boardZoneID))
    }

    /// Automatic registrations go through here so none overrides a queued deletion.
    private func addRetries(_ changes: [CKSyncEngine.PendingRecordZoneChange]) {
        addPendingRecordZoneChanges(
            SyncPendingWork.retryChanges(
                changes, pendingChanges: currentPendingRecordZoneChanges()))
    }

    /// Re-adds saves whose rows the local store still considers dirty and
    /// deletions for any retracted records (e.g. remote secrets). A replaced
    /// engine is not a failure: the next start re-enqueues everything.
    private func requeueStillDirty(
        _ recordIDs: Set<CKRecord.ID>, into engine: CKSyncEngine
    ) async throws {
        guard !recordIDs.isEmpty, self.engine === engine else { return }
        let dirty = try await outbound.stillDirty(recordIDs)
        let deletions = try await outbound.stillPendingDeletions(recordIDs)
        guard self.engine === engine else { return }
        let saves = dirty.subtracting(deletions).map {
            CKSyncEngine.PendingRecordZoneChange.saveRecord($0)
        }
        let deletes = deletions.map {
            CKSyncEngine.PendingRecordZoneChange.deleteRecord($0)
        }
        addRetries(saves + deletes)
    }

    /// Drop pending `.saveRecord` changes the store no longer wants uploaded. A
    /// resumed engine state can carry stale saves (e.g. a record uploaded under
    /// a state the engine then lost track of) that no provider can build — the
    /// send queue would jam on empty batches forever. Deletions are left alone:
    /// their record names are tombstones tracked separately from the clip rows.
    private func reconcilePendingChanges() async throws {
        let work = try await outbound.pending()
        guard !isStopped, hasActiveEngine else { throw CancellationError() }
        let stale = work.staleSaveChanges(
            in: currentPendingRecordZoneChanges(),
            clipZoneID: zoneID,
            boardZoneID: boardZoneID)
        guard !stale.isEmpty else { return }
        removePendingRecordZoneChanges(stale)
    }

}

// MARK: - Unreadable clip restore

extension CKSyncEngineAdapter {
    /// Once per process when it gets an answer; a failure retries on the next start.
    func restoreUnreadableSyncedClips(afterReceiveFailure: Bool = false) async {
        guard !afterReceiveFailure, !restoredUnreadableClips,
            loadPollTokens().identityResetZones == nil
        else { return }
        let generation = receiveGeneration
        let containerIdentifier = containerIdentifier
        func repair(
            _ damaged: @escaping @Sendable () async throws -> [UUID],
            apply: @escaping @Sendable ([CKRecord]) async throws -> Void
        ) -> SyncUnreadableRepair {
            SyncUnreadableRepair(
                zoneID: zoneID,
                unreadable: damaged,
                fetch: fetchRecords ?? { ids in
                    try await CKContainer(identifier: containerIdentifier)
                        .privateCloudDatabase.records(for: ids)
                },
                apply: apply)
        }
        do {
            _ = try await repair { [store] in
                try await store.syncedClipIDsMissingHash()
            } apply: { [weak self] records in
                guard let self else { throw CancellationError() }
                try await self.restoreBlankedHashes(from: records, generation: generation)
            }.run()
            let outcome = try await repair { [store] in
                try await store.unrecoverableSyncedClipIDs()
            } apply: { [weak self] records in
                guard let self else { throw CancellationError() }
                try await self.applyRestored(records, generation: generation)
            }.run()
            restoredUnreadableClips = true
            guard let outcome else { return }
            diagnostics?.record(
                "Sync",
                "Restored \(outcome.restored) unreadable clip(s) from iCloud; "
                    + "\(outcome.remaining) still can't be opened.")
        } catch is CancellationError {
        } catch {
            diagnostics?.record(
                "Sync", "Unreadable clips could not be restored from iCloud; retrying next start.")
        }
    }

    /// Not a full re-apply: that would also bring back an older last-used date.
    private func restoreBlankedHashes(from records: [CKRecord], generation: Int) async throws {
        for record in records {
            guard generation == receiveGeneration else { throw CancellationError() }
            guard let (item, content) = ClipRecordMapper.decode(record), !item.contentHash.isEmpty
            else { continue }
            // That older version also stored long text as a file, so this one
            // needs its content back too.
            if case .text = content, record["contentAsset"] != nil {
                try await applyRestored([record], generation: generation)
                continue
            }
            try await store.restoreBlankedHash(
                id: item.id, contentHash: item.contentHash,
                sourceDeviceName: item.sourceDeviceName)
        }
    }

    private func applyRestored(_ records: [CKRecord], generation: Int) async throws {
        guard generation == receiveGeneration else { throw CancellationError() }
        try await applyFetched(records: records, deletions: [], retainingApplyFailures: false)
    }
}

// MARK: - CKSyncEngineDelegate

extension CKSyncEngineAdapter: CKSyncEngineDelegate {
    public func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard !isStopped, engine === syncEngine, !outboundFailures.contains(.reset),
            loadPollTokens().identityResetZones == nil
        else { return nil }
        let pendingChanges = syncEngine.state.pendingRecordZoneChanges
        guard !pendingChanges.isEmpty else { return nil }

        // The record provider is synchronous, but our store is async: build
        // records up front, then hand the closure a plain dictionary lookup —
        // but ONLY the records this batch's pending changes actually
        // reference, so a large backlog is hydrated (and decrypted) one batch
        // at a time, never in full. CKRecord is not Sendable, so the
        // prefetched map crosses into the closure inside an unchecked box —
        // safe, as it is read-only.
        let saveIDs = pendingChanges.compactMap { change -> CKRecord.ID? in
            guard case .saveRecord(let id) = change else { return nil }
            return id
        }
        let built: [CKRecord.ID: CKRecord]
        let unreadable: Set<CKRecord.ID>
        let tooLarge: Set<CKRecord.ID>
        do {
            let prepared = try await outbound.prepare(saveIDs)
            built = prepared.records
            unreadable = prepared.unreadable
            tooLarge = prepared.tooLarge
            guard !isStopped, engine === syncEngine else {
                for record in built.values { removeStagedAsset(for: record) }
                return nil
            }
            for record in built.values { trackStagedAsset(for: record) }
            outboundFailures.remove(.preparation)
        } catch {
            failOutbound(.preparation)
            return nil  // Returning a batch with nil providers would drop real work.
        }
        if !tooLarge.isEmpty {
            syncEngine.state.remove(pendingRecordZoneChanges: tooLarge.map { .saveRecord($0) })
            diagnostics?.record(
                "Sync",
                "\(tooLarge.count) clip(s) too large for iCloud stay on this device.")
        }
        // CKSyncEngine drops a save whose provider returns nil; the durable dirty
        // row re-enqueues it next cycle, so only the count is surfaced here.
        reportUnreadableUploads(unreadable)
        let missing = saveIDs.count(where: {
            built[$0] == nil && !unreadable.contains($0) && !tooLarge.contains($0)
        })
        if missing > 0 {
            diagnostics?.record(
                "Sync",
                "\(missing) pending upload(s) had no sendable local row; retrying next cycle.")
        }
        let records = UncheckedSendableBox(built)
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pendingChanges) {
            recordID in records.value[recordID]
        }
    }

    /// Each poll retries the same rows, so only a newly unreadable one is logged.
    private func reportUnreadableUploads(_ unreadable: Set<CKRecord.ID>) {
        guard !unreadable.isSubset(of: reportedUnreadableUploads) else { return }
        reportedUnreadableUploads.formUnion(unreadable)
        diagnostics?.record(
            "Sync",
            "\(unreadable.count) pending upload(s) could not be read locally and were skipped; the rest continue."
        )
    }

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine else { return }
        switch event {
        case .stateUpdate(let event):
            do {
                try stateStore.save(stateEncoder.encode(event.stateSerialization))
                statePersistenceFailed = false
            } catch {
                if !statePersistenceFailed {
                    diagnostics?.record(
                        "Sync", "Sync state could not be persisted; recovery remains pending.")
                }
                statePersistenceFailed = true
                emit(.failed(.unknown))
            }
        case .accountChange(let event):
            await handleAccountChange(event, syncEngine: syncEngine)
        case .fetchedDatabaseChanges(let event):
            await handleFetchedDatabaseChanges(event, syncEngine: syncEngine)
        case .fetchedRecordZoneChanges(let event):
            await handleFetchedRecordZoneChanges(event, syncEngine: syncEngine)
        case .sentRecordZoneChanges(let event):
            await handleSentRecordZoneChanges(event, syncEngine: syncEngine)
        case .willFetchChanges, .willSendChanges:
            emit(.syncing)
        case .didFetchChanges, .didSendChanges:
            await emitCurrentStatus()
        default:
            // sentDatabaseChanges, will/didFetchRecordZoneChanges: no status change.
            break
        }
    }

    /// `start()` already emits the status for its own failures; this restart
    /// has no caller to report to, so the failure is at least recorded. Being
    /// superseded by a newer reset is not a failure.
    func restartAfterAccountSwitch() async {
        do {
            try await start()
        } catch is CancellationError {
        } catch {
            diagnostics?.record(
                "Sync",
                "Sync could not restart after the iCloud account changed; it retries on the next launch or poll."
            )
        }
    }

    private func handleAccountChange(
        _ event: CKSyncEngine.Event.AccountChange, syncEngine: CKSyncEngine
    ) async {
        switch event.changeType {
        case .signIn:
            emit(.syncing)
            syncEngine.state.add(pendingDatabaseChanges: [
                .saveZone(CKRecordZone(zoneID: zoneID)),
                .saveZone(CKRecordZone(zoneID: boardZoneID))
            ])
            do {
                _ = try await completeIdentityReset()
                try await reenqueuePendingWork()
            } catch { failOutbound(.pending) }
        case .signOut, .switchAccounts:
            // Old-account callbacks must not restore identities after reset.
            interrupt()
            // Forget the old account's record identities; keep local history.
            do {
                try await beginIdentityReset(zones: [zoneID.zoneName, boardZoneID.zoneName])
                emit(.idle)
            } catch {
                failOutbound(.reset)
                return
            }
            // A new account can sync now; a signed-out one waits for sign-in.
            if case .switchAccounts = event.changeType {
                Task { await self.restartAfterAccountSwitch() }
            }
        @unknown default:
            break
        }
    }

    private func handleFetchedDatabaseChanges(
        _ event: CKSyncEngine.Event.FetchedDatabaseChanges, syncEngine: CKSyncEngine
    ) async {
        let deletions = event.deletions.map {
            ($0.zoneID.zoneName, CloudKitSyncPolicy.zoneDeletionReason(from: $0.reason))
        }
        await handleFetchedDatabaseDeletions(deletions)
    }

    func handleFetchedDatabaseDeletions(
        _ deletions: [(zoneName: String, reason: CloudKitSyncPolicy.ZoneDeletionReason)]
    ) async {
        let owned: Set<String> = [zoneID.zoneName, boardZoneID.zoneName]
        let relevant = deletions.filter { owned.contains($0.zoneName) }
        guard !relevant.isEmpty else { return }
        let purged = Set(
            relevant.compactMap {
                CloudKitSyncPolicy.zoneDeletionAction(for: $0.reason) == .pauseForPurge
                    ? $0.zoneName : nil
            })
        if !purged.isEmpty {
            let tokens = loadPollTokens()
            if !(tokens.resumingFromPurge == true && tokens.database == nil) {
                await handlePurgedZones(purged)
                return
            }
        }
        let resettable = Set(
            relevant.compactMap {
                CloudKitSyncPolicy.zoneDeletionAction(for: $0.reason) == .resetAndRecreate
                    ? $0.zoneName : nil
            })
        guard !resettable.isEmpty else { return }
        do { try await beginIdentityReset(zones: resettable) } catch {
            failOutbound(.reset)
            return
        }
        addPendingDatabaseChanges([
            .saveZone(CKRecordZone(zoneID: zoneID)),
            .saveZone(CKRecordZone(zoneID: boardZoneID))
        ])
        do { try await reenqueuePendingWork() } catch { failOutbound(.pending) }
    }

    private func handleFetchedRecordZoneChanges(
        _ event: CKSyncEngine.Event.FetchedRecordZoneChanges, syncEngine: CKSyncEngine
    ) async {
        let generation = receiveGeneration
        let records = event.modifications.map(\.record)
        var applyError: (any Error)?
        do {
            try await applyFetched(records: records, deletions: event.deletions.map(\.recordID))
        } catch {
            applyError = error
        }
        guard generation == receiveGeneration, !(applyError is CancellationError) else { return }
        // An applied clip can come back dirty (its membership rebuild dropped
        // a board whose local deletion is still pending). No full re-enqueue
        // follows a push-fed fetch, so register those saves here instead of
        // leaving them for the next explicit start — also when only part of
        // the page applied, since its other changes have already committed.
        let clipZoneName = zoneID.zoneName
        let fetchedClips = Set(
            records.map(\.recordID).filter { $0.zoneID.zoneName == clipZoneName })
        if !isPaused, !outboundFailures.contains(.reset) {
            do { try await requeueStillDirty(fetchedClips, into: syncEngine) } catch {
                failOutbound(.pending)
            }
        }
        guard let applyError, generation == receiveGeneration else { return }
        // The engine may persist its opaque fetch token regardless. The
        // independent poll checkpoint has NOT moved and can replay it.
        receiveHealth.fail(applyError)
        emit(.failed(receiveHealth.failure ?? .unknown))
        scheduleReceiveRecovery(after: applyError)
    }

    /// Applies a batch of fetched changes to the local store — shared by the
    /// engine's event handler (push-fed fetches) and `pollRemoteChanges()` (the
    /// explicit pull for hosts that receive no push). Local apply failures throw
    /// while `retainingApplyFailures`, keeping the poll checkpoint for replay;
    /// undecodable records are skipped. Diagnostics carry counts only.
    func applyFetched(
        records: [CKRecord], deletions: [CKRecord.ID], retainingApplyFailures: Bool = true
    ) async throws {
        var decodeFailures = 0
        var clips: [RemoteClipChange] = []
        var boards: [RemoteBoardChange] = []
        for record in records {
            if record.recordType == BoardRecordMapper.recordType {
                if let board = BoardRecordMapper.decode(record) {
                    boards.append(
                        RemoteBoardChange(
                            board: board,
                            systemFields: BoardRecordMapper.encodeSystemFields(record)))
                } else {
                    decodeFailures += 1
                }
                continue
            }
            guard let decoded = ClipRecordMapper.decode(record) else {
                decodeFailures += 1
                continue
            }
            // Membership rides the clip record, so it follows the same
            // last-writer-wins decision: a stale remote must not overwrite a
            // newer local board set. The store applies it only when the remote
            // won, which is the `applied == false` skip that used to live here.
            clips.append(
                RemoteClipChange(
                    item: decoded.item, content: decoded.content,
                    systemFields: ClipRecordMapper.encodeSystemFields(record),
                    boardIDs: Set(ClipRecordMapper.boardIDs(from: record))))
        }
        let boardZone = boardZoneID.zoneName
        let deletionIDs = Dictionary(
            grouping: deletions, by: { $0.zoneID.zoneName == boardZone }
        )
        .mapValues { $0.map(\.recordName) }

        // One transaction for the page instead of two per record. Undecodable
        // records never reach the store and a replay cannot decode them either,
        // so they are counted and skipped rather than retained.
        var applyFailures = 0
        do {
            let summary = try await store.applyRemoteChanges(
                clips: clips, boards: boards,
                clipDeletions: deletionIDs[false] ?? [], boardDeletions: deletionIDs[true] ?? [])
            applyFailures = summary.failed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            applyFailures = clips.count + boards.count + deletions.count
        }
        if decodeFailures + applyFailures > 0 {
            diagnostics?.record(
                "Sync",
                "Fetched \(records.count + deletions.count) changes; "
                    + "\(decodeFailures) failed to decode, \(applyFailures) failed to apply.")
        }
        if applyFailures > 0, retainingApplyFailures {
            throw SyncReceiveFailure.apply(applyFailures)
        }
    }

    private func handleSentRecordZoneChanges(
        _ event: CKSyncEngine.Event.SentRecordZoneChanges, syncEngine: CKSyncEngine
    ) async {
        let failedSaves = event.failedRecordSaves.map { ($0.record, $0.error) }
        let failedDeletes = event.failedRecordDeletes.map { ($0.key, $0.value) }
        if await handleSentBatchPurgeIfNeeded(
            savedRecords: event.savedRecords, failedSaves: failedSaves, failedDeletes: failedDeletes
        ) {
            return
        }
        var acknowledged: Set<CKRecord.ID> = []
        for record in event.savedRecords {
            let operation = OutboundOperation.acknowledgement(record.recordID)
            defer {
                if let asset = record["contentAsset"] as? CKAsset, let url = asset.fileURL {
                    stagedAssetURLs.remove(url)
                }
            }
            do {
                try await outbound.acknowledge(record)
                acknowledged.insert(record.recordID)
                outboundFailures.remove(operation)
            } catch {
                failOutbound(operation)
                // Durable dirty row retries on the next explicit start. Do not
                // hot-loop successful cloud uploads against a failing local DB.
            }
        }
        let alreadyGone = event.failedRecordDeletes.compactMap { recordID, error in
            CloudKitSyncPolicy.deletionIsComplete(for: error.code) ? recordID : nil
        }
        for recordID in event.deletedRecordIDs + alreadyGone {
            let operation = OutboundOperation.acknowledgement(recordID)
            do {
                try await outbound.acknowledgeDeletion(recordID)
                outboundFailures.remove(operation)
            } catch {
                failOutbound(operation)
                // Tombstone survives for the next explicit start.
            }
        }
        // A late successful acknowledgement can leave a newer local edit dirty.
        if !acknowledged.isEmpty {
            do { try await requeueStillDirty(acknowledged, into: syncEngine) } catch {
                failOutbound(.pending)
            }
        }
        for failure in event.failedRecordSaves {
            await handleFailedSave(
                record: failure.record, error: failure.error)
        }
    }

    @discardableResult
    func handleSentBatchPurgeIfNeeded(
        savedRecords: [CKRecord] = [],
        failedSaves: [(record: CKRecord, error: CKError)],
        failedDeletes: [(recordID: CKRecord.ID, error: CKError)]
    ) async -> Bool {
        var purgedZones: Set<String> = []
        for save in failedSaves
        where CloudKitSyncPolicy.failedSaveRecovery(for: save.error.code) == .pauseForPurge {
            purgedZones.insert(save.record.recordID.zoneID.zoneName)
        }
        for delete in failedDeletes
        where CloudKitSyncPolicy.failedDeleteIndicatesPurge(for: delete.error.code) {
            purgedZones.insert(delete.recordID.zoneID.zoneName)
        }
        guard !purgedZones.isEmpty else { return false }
        for record in savedRecords { removeStagedAsset(for: record) }
        for save in failedSaves { removeStagedAsset(for: save.record) }
        await handlePurgedZones(purgedZones)
        return true
    }

    func handleFailedSave(record: CKRecord, error: CKError) async {
        // CloudKit has finished this save attempt; remove any staged asset file.
        defer { removeStagedAsset(for: record) }
        guard !isStopped else { return }
        let recordID = record.recordID
        switch CloudKitSyncPolicy.failedSaveRecovery(for: error.code) {
        case .resolveConflict:
            let operation = OutboundOperation.conflict(recordID)
            do {
                guard let serverRecord = error.serverRecord else {
                    throw SyncOutboundFailure.invalidRecord
                }
                let needsSend = try await outbound.resolveConflict(serverRecord)
                let pendingDeletions = try await outbound.stillPendingDeletions([recordID])
                outboundFailures.remove(operation)
                outboundFailures.remove(.acknowledgement(recordID))
                if !pendingDeletions.isEmpty {
                    addRetries(pendingDeletions.map { .deleteRecord($0) })
                } else if needsSend {
                    addRetries([.saveRecord(recordID)])
                }
            } catch {
                failOutbound(operation)
                // The durable row retries on the next explicit start, not an
                // unbounded cloud-write loop or a fabricated local-wins result.
            }
        case .recreateZone:
            // Recreate the failed record's own zone, then retry it.
            diagnostics?.record(
                "Sync",
                "Sync zone was missing (CKError \(error.code.rawValue)); recreating and retrying."
            )
            addPendingDatabaseChanges([.saveZone(CKRecordZone(zoneID: recordID.zoneID))])
            addRetries([.saveRecord(recordID)])
        case .pauseForPurge:
            await handlePurgedZones([recordID.zoneID.zoneName])
        case .pauseForQuota:
            diagnostics?.record("Sync", "iCloud storage is full — uploads paused.")
            isPaused = true
            emit(.paused(.iCloudFull))
        case .deferToEngine:
            // Transient (network, rate limit, server busy): CKSyncEngine retries
            // on its own — nothing to do.
            break
        }
    }
}

/// Read-only handoff of a non-`Sendable` payload into a `Sendable` closure.
private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
