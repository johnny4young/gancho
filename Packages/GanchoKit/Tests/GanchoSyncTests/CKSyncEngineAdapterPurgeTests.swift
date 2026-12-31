import CloudKit
import Foundation
import GRDB
import Synchronization
import Testing

@_spi(GanchoInternal) @testable import GanchoKit
@testable import GanchoSync

@Suite("CKSyncEngineAdapter — iCloud purge shutdown and resume")
struct CKSyncEngineAdapterPurgeTests {
    private let clipZone = CKRecordZone.ID(
        zoneName: ClipRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)
    private let boardZone = CKRecordZone.ID(
        zoneName: BoardRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)

    struct FakeBridgeState {
        var databaseChanges: [CKSyncEngine.PendingDatabaseChange] = []
        var recordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] = []
        var clearedCount = 0
        var fetchCalls = 0
        var sendCalls = 0
        var events: [String] = []
    }

    final class Fixture: Sendable {
        let writer: DatabaseQueue
        let store: GRDBClipboardStore
        let directory: URL
        let stateBytes = Mutex<Data?>(nil)
        let pollBytes = Mutex<Data?>(nil)
        let statuses = Mutex<[SyncStatus]>([])
        let bridgeState = Mutex<FakeBridgeState>(FakeBridgeState())
        let diagnostics = DiagnosticLog()
        let stateRemoveCount = Mutex<Int>(0)

        var stateStore: SyncStateStore {
            SyncStateStore(
                load: { self.stateBytes.withLock { $0 } },
                save: { data in self.stateBytes.withLock { $0 = data } },
                remove: {
                    self.stateRemoveCount.withLock { $0 += 1 }
                    self.stateBytes.withLock { $0 = nil }
                })
        }

        var pollStore: SyncStateStore {
            SyncStateStore(
                load: { self.pollBytes.withLock { $0 } },
                save: { data in self.pollBytes.withLock { $0 = data } })
        }

        init() throws {
            writer = try DatabaseQueue()
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                "gancho-purge-test-\(UUID().uuidString)")
            store = GRDBClipboardStore(writer: writer, blobs: BlobStore(directory: directory))
            try store.migrate()
        }

        func bridge(
            onSend: (@Sendable () async throws -> Void)? = nil
        ) -> CKSyncEngineAdapter.EngineBridge {
            return CKSyncEngineAdapter.EngineBridge(
                hasEngine: { true },
                addDatabaseChanges: { changes in
                    self.bridgeState.withLock {
                        $0.databaseChanges.append(contentsOf: changes)
                        if !changes.isEmpty { $0.events.append("addDB") }
                    }
                },
                addRecordZoneChanges: { changes in
                    self.bridgeState.withLock { $0.recordZoneChanges.append(contentsOf: changes) }
                },
                removeRecordZoneChanges: { changes in
                    self.bridgeState.withLock {
                        let drop = Set(changes)
                        $0.recordZoneChanges.removeAll { drop.contains($0) }
                    }
                },
                clearPendingChanges: {
                    self.bridgeState.withLock {
                        $0.clearedCount += 1
                        $0.databaseChanges.removeAll()
                        $0.recordZoneChanges.removeAll()
                    }
                },
                pendingRecordZoneChanges: {
                    self.bridgeState.withLock { $0.recordZoneChanges }
                },
                fetchChanges: {
                    self.bridgeState.withLock {
                        $0.fetchCalls += 1
                        $0.events.append("fetch")
                    }
                },
                sendChanges: {
                    self.bridgeState.withLock {
                        $0.sendCalls += 1
                        $0.events.append("send")
                    }
                    if let onSend { try await onSend() }
                })
        }

        func adapter(
            pollHooks: CKSyncEngineAdapter.PollHooks? = nil,
            onSend: (@Sendable () async throws -> Void)? = nil
        ) -> CKSyncEngineAdapter {
            return CKSyncEngineAdapter(
                store: store,
                containerIdentifier: "iCloud.test.gancho",
                stateStore: stateStore,
                onStatus: { status in self.statuses.withLock { $0.append(status) } },
                diagnostics: diagnostics,
                pollStateStore: pollStore,
                engineBridge: bridge(onSend: onSend),
                pollHooks: pollHooks)
        }

        func insertSyncedClip() async throws -> ClipItem {
            let item = ClipItem(preview: "synthetic", contentHash: "h-\(UUID().uuidString)")
            try await store.insert(item, content: .text("synthetic payload"))
            try await store.markUploaded(id: item.id, systemFields: Data([1, 2, 3]))
            return item
        }

        func stageRecordWithAsset() throws -> (CKRecord, URL) {
            let item = ClipItem(kind: .image, preview: "blob", contentHash: "blob-h")
            let payload = Data(repeating: 0x41, count: 32)
            let zone = CKRecordZone.ID(
                zoneName: ClipRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)
            let record = try #require(
                ClipRecordMapper.record(
                    for: item, content: .binary(data: payload, typeIdentifier: "public.png"),
                    systemFields: nil, zoneID: zone, maxAssetBytes: 1024))
            let asset = try #require(record["contentAsset"] as? CKAsset)
            let url = try #require(asset.fileURL)
            return (record, url)
        }

        func clean() {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test("start polls before queuing saveZone and pauses on purged database change")
    func startPollsBeforeSaveZoneAndPausesOnPurge() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let synced = try await fixture.insertSyncedClip()
        let initialTokens = SyncPollTokens(
            database: Data([1]), zones: [ClipRecordMapper.zoneName: Data([2])])
        try initialTokens.save(to: fixture.pollStore)

        let (_, stagedURL) = try fixture.stageRecordWithAsset()
        defer { try? FileManager.default.removeItem(at: stagedURL) }
        let stagedRecord = CKRecord(recordType: "Clip", recordID: .init(recordName: "staged"))
        stagedRecord["contentAsset"] = CKAsset(fileURL: stagedURL)

        let adapter = fixture.adapter(
            pollHooks: .init(
                databasePage: { _ in
                    fixture.bridgeState.withLock { $0.events.append("poll") }
                    return .init(
                        changedZones: [],
                        deletedZones: [ClipRecordMapper.zoneName: .purged],
                        token: Data([9]))
                },
                zonePage: { _, _ in .init(records: [], token: Data([10])) }))
        await adapter.trackStagedAsset(for: stagedRecord)

        await #expect(throws: CancellationError.self) { try await adapter.start() }

        let state = fixture.bridgeState.withLock { $0 }
        #expect(state.events == ["poll"])
        #expect(state.databaseChanges.isEmpty)
        #expect(state.recordZoneChanges.isEmpty)
        #expect(state.clearedCount == 1)
        #expect(state.sendCalls == 0)
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
        #expect(SyncPollTokens.load(from: fixture.pollStore) == initialTokens)
        #expect(try await fixture.store.systemFields(for: synced.id) == Data([1, 2, 3]))
        #expect(fixture.statuses.withLock { $0.last } == .paused(.iCloudDataDeleted))
        #expect(
            fixture.statuses.withLock { $0.filter { $0 == .paused(.iCloudDataDeleted) }.count } == 1
        )
        #expect(fixture.diagnostics.entries.count == 1)
        #expect(fixture.diagnostics.entries[0].message.contains("local clips remain"))
    }

    @Test("start with nil state and failed poll does not queue saveZone")
    func nilStateFailedPollDoesNotQueueSaveZone() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let adapter = fixture.adapter(
            pollHooks: .init(
                databasePage: { _ in throw CKError(.networkUnavailable) },
                zonePage: { _, _ in .init(records: [], token: Data([1])) }))

        await #expect(throws: (any Error).self) { try await adapter.start() }
        #expect(fixture.bridgeState.withLock { $0.databaseChanges.isEmpty })
        #expect(await adapter.hasReceiveRetryScheduled)
        await adapter.stop()
    }

    @Test("enqueue clips and boards never queue saveZone")
    func enqueueDoesNotQueueSaveZone() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = ClipItem(preview: "new", contentHash: "new-h")
        try await fixture.store.insert(item, content: .text("hello"))
        let board = Pinboard(name: "Work", sfSymbol: "folder")
        let adapter = fixture.adapter()

        await adapter.enqueue([item])
        await adapter.enqueue(boards: [board])

        let state = fixture.bridgeState.withLock { $0 }
        #expect(state.databaseChanges.isEmpty)
        #expect(state.recordZoneChanges.count == 2)
    }

    @Test("top-level and partialFailure userDeletedZone during poll pause instead of failing")
    func pollUserDeletedZoneErrorsPause() async throws {
        for err in [
            CKError(.userDeletedZone),
            CKError(
                .partialFailure,
                userInfo: [
                    CKPartialErrorsByItemIDKey: [
                        "a": CKError(.zoneNotFound), "b": CKError(.userDeletedZone)
                    ]
                ])
        ] {
            let fixture = try Fixture()
            defer { fixture.clean() }
            let adapter = fixture.adapter(
                pollHooks: .init(
                    databasePage: { _ in throw err },
                    zonePage: { _, _ in .init(records: [], token: Data([1])) }))
            await #expect(throws: CancellationError.self) { try await adapter.start() }
            let statuses = fixture.statuses.withLock { $0 }
            #expect(statuses.last == .paused(.iCloudDataDeleted))
            #expect(!statuses.contains(.failed(.iCloudDataDeleted)))
        }
    }

    @Test("database-change event ignores unrelated purge and stops on owned purge")
    func databaseChangeEventPurge() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let adapter = fixture.adapter()

        await adapter.handleFetchedDatabaseDeletions([("UnrelatedZone", .purged)])
        #expect(fixture.statuses.withLock { $0.isEmpty })

        await adapter.handleFetchedDatabaseDeletions([(ClipRecordMapper.zoneName, .purged)])
        #expect(fixture.statuses.withLock { $0 } == [.paused(.iCloudDataDeleted)])
        #expect(fixture.bridgeState.withLock { $0.databaseChanges.isEmpty })
        #expect(fixture.bridgeState.withLock { $0.clearedCount == 1 })
    }

    @Test("mixed failed saves and failed deletes purge once and delete every staged asset")
    func sentBatchPurgeCleansEveryStagedAsset() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let (saveA, urlA) = try fixture.stageRecordWithAsset()
        let (saveB, urlB) = try fixture.stageRecordWithAsset()
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }
        let adapter = fixture.adapter()

        let handled = await adapter.handleSentBatchPurgeIfNeeded(
            failedSaves: [
                (saveA, CKError(.zoneNotFound)),
                (saveB, CKError(.userDeletedZone))
            ],
            failedDeletes: [
                (CKRecord.ID(recordName: "d", zoneID: boardZone), CKError(.userDeletedZone))
            ])

        #expect(handled)
        #expect(!FileManager.default.fileExists(atPath: urlA.path))
        #expect(!FileManager.default.fileExists(atPath: urlB.path))
        #expect(fixture.bridgeState.withLock { $0.databaseChanges.isEmpty })
        #expect(fixture.statuses.withLock { $0 } == [.paused(.iCloudDataDeleted)])
        #expect(fixture.diagnostics.entries.count == 1)
    }

    @Test("prepareResumeAfterPurge preserves state on write failure and clears marker after resume")
    func resumeAfterPurgeFlow() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let synced = try await fixture.insertSyncedClip()
        fixture.stateBytes.withLock { $0 = Data("old-engine-state".utf8) }

        let failingPollStore = SyncStateStore(
            load: { nil }, save: { _ in throw CocoaError(.fileWriteOutOfSpace) })
        #expect(throws: CocoaError.self) {
            try CKSyncEngineAdapter.prepareResumeAfterPurge(
                stateStore: fixture.stateStore, pollStateStore: failingPollStore)
        }
        #expect(fixture.stateBytes.withLock { $0 } == Data("old-engine-state".utf8))

        try CKSyncEngineAdapter.prepareResumeAfterPurge(
            stateStore: fixture.stateStore, pollStateStore: fixture.pollStore)
        #expect(fixture.stateBytes.withLock { $0 } == nil)
        let journal = SyncPollTokens.load(from: fixture.pollStore)
        #expect(journal.resumingFromPurge == true)
        #expect(
            journal.identityResetZones == [ClipRecordMapper.zoneName, BoardRecordMapper.zoneName])

        // A transient poll failure on resume keeps the one-shot marker for retry.
        let offline = fixture.adapter(
            pollHooks: .init(
                databasePage: { _ in throw CKError(.networkUnavailable) },
                zonePage: { _, _ in .init(records: [], token: Data([8])) }))
        await #expect(throws: (any Error).self) { try await offline.start() }
        #expect(SyncPollTokens.load(from: fixture.pollStore).resumingFromPurge == true)

        let adapter = fixture.adapter(
            pollHooks: .init(
                databasePage: { _ in
                    .init(
                        changedZones: [],
                        deletedZones: [ClipRecordMapper.zoneName: .purged],
                        token: Data([7]))
                },
                zonePage: { _, _ in .init(records: [], token: Data([8])) }))
        try await adapter.start()

        #expect(try await fixture.store.systemFields(for: synced.id) == nil)
        #expect(try await fixture.store.pendingUploadIDs() == [synced.id])
        let after = SyncPollTokens.load(from: fixture.pollStore)
        #expect(after.resumingFromPurge == nil)
        #expect(after.identityResetZones == nil)
        #expect(after.database == Data([7]))
        #expect(fixture.statuses.withLock { !$0.contains(.paused(.iCloudDataDeleted)) })
    }

    @Test("relaunch before opt-in is saved still sees the unadvanced checkpoint and pauses again")
    func relaunchBeforeOptInPersistsPausesAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let initialTokens = SyncPollTokens(
            database: Data([1]), zones: [ClipRecordMapper.zoneName: Data([2])])
        try initialTokens.save(to: fixture.pollStore)
        let hooks = CKSyncEngineAdapter.PollHooks(
            databasePage: { _ in
                .init(
                    changedZones: [],
                    deletedZones: [ClipRecordMapper.zoneName: .purged],
                    token: Data([9]))
            },
            zonePage: { _, _ in .init(records: [], token: Data([10])) })

        let first = fixture.adapter(pollHooks: hooks)
        await #expect(throws: CancellationError.self) { try await first.start() }
        let second = fixture.adapter(pollHooks: hooks)
        await #expect(throws: CancellationError.self) { try await second.start() }

        #expect(SyncPollTokens.load(from: fixture.pollStore) == initialTokens)
        #expect(
            fixture.statuses.withLock {
                $0.filter { $0 == .paused(.iCloudDataDeleted) }.count
            } == 2)
    }

    @Test("emitCurrentStatus after purge does not overwrite paused status")
    func emitCurrentStatusRespectsStop() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let adapter = fixture.adapter()
        await adapter.handlePurgedZones([ClipRecordMapper.zoneName])
        await adapter.emitCurrentStatus()
        #expect(fixture.statuses.withLock { $0 } == [.paused(.iCloudDataDeleted)])
    }

}
