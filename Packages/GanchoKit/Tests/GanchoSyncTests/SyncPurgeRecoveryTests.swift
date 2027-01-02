import CloudKit
import Foundation
import GanchoKit
import Synchronization
import Testing

@testable import GanchoSync

/// What may be uploaded after a purge, a sign-in or a failed poll. The engine's
/// pending changes and the database pages are fakes, so nothing reaches iCloud.
@Suite("Uploads around a purge")
struct SyncPurgeRecoveryTests {
    private static let clips = ClipRecordMapper.zoneName
    private static let zones: Set = [ClipRecordMapper.zoneName, BoardRecordMapper.zoneName]
    private static let quiet = SyncPullDriver.DatabasePage(changedZones: [], token: Data([2]))
    private static let purged = SyncPullDriver.DatabasePage(
        changedZones: [], purgedZones: [clips], token: Data([2]))
    /// Not retried by the adapter itself, so no timer runs during a test.
    private static let failure = CKError(.permissionFailure)

    /// One device: its files and local store outlive every adapter built on them.
    private final class Device: Sendable {
        let poll = Mutex<Data?>(nil)
        let statuses = Mutex<[SyncStatus]>([])
        let cleanups = Mutex(0)
        let pollWrites = Mutex(0)
        let diagnostics = DiagnosticLog()
        let store = RecordingStore()
        let clip = ClipItem(preview: "synthetic", contentHash: "h")

        var pollStore: SyncStateStore {
            SyncStateStore(
                load: { self.poll.withLock { $0 } },
                save: { data in
                    self.pollWrites.withLock { $0 += 1 }
                    self.poll.withLock { $0 = data }
                })
        }
        var tokens: SyncPollTokens { SyncPollTokens.load(from: pollStore) }
        var wasStopped: Bool {
            statuses.withLock { $0.contains(.paused(.iCloudDataDeleted)) }
        }

        func launch(
            page: @escaping @Sendable (Data?) async throws -> SyncPullDriver.DatabasePage
        ) async -> (adapter: CKSyncEngineAdapter, queue: FakeUploadQueue) {
            await store.setPendingUpload(clip)
            let adapter = CKSyncEngineAdapter(
                store: store, containerIdentifier: "iCloud.test.gancho",
                stateStore: SyncStateStore(load: { nil }, save: { _ in }),
                onStatus: { status in self.statuses.withLock { $0.append(status) } },
                diagnostics: diagnostics, pollStateStore: pollStore,
                removeStagedAssets: { self.cleanups.withLock { $0 += 1 } })
            await adapter.replaceDatabasePage(with: page)
            await adapter.replaceZonePage { _, _ in .init(records: [], token: Data([5])) }
            return (adapter, FakeUploadQueue())
        }
    }

    @Test("A zone save outlives sign-in, a failed poll and a relaunch until iCloud confirms it")
    func zoneSaveIsKeptUntilConfirmed() async throws {
        let device = Device()
        let (adapter, queue) = await device.launch { _ in Self.quiet }
        await adapter.approveUpload()
        try await adapter.pollRemoteChanges()
        await adapter.attach(queue)
        #expect(queue.zones == Self.zones)

        queue.clear()  // What the engine does to its pending changes on sign-in.
        await adapter.accountSignedIn()
        #expect(queue.zones == Self.zones)
        #expect(queue.records == [device.clip.id.uuidString])

        await adapter.replaceDatabasePage { _ in throw Self.failure }
        await #expect(throws: CKError.self) { try await adapter.pollRemoteChanges() }
        #expect(queue.zones.isEmpty)
        await adapter.replaceDatabasePage { _ in Self.quiet }
        try await adapter.pollRemoteChanges()
        #expect(queue.zones == Self.zones)

        queue.clear()
        await adapter.zonesWereSaved([Self.clips])
        #expect(queue.records == [device.clip.id.uuidString], "its failed records are sent again")

        let (relaunched, nextQueue) = await device.launch { _ in Self.quiet }
        try await relaunched.pollRemoteChanges()
        await relaunched.attach(nextQueue)
        #expect(nextQueue.zones == [BoardRecordMapper.zoneName])
        await relaunched.zonesWereSaved([BoardRecordMapper.zoneName])
        #expect(device.tokens.zonesToCreate?.isEmpty == true)
    }

    @Test("Signing in uploads nothing until a poll finds no purge")
    func signInWaitsForACleanPoll() async throws {
        let device = Device()
        let (adapter, queue) = await device.launch { _ in throw Self.failure }
        try await adapter.beginIdentityReset(zones: Self.zones, accountChanged: true)
        await adapter.attach(queue)

        await adapter.accountSignedIn()
        #expect(queue.zones.isEmpty && queue.records.isEmpty)
        #expect(await adapter.mayUploadRecords == false)

        await adapter.replaceDatabasePage { _ in Self.quiet }
        await adapter.pollThenUpload()
        #expect(queue.records == [device.clip.id.uuidString])
        #expect(await adapter.mayUploadRecords)
    }

    @Test("After an account change, a purge of a zone that is still gone asks again")
    func purgeWhileSignedOut() async throws {
        let device = Device()
        try SyncPollTokens(database: Data([1])).save(to: device.pollStore)
        let (adapter, queue) = await device.launch { token in
            #expect(token == nil, "the previous account's token dates nothing here")
            return Self.purged
        }
        try await adapter.beginIdentityReset(zones: Self.zones, accountChanged: true)
        await adapter.attach(queue)
        await adapter.accountSignedIn()
        #expect(device.wasStopped)
        #expect(queue.zones.isEmpty && queue.records.isEmpty)
        #expect(device.tokens.database == nil, "a relaunch must find the same purge again")
    }

    @Test("An expired checkpoint asks again when the purged zone is still gone")
    func purgeBehindAnExpiredToken() async throws {
        let device = Device()
        try SyncPollTokens(database: Data([1])).save(to: device.pollStore)
        let (adapter, queue) = await device.launch { token in
            guard token == nil else { throw CKError(.changeTokenExpired) }
            return Self.purged
        }
        await adapter.attach(queue)
        await adapter.pollThenUpload()
        #expect(device.wasStopped)
        #expect(queue.zones.isEmpty && queue.records.isEmpty)
    }

    @Test("A new account gets its zones only after iCloud says that they are missing")
    func newAccountCreatesZonesOnDemand() async throws {
        let device = Device()
        try SyncPollTokens(database: Data([1])).save(to: device.pollStore)
        let (adapter, queue) = await device.launch { _ in Self.quiet }
        try await adapter.beginIdentityReset(zones: Self.zones, accountChanged: true)
        await adapter.attach(queue)
        await adapter.accountSignedIn()
        #expect(queue.zones.isEmpty)
        #expect(queue.records == [device.clip.id.uuidString])

        let zone = CKRecordZone.ID(zoneName: Self.clips)
        await adapter.recreateZones(of: [CKRecord.ID(recordName: "r", zoneID: zone)])
        #expect(queue.zones == [Self.clips])
    }

    @Test("A zone save restored with the engine waits for a clean poll")
    func restoredZoneSaveIsHeld() async throws {
        let device = Device()
        try SyncPollTokens(database: Data([1])).save(to: device.pollStore)
        let (adapter, queue) = await device.launch { _ in throw Self.failure }
        queue.setZoneSaves(Self.zones)
        await adapter.attach(queue)
        #expect(queue.zones.isEmpty)
        // The zones exist, so records go out; a purged zone would refuse them.
        #expect(await adapter.mayUploadRecords)
    }

    @Test("A missing zone is created again only after a clean poll")
    func missingZoneIsCreatedAfterAPoll() async throws {
        let device = Device()
        try SyncPollTokens(database: Data([1]), zones: [Self.clips: Data([5])])
            .save(to: device.pollStore)
        let (adapter, queue) = await device.launch { _ in Self.quiet }
        await adapter.attach(queue)
        await adapter.recreateZones(
            of: [CKRecord.ID(recordName: "r", zoneID: .init(zoneName: Self.clips))])
        #expect(queue.zones.isEmpty)
        try await adapter.pollRemoteChanges()
        #expect(queue.zones == [Self.clips])
        #expect(queue.records == ["r"])
    }

    @Test("A plain deletion found by the poll creates the zone again")
    func deletedZoneIsCreatedAgain() async throws {
        let device = Device()
        try SyncPollTokens(database: Data([1])).save(to: device.pollStore)
        let (adapter, queue) = await device.launch { _ in
            .init(changedZones: [], deletedZones: [Self.clips], token: Data([2]))
        }
        await adapter.attach(queue)
        try await adapter.pollRemoteChanges()
        #expect(queue.zones == [Self.clips])
        #expect(device.tokens.zonesToCreate == [Self.clips])
    }

    @Test("Records wait until iCloud confirms their zone")
    func recordsWaitForTheirZone() async throws {
        let device = Device()
        let (adapter, queue) = await device.launch { _ in Self.quiet }
        await adapter.approveUpload()
        await adapter.attach(queue)
        try await adapter.pollRemoteChanges()
        #expect(await adapter.mayUploadRecords == false)
        await adapter.zonesWereSaved(Self.zones)
        #expect(await adapter.mayUploadRecords)
    }

    /// How this device got to the poll that decides.
    enum Past: String, CaseIterable {
        case yes, yesThenRelaunch, yesThenFailedPoll, yesWithAToken
        case noAnswer, deletedZone, missingZone, newAccount, yesThenNewAccount
        case synced, syncedThenYes
        case expired, yesPolledThenExpired, missingZoneThenExpired

        var tokenExpired: Bool {
            [.expired, .yesPolledThenExpired, .missingZoneThenExpired].contains(self)
        }
        /// Only the first poll after a yes, in the same run, for the same account.
        var answersListedPurges: Bool { self == .yes }
        /// Zones created without asking iCloud first, once a poll finds no purge.
        var creates: Set<String> {
            switch self {
            case .yes, .yesThenRelaunch, .yesThenFailedPoll, .yesWithAToken,
                .yesPolledThenExpired:
                zones
            case .deletedZone, .missingZone, .missingZoneThenExpired: [clips]
            default: []
            }
        }
    }

    enum Entry: CaseIterable { case poll, signIn, engineEvent }

    private func live(
        _ past: Past, on device: Device
    ) async throws -> (
        adapter: CKSyncEngineAdapter, queue: FakeUploadQueue
    ) {
        let synced: Set<Past> = [
            .deletedZone, .missingZone, .missingZoneThenExpired, .newAccount, .synced,
            .syncedThenYes, .expired
        ]
        if synced.contains(past) {
            try SyncPollTokens(database: Data([1])).save(to: device.pollStore)
        }
        var (adapter, queue) = await device.launch { _ in Self.quiet }
        switch past {
        case .noAnswer, .synced, .expired: break
        case .yes, .syncedThenYes: await adapter.approveUpload()
        case .yesThenFailedPoll:
            await adapter.approveUpload()
            await adapter.replaceDatabasePage { _ in throw Self.failure }
            try? await adapter.pollRemoteChanges()
        case .yesThenRelaunch:
            await adapter.approveUpload()
            (adapter, queue) = await device.launch { _ in Self.quiet }
        case .yesWithAToken, .yesPolledThenExpired:
            await adapter.approveUpload()
            try await adapter.pollRemoteChanges()
        case .deletedZone: try await adapter.beginIdentityReset(zones: [Self.clips])
        case .missingZone, .missingZoneThenExpired:
            await adapter.attach(FakeUploadQueue())
            await adapter.recreateZones(
                of: [CKRecord.ID(recordName: "r", zoneID: .init(zoneName: Self.clips))])
        case .newAccount:
            try await adapter.beginIdentityReset(zones: Self.zones, accountChanged: true)
        case .yesThenNewAccount:
            await adapter.approveUpload()
            try await adapter.beginIdentityReset(zones: Self.zones, accountChanged: true)
        }
        await adapter.attach(queue)
        return (adapter, queue)
    }

    private func enter(_ entry: Entry, _ adapter: CKSyncEngineAdapter) async {
        switch entry {
        case .poll: try? await adapter.pollRemoteChanges()
        case .signIn: await adapter.accountSignedIn()
        case .engineEvent: await adapter.pollThenUpload()
        }
    }

    @Test(
        "Only the first poll after a yes lets an upload past a purge", arguments: Past.allCases,
        Entry.allCases)
    func purgeStopsEveryPath(past: Past, entry: Entry) async throws {
        let device = Device()
        let (adapter, queue) = try await live(past, on: device)
        await adapter.replaceDatabasePage { token in
            if token != nil, past.tokenExpired { throw CKError(.changeTokenExpired) }
            return Self.purged
        }
        await enter(entry, adapter)
        await adapter.enqueue([device.clip])

        #expect(device.wasStopped == !past.answersListedPurges)
        #expect(queue.zones == (past.answersListedPurges ? Self.zones : []))
        #expect(queue.records.isEmpty == !past.answersListedPurges)
    }

    @Test(
        "Without a purge every path uploads, and creates only zones it was told to",
        arguments: Past.allCases, Entry.allCases)
    func cleanPollUploads(past: Past, entry: Entry) async throws {
        let device = Device()
        let (adapter, queue) = try await live(past, on: device)
        await adapter.replaceDatabasePage { token in
            if token == Data([1]), past.tokenExpired { throw CKError(.changeTokenExpired) }
            return Self.quiet
        }
        await enter(entry, adapter)
        await adapter.enqueue([device.clip])

        #expect(!device.wasStopped)
        #expect(queue.zones == past.creates)
        #expect(await adapter.mayUploadRecords == past.creates.isEmpty)
        await adapter.zonesWereSaved(Self.zones)
        #expect(await adapter.mayUploadRecords)
        #expect(queue.records.contains(device.clip.id.uuidString))
    }

    @Test(
        "A zone the poll shows is never saved again, so a later purge can't be undone",
        arguments: Past.allCases, Entry.allCases)
    func existingZoneIsNeverSaved(past: Past, entry: Entry) async throws {
        let device = Device()
        let (adapter, queue) = try await live(past, on: device)
        await adapter.replaceDatabasePage { token in
            if token == Data([1]), past.tokenExpired { throw CKError(.changeTokenExpired) }
            return .init(changedZones: Self.zones, token: Data([2]))
        }
        await enter(entry, adapter)

        #expect(!device.wasStopped)
        #expect(queue.zones.isEmpty)
        #expect(await adapter.mayUploadRecords)
    }

    @Test("A batch that finds its zone missing writes and reports it once")
    func missingZoneIsHandledOncePerBatch() async throws {
        let device = Device()
        try SyncPollTokens(database: Data([1])).save(to: device.pollStore)
        let (adapter, queue) = await device.launch { _ in Self.quiet }
        await adapter.attach(queue)
        device.pollWrites.withLock { $0 = 0 }
        let ids = (0..<250).map {
            CKRecord.ID(recordName: "r\($0)", zoneID: .init(zoneName: Self.clips))
        }
        await adapter.recreateZones(of: ids)
        await adapter.recreateZones(of: ids)
        #expect(device.pollWrites.withLock { $0 } == 1)
        #expect(device.diagnostics.entries.count == 1)
        #expect(queue.records.count == ids.count)
    }

    @Test(
        "A poll that fails creates no zone, and frees records only for a known account",
        arguments: Past.allCases, Entry.allCases)
    func failedPollHolds(past: Past, entry: Entry) async throws {
        let device = Device()
        let (adapter, queue) = try await live(past, on: device)
        await adapter.replaceDatabasePage { _ in throw Self.failure }
        await enter(entry, adapter)
        await adapter.enqueue([device.clip])

        #expect(!device.wasStopped)
        #expect(queue.zones.isEmpty)
        #expect(
            await adapter.mayUploadRecords == [.synced, .syncedThenYes, .expired].contains(past))
    }

    @Test("A poll that started earlier does not answer for a later change")
    func earlierPollIsNotReused() async throws {
        let device = Device()
        let first = PollGate()
        let second = PollGate()
        let reads = Mutex(0)
        let (adapter, queue) = await device.launch { _ in
            let isFirst = reads.withLock { count in
                count += 1
                return count == 1
            }
            await (isFirst ? first : second).pause()
            return isFirst ? Self.quiet : Self.purged
        }
        await adapter.approveUpload()
        await adapter.attach(queue)
        let earlier = Task { try await adapter.pollRemoteChanges() }
        await first.reached()
        let later = Task { await adapter.pollThenUpload() }
        // The later call must be waiting for the earlier poll before it ends.
        while queue.zoneUpdates.withLock({ $0 }) < 2 { await Task.yield() }
        first.open()
        try await earlier.value
        await second.reached()
        #expect(queue.zones.isEmpty, "only the poll that decides may queue a zone save")
        second.open()
        await later.value
        #expect(reads.withLock { $0 } == 2)
        #expect(device.wasStopped)
    }

    @Test("Stopping sync clears the staged files and ends its writes", arguments: [true, false])
    func stoppingClearsStagedFiles(byPurge: Bool) async throws {
        let device = Device()
        var tokens = SyncPollTokens(database: Data([1]))
        tokens.zonesToCreate = [Self.clips]
        try tokens.save(to: device.pollStore)
        let (adapter, _) = await device.launch { _ in Self.purged }
        if byPurge {
            await #expect(throws: CancellationError.self) { try await adapter.start() }
        } else {
            await adapter.stop()
        }
        #expect(device.cleanups.withLock { $0 } == 1)

        // A late answer must not bring back a file that the shell removed.
        device.poll.withLock { $0 = nil }
        await adapter.zonesWereSaved([Self.clips])
        await adapter.recreateZones(
            of: [CKRecord.ID(recordName: "r", zoneID: .init(zoneName: Self.clips))])
        #expect(device.poll.withLock { $0 } == nil)
    }
}

/// Suspends a page until the test lets it through.
private final class PollGate: Sendable {
    private let arrival = AsyncStream.makeStream(of: Void.self)
    private let exit = AsyncStream.makeStream(of: Void.self)

    func pause() async {
        arrival.continuation.finish()
        for await _ in exit.stream {}
    }
    func reached() async { for await _ in arrival.stream {} }
    func open() { exit.continuation.finish() }
}

/// Holds pending changes the way `CKSyncEngine.State` does.
private final class FakeUploadQueue: SyncUploadQueue {
    private let database = Mutex<[CKSyncEngine.PendingDatabaseChange]>([])
    private let record = Mutex<[CKSyncEngine.PendingRecordZoneChange]>([])
    let zoneUpdates = Mutex(0)

    var pendingDatabaseChanges: [CKSyncEngine.PendingDatabaseChange] { database.withLock { $0 } }
    var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] {
        record.withLock { $0 }
    }
    var zones: Set<String> {
        Set(
            pendingDatabaseChanges.compactMap {
                if case .saveZone(let zone) = $0 { zone.zoneID.zoneName } else { nil }
            })
    }
    var records: Set<String> {
        Set(
            pendingRecordZoneChanges.compactMap {
                if case .saveRecord(let id) = $0 { id.recordName } else { nil }
            })
    }

    func clear() {
        database.withLock { $0 = [] }
        record.withLock { $0 = [] }
    }
    func add(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
        database.withLock { $0 += changes }
    }
    func remove(pendingDatabaseChanges changes: [CKSyncEngine.PendingDatabaseChange]) {
        zoneUpdates.withLock { $0 += 1 }
        database.withLock { $0.removeAll(where: changes.contains) }
    }
    func add(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
        record.withLock { $0 += changes }
    }
    func remove(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
        record.withLock { $0.removeAll(where: changes.contains) }
    }
}
