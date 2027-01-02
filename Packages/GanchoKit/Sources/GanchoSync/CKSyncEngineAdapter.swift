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
    /// The live engine's pending changes, nil while there is no engine.
    private var uploads: (any SyncUploadQueue)?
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
    private var restoredUnreadableClips = false
    /// Whether the last poll found no purge. Until then no zone is created.
    private var purgeIsRuledOut = false
    /// A yes covers the one poll that follows it. Never saved: a purge made
    /// after the yes would look the same to a later poll.
    private var nextPollFollowsYes = false
    /// Test seams for the poll; nil asks iCloud.
    private var databasePage: (@Sendable (Data?) async throws -> SyncPullDriver.DatabasePage)?
    private var zonePage: (@Sendable (String, Data?) async throws -> SyncPullDriver.ZonePage)?
    private let removeStagedAssets: @Sendable () -> Void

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
        )? = nil,
        removeStagedAssets: @escaping @Sendable () -> Void = {
            ClipRecordMapper.removeStagedAssets()
        }
    ) {
        self.store = store
        self.containerIdentifier = containerIdentifier
        self.stateStore = stateStore
        self.maxAssetBytes = maxAssetBytes
        self.onStatus = onStatus
        self.diagnostics = diagnostics
        self.pollStateStore = pollStateStore
        self.fetchRecords = fetchRecords
        self.removeStagedAssets = removeStagedAssets
    }

    // MARK: - SyncEngine boundary

    public func start() async throws {
        guard !isStopped else { throw CancellationError() }
        let generation = receiveGeneration
        isPaused = false
        // Staged CKAsset files are plaintext clip content; each is deleted the
        // moment its record is reported sent. Sweep the stragglers a crash or
        // a failed send left behind — age-gated, so files a not-yet-sent batch
        // still needs are untouched.
        ClipRecordMapper.sweepStagedAssets()
        try await completeIdentityReset()
        try await retryUploadIntents()
        guard generation == receiveGeneration else { throw CancellationError() }
        emit(.syncing)
        // A REAL server check, then the engine's own cycle. The engine's
        // `fetchChanges()` only fetches zones IT believes have news — a
        // belief fed exclusively by push (verified: an explicit
        // `FetchChangesOptions(scope: .zoneIDs)` is a filter over that same
        // list, and the engine logs "no zone IDs needing to be fetched" and
        // skips the server). On a host that receives no push — the macOS
        // menu-bar agent — that list is permanently empty and remote clips
        // never arrive. `pollRemoteChanges()` asks the server directly
        // (one tiny database-changes call when idle) and applies through
        // the same code path as the engine's fetch events.
        // It runs before the engine exists, because an engine uploads on its
        // own and this is where a purge is found out.
        // A receive failure must not also hold back this device's uploads.
        var receiveError: (any Error)?
        do { try await pollRemoteChanges() } catch { receiveError = error }
        guard generation == receiveGeneration, let engine = ensureEngine() else {
            throw CancellationError()
        }
        if let receiveError { scheduleReceiveRecovery(after: receiveError) }
        try await runCycle(engine, generation: generation, receiveError: receiveError)
        await emitCurrentStatus()
    }

    private func runCycle(
        _ engine: CKSyncEngine, generation: Int, receiveError: (any Error)?
    ) async throws {
        do {
            try await reenqueuePendingWork()
            try await reconcilePendingChanges()
            outboundFailures.remove(.pending)
        } catch {
            failOutbound(.pending)
            throw error
        }
        guard generation == receiveGeneration else { throw CancellationError() }
        do {
            // Before the re-enqueue below, so a restored dirty clip uploads this cycle.
            await restoreUnreadableSyncedClips(afterReceiveFailure: receiveError != nil)
            guard generation == receiveGeneration else { throw CancellationError() }
            try await reenqueuePendingWork()
            try await engine.fetchChanges()
            guard generation == receiveGeneration else { throw CancellationError() }
            try await engine.sendChanges()
            guard generation == receiveGeneration else { throw CancellationError() }
            if let receiveError { throw receiveError }
        } catch {
            if generation == receiveGeneration, CloudKitSyncPolicy.isPurge(error) {
                stopAfterPurge()
            }
            guard generation == receiveGeneration, !(error is CancellationError) else {
                throw CancellationError()
            }
            emit(.failed(CloudKitSyncPolicy.interruption(for: error)))
            throw error
        }
    }

    // MARK: - Explicit pull (hosts that receive no push)

    /// Actor-owned cache; ``SyncPollTokens`` handles persistence.
    private var pollTokens: SyncPollTokens?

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
    func pollRemoteChanges() async throws {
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
        if loadPollTokens().identityResetZones != nil { try await completeIdentityReset() }
        let containerIdentifier = containerIdentifier
        let driver = SyncPullDriver(
            databasePage: databasePage ?? { token in
                try await Self.databasePage(since: token, container: containerIdentifier)
            },
            zonePage: zonePage ?? { zone, token in
                let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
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
            },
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
        do {
            let followsYes = nextPollFollowsYes
            nextPollFollowsYes = false
            var candidate = try await driver.pull(
                from: loadPollTokens(), zones: zoneNames, followsYes: followsYes)
            guard generation == receiveGeneration else { throw CancellationError() }
            // A zone with a token exists. Saving it again could bring it back
            // after a purge that this device has not seen yet.
            candidate.zonesToCreate = loadPollTokens().zonesToCreate?
                .subtracting(candidate.zones.keys)
            try savePollTokens(candidate)
            setPurgeRuledOut(true)
            applyFailureStreak = 0
            guard receiveHealth.recover(since: healthRevision) else {
                throw SyncReceiveFailure.interruptedByNewFailure
            }
        } catch {
            if generation == receiveGeneration, CloudKitSyncPolicy.isPurge(error) {
                stopAfterPurge()
                throw CancellationError()
            }
            if case SyncReceiveFailure.apply = error { applyFailureStreak += 1 }
            if generation == receiveGeneration { setPurgeRuledOut(false) }
            if generation == receiveGeneration, !(error is CancellationError) {
                receiveHealth.fail(error)
                emit(.failed(receiveHealth.failure ?? .unknown))
            }
            throw error
        }
    }

    private func scheduleReceiveRecovery(after error: any Error) {
        guard uploads != nil, receiveRetryTask == nil, SyncReceiveRecovery.shouldRetry(error) else {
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
            do { try await reenqueuePendingWork() } catch { failOutbound(.pending) }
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
        guard generation == receiveGeneration else { throw CancellationError() }
        try await applyFetched(
            records: records, deletions: deletions,
            retainingApplyFailures: applyFailureStreak < Self.applyRetryLimit)
    }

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
        // A send already under way must not find a zone save queued earlier.
        setPurgeRuledOut(false)
        uploads = nil
        // Plaintext clip content, and this engine's sent events no longer arrive.
        removeStagedAssets()
    }

    public func enqueue(_ items: [ClipItem]) async {
        // Protected clips stay on this device; queueing one would only retry forever.
        let items = items.filter { !ClipSafePresentation.requiresMasking($0) }
        let generation = receiveGeneration
        clipIntents.formUnion(items.map(\.id))
        do { try await retryUploadIntents() } catch { return }
        guard generation == receiveGeneration, loadPollTokens().identityResetZones == nil else {
            return
        }
        guard !isPaused, !outboundFailures.contains(.reset), let uploads else { return }
        uploads.add(pendingRecordZoneChanges: items.map { .saveRecord(recordID(for: $0.id)) })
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
        guard !isPaused, !outboundFailures.contains(.reset), let uploads else { return }
        uploads.add(
            pendingRecordZoneChanges: ids.map { .deleteRecord(recordID(for: $0)) })
    }

    public func enqueue(boards: [Pinboard]) async {
        let generation = receiveGeneration
        boardIntents.formUnion(boards.map(\.id))
        do { try await retryUploadIntents() } catch { return }
        guard generation == receiveGeneration, loadPollTokens().identityResetZones == nil else {
            return
        }
        guard !isPaused, !outboundFailures.contains(.reset), let uploads else { return }
        uploads.add(
            pendingRecordZoneChanges: boards.map { .saveRecord(boardRecordID(for: $0.id)) })
    }

    public func enqueueBoardDeletion(ids: [UUID]) async {
        guard !isPaused, !outboundFailures.contains(.reset), let uploads else { return }
        uploads.add(
            pendingRecordZoneChanges: ids.map { .deleteRecord(boardRecordID(for: $0)) })
    }

    /// After an account change nothing says whether the zones may be created, so
    /// iCloud decides: a save gets `.zoneNotFound`, or `.userDeletedZone` after a purge.
    func beginIdentityReset(
        zones: Set<String>, interruptReceive: Bool = true, accountChanged: Bool = false
    ) async throws {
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
        tokens.zonesToCreate =
            accountChanged ? [] : (tokens.zonesToCreate ?? []).union(zones)
        if accountChanged { nextPollFollowsYes = false }
        tokens.database = nil
        for zone in zones { tokens.zones[zone] = nil }
        tokens.identityResetZones = (tokens.identityResetZones ?? []).union(zones)
        pollTokens = tokens
        try await completeIdentityReset()
    }

    func completeIdentityReset() async throws {
        let generation = receiveGeneration
        var tokens = loadPollTokens()
        guard let zones = tokens.identityResetZones, !zones.isEmpty else { return }
        do {
            try tokens.save(to: pollStateStore)  // Durable intent before local identity writes.
            if zones.contains(zoneID.zoneName) { try await store.forgetAllSyncFields() }
            if zones.contains(boardZoneID.zoneName) { try await store.forgetAllBoardSyncFields() }
            guard generation == receiveGeneration else { throw CancellationError() }
            tokens.identityResetZones = nil
            tokens.zonesToCreate = loadPollTokens().zonesToCreate
            try savePollTokens(tokens)
            outboundFailures.remove(.reset)
        } catch {
            failOutbound(.reset)
            throw error
        }
    }

    // MARK: - Engine lifecycle

    private func ensureEngine() -> CKSyncEngine? {
        guard !isStopped else { return nil }
        if let engine { return engine }
        let database = CKContainer(identifier: containerIdentifier).privateCloudDatabase
        let configuration = CKSyncEngine.Configuration(
            database: database,
            stateSerialization: loadSerialization(),
            delegate: self)
        let engine = CKSyncEngine(configuration)
        self.engine = engine
        attach(engine.state)
        return engine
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

    private func recordID(for id: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: id.uuidString, zoneID: zoneID)
    }

    private func boardRecordID(for id: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: id.uuidString, zoneID: boardZoneID)
    }

}

// MARK: - Deleted iCloud data

extension CKSyncEngineAdapter {
    /// Keeps every local clip and both checkpoints: a crash before the shell
    /// records the stop finds the same purge again instead of uploading.
    private func stopAfterPurge() {
        guard !isStopped else { return }
        diagnostics?.record(
            "Sync", "Gancho's iCloud data was deleted; sync is off until it is turned on again.")
        emit(.paused(.iCloudDataDeleted))
        isStopped = true
        interrupt()
    }

    func replaceDatabasePage(
        with page: @escaping @Sendable (Data?) async throws -> SyncPullDriver.DatabasePage
    ) {
        databasePage = page
    }

    func replaceZonePage(
        with page: @escaping @Sendable (String, Data?) async throws -> SyncPullDriver.ZonePage
    ) {
        zonePage = page
    }

    private var zoneNames: [String] { [zoneID.zoneName, boardZoneID.zoneName] }

    public func approveUpload() async {
        var tokens = loadPollTokens()
        // With a token iCloud can date a purge, so nothing is answered ahead.
        guard tokens.database == nil else { return }
        nextPollFollowsYes = true
        tokens.zonesToCreate = Set(zoneNames)
        pollTokens = tokens
        // After a lost write iCloud decides per zone, and may ask again.
        try? tokens.save(to: pollStateStore)
    }

    private func resetPolledZones(_ zones: Set<String>, generation: Int) async throws {
        guard generation == receiveGeneration else { throw CancellationError() }
        try await beginIdentityReset(zones: zones, interruptReceive: false)
        guard generation == receiveGeneration else { throw CancellationError() }
    }

    /// Restored engine state can hold a zone save that no poll has cleared.
    func attach(_ queue: any SyncUploadQueue) {
        uploads = queue
        setPurgeRuledOut(purgeIsRuledOut)
    }

    private func setPurgeRuledOut(_ ruledOut: Bool) {
        purgeIsRuledOut = ruledOut
        uploads?.setZoneSaves(ruledOut ? loadPollTokens().zonesToCreate ?? [] : [])
    }

    /// Records wait for the first finished poll of this account, and for a zone
    /// that is still to be created. After that iCloud itself protects a purged
    /// zone: it answers `.userDeletedZone`.
    var mayUploadRecords: Bool {
        let tokens = loadPollTokens()
        return tokens.database != nil && tokens.zonesToCreate?.isEmpty != false
    }

    /// Signing in clears the engine's pending changes, also those just queued by
    /// a first start, and the account may have been purged meanwhile.
    func accountSignedIn() async {
        emit(.syncing)
        do { try await completeIdentityReset() } catch { return }
        await pollThenUpload()
    }

    func pollThenUpload() async {
        setPurgeRuledOut(false)
        // A poll already under way may have read the database before the change.
        if let earlier = pollTask {
            _ = await earlier.result
            if pollTask == earlier { pollTask = nil }
            // Its success does not count either.
            setPurgeRuledOut(false)
        }
        do { try await pollRemoteChanges() } catch {
            scheduleReceiveRecovery(after: error)
            return
        }
        do { try await reenqueuePendingWork() } catch { failOutbound(.pending) }
    }

    /// Until this confirmation a zone save is repeated by every clean poll.
    func zonesWereSaved(_ zones: Set<String>) async {
        // Sync may have stopped and its files may be gone: never write them again.
        guard !isStopped else { return }
        var tokens = loadPollTokens()
        guard let waiting = tokens.zonesToCreate, !waiting.isDisjoint(with: zones) else { return }
        tokens.zonesToCreate = waiting.subtracting(zones)
        pollTokens = tokens
        // A lost write only saves an existing zone again after the next launch.
        try? tokens.save(to: pollStateStore)
        // Records waited for this. Adding them again also schedules a send.
        do { try await reenqueuePendingWork() } catch { failOutbound(.pending) }
    }

    /// Takes a whole batch, because a missing zone fails every record in it.
    func recreateZones(of recordIDs: [CKRecord.ID]) {
        guard let uploads, !recordIDs.isEmpty else { return }
        var tokens = loadPollTokens()
        let missing = Set(recordIDs.map(\.zoneID.zoneName))
        if !missing.isSubset(of: tokens.zonesToCreate ?? []) {
            diagnostics?.record("Sync", "Sync zone was missing; recreating and retrying.")
            tokens.zonesToCreate = (tokens.zonesToCreate ?? []).union(missing)
            for zone in missing { tokens.zones[zone] = nil }
            pollTokens = tokens
            // A lost write is found again by the next save into the missing zone.
            try? tokens.save(to: pollStateStore)
        }
        setPurgeRuledOut(purgeIsRuledOut)
        addRetries(recordIDs.map { .saveRecord($0) }, to: uploads)
    }

    private static func databasePage(
        since token: Data?, container: String
    ) async throws -> SyncPullDriver.DatabasePage {
        let since = SyncPollTokens.unarchive(token)
        // A damaged token would scan from the beginning without the driver knowing.
        guard token == nil || since != nil else { throw CKError(.changeTokenExpired) }
        let page = try await CKContainer(identifier: container).privateCloudDatabase
            .databaseChanges(since: since)
        func zones(purged: Bool) -> Set<String> {
            Set(
                page.deletions.filter { CloudKitSyncPolicy.isPurge($0.reason) == purged }
                    .map(\.zoneID.zoneName))
        }
        return .init(
            changedZones: Set(page.modifications.map { $0.zoneID.zoneName }),
            deletedZones: zones(purged: false), purgedZones: zones(purged: true),
            token: try archiveCheckpoint(page.changeToken), moreComing: page.moreComing)
    }
}

// MARK: - Durable work and status

extension CKSyncEngineAdapter {
    private func emit(_ status: SyncStatus) {
        guard !isStopped else { return }
        onStatus?(status)
    }

    /// Recompute and emit the resting status after a cycle: paused if CloudKit
    /// reported the account is full, otherwise pending(N) or up-to-date.
    func emitCurrentStatus() async {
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
        guard let queue = uploads else { return }
        let work = try await outbound.pending()
        guard uploads === queue else { throw CancellationError() }
        addRetries(work.changes(clipZoneID: zoneID, boardZoneID: boardZoneID), to: queue)
    }

    /// Automatic registrations go through here so none overrides a queued deletion.
    private func addRetries(
        _ changes: [CKSyncEngine.PendingRecordZoneChange], to queue: any SyncUploadQueue
    ) {
        queue.add(
            pendingRecordZoneChanges: SyncPendingWork.retryChanges(
                changes, pendingChanges: queue.pendingRecordZoneChanges))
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
        addRetries(saves + deletes, to: engine.state)
    }

    /// Drop pending `.saveRecord` changes the store no longer wants uploaded. A
    /// resumed engine state can carry stale saves (e.g. a record uploaded under
    /// a state the engine then lost track of) that no provider can build — the
    /// send queue would jam on empty batches forever. Deletions are left alone:
    /// their record names are tombstones tracked separately from the clip rows.
    private func reconcilePendingChanges() async throws {
        guard let queue = uploads else { return }
        let work = try await outbound.pending()
        guard uploads === queue else { throw CancellationError() }
        let stale = work.staleSaveChanges(
            in: queue.pendingRecordZoneChanges,
            clipZoneID: zoneID,
            boardZoneID: boardZoneID)
        guard !stale.isEmpty else { return }
        queue.remove(pendingRecordZoneChanges: stale)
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
        guard engine === syncEngine, mayUploadRecords, !outboundFailures.contains(.reset),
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
            guard engine === syncEngine else {
                for record in built.values { ClipRecordMapper.removeStagedAsset(for: record) }
                return nil
            }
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
        case .sentDatabaseChanges(let event):
            await zonesWereSaved(Set(event.savedZones.map(\.zoneID.zoneName)))
        case .willFetchChanges, .willSendChanges:
            emit(.syncing)
        case .didFetchChanges, .didSendChanges:
            await emitCurrentStatus()
        default:
            // will/didFetchRecordZoneChanges: no status change.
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
            await accountSignedIn()
        case .signOut, .switchAccounts:
            // Old-account callbacks must not restore identities after reset.
            interrupt()
            // Forget the old account's record identities; keep local history.
            do {
                try await beginIdentityReset(zones: Set(zoneNames), accountChanged: true)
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
        let owned = event.deletions.filter {
            [zoneID.zoneName, boardZoneID.zoneName].contains($0.zoneID.zoneName)
        }
        if owned.contains(where: { CloudKitSyncPolicy.isPurge($0.reason) }) {
            // A new engine also lists old purges, so the poll decides.
            let generation = receiveGeneration
            await pollThenUpload()
            guard generation == receiveGeneration else { return }
        }
        // A zone was reset/deleted server-side: drop the stale identities for
        // that zone and re-upload into a freshly recreated one.
        let zones = Set(
            owned.filter { !CloudKitSyncPolicy.isPurge($0.reason) }.map(\.zoneID.zoneName))
        guard !zones.isEmpty else { return }
        do { try await beginIdentityReset(zones: zones) } catch {
            failOutbound(.reset)
            return
        }
        // The reset dropped the token that lets records go out.
        await pollThenUpload()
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
        // The purge decides the whole batch: no failure in it may recreate a zone.
        let errors = event.failedRecordSaves.map(\.error) + event.failedRecordDeletes.values
        if errors.contains(where: { CloudKitSyncPolicy.isPurge($0) }) {
            stopAfterPurge()
            return
        }
        var acknowledged: Set<CKRecord.ID> = []
        for record in event.savedRecords {
            let operation = OutboundOperation.acknowledgement(record.recordID)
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
        recreateZones(
            of: event.failedRecordSaves.filter {
                CloudKitSyncPolicy.failedSaveRecovery(for: $0.error.code) == .recreateZone
            }.map(\.record.recordID))
        for failure in event.failedRecordSaves {
            await handleFailedSave(failure, syncEngine: syncEngine)
        }
    }

    private func handleFailedSave(
        _ failure: CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave,
        syncEngine: CKSyncEngine
    ) async {
        // CloudKit has finished this save attempt; remove any staged asset file.
        defer { ClipRecordMapper.removeStagedAsset(for: failure.record) }
        let recordID = failure.record.recordID
        switch CloudKitSyncPolicy.failedSaveRecovery(for: failure.error.code) {
        case .resolveConflict:
            let operation = OutboundOperation.conflict(recordID)
            do {
                guard let record = failure.error.serverRecord else {
                    throw SyncOutboundFailure.invalidRecord
                }
                let needsSend = try await outbound.resolveConflict(record)
                let pendingDeletions = try await outbound.stillPendingDeletions([recordID])
                outboundFailures.remove(operation)
                outboundFailures.remove(.acknowledgement(recordID))
                if !pendingDeletions.isEmpty {
                    addRetries(pendingDeletions.map { .deleteRecord($0) }, to: syncEngine.state)
                } else if needsSend {
                    addRetries([.saveRecord(recordID)], to: syncEngine.state)
                }
            } catch {
                failOutbound(operation)
                // The durable row retries on the next explicit start, not an
                // unbounded cloud-write loop or a fabricated local-wins result.
            }
        case .recreateZone:
            break  // Handled once for the whole batch.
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
