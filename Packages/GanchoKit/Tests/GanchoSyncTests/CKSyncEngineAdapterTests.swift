import CloudKit
import Foundation
import GanchoKit
import Synchronization
import Testing

@testable import GanchoSync

/// The adapter's shared apply path (`applyFetched`) and error classification —
/// the exact pipeline BOTH delivery mechanisms (the engine's push-fed fetch
/// events and `pollRemoteChanges`) funnel through. Records are built with the
/// real `ClipRecordMapper`, so these tests break if the mapper and the apply
/// path ever drift apart. Constructing the adapter never touches CloudKit
/// (documented on the actor), and `applyFetched` reaches only the store +
/// mappers + diagnostics, so no test needs entitlements or a network.
@Suite("CKSyncEngineAdapter — apply path and error classification")
struct CKSyncEngineAdapterTests {
    private let clipZone = CKRecordZone.ID(
        zoneName: ClipRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)
    private let boardZone = CKRecordZone.ID(
        zoneName: BoardRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)

    private func makeAdapter(
        store: RecordingStore, diagnostics: DiagnosticLog? = nil,
        stateStore: SyncStateStore = SyncStateStore(load: { nil }, save: { _ in }),
        onStatus: (@Sendable (SyncStatus) -> Void)? = nil,
        pollStateStore: SyncStateStore? = nil
    ) -> CKSyncEngineAdapter {
        CKSyncEngineAdapter(
            store: store,
            containerIdentifier: "iCloud.test.gancho",
            stateStore: stateStore,
            onStatus: onStatus,
            diagnostics: diagnostics,
            pollStateStore: pollStateStore,
            // The real folder is shared with the tests that stage files.
            removeStagedAssets: {})
    }

    @Test("Undecodable saved engine state starts fresh and leaves a content-free trace")
    func undecodableStateIsRecorded() async throws {
        let log = DiagnosticLog()
        let adapter = makeAdapter(
            store: RecordingStore(), diagnostics: log,
            stateStore: SyncStateStore(load: { Data("not a plist".utf8) }, save: { _ in }))

        #expect(await adapter.loadSerialization() == nil)

        let entry = try #require(log.entries.first)
        #expect(entry.category == "Sync")
        #expect(entry.message.contains("fresh fetch"))
        #expect(!entry.message.contains("plist"), "diagnostics must stay content-free")
    }

    @Test("Missing saved engine state is the normal first run, not sync trouble")
    func missingStateIsSilent() async {
        let log = DiagnosticLog()
        let adapter = makeAdapter(store: RecordingStore(), diagnostics: log)

        #expect(await adapter.loadSerialization() == nil)
        #expect(log.entries.isEmpty)
    }

    @Test("A restart after an account switch records its failure instead of swallowing it")
    func failedRestartAfterAccountSwitchIsRecorded() async throws {
        let store = RecordingStore()
        await store.setNeedsUploadError(RecordingStore.Failure.boom)
        let log = DiagnosticLog()
        let adapter = makeAdapter(store: store, diagnostics: log)
        // A pending upload intent makes start() fail on the local store,
        // before it would touch CloudKit.
        await adapter.enqueue([ClipItem(preview: "synthetic", contentHash: "h")])

        await adapter.restartAfterAccountSwitch()

        #expect(
            log.entries.contains { $0.message.contains("could not restart") },
            "the restart's own failure must be visible in Recent issues")
        #expect(!log.entries.contains { $0.message.contains("synthetic") })
    }

    @Test("A stopped adapter never rebuilds an engine on enqueue or start")
    func stoppedAdapterStaysStopped() async throws {
        let store = RecordingStore()
        let adapter = makeAdapter(store: store)
        await adapter.stop()

        await adapter.enqueue([ClipItem(preview: "synthetic", contentHash: "h")])
        await adapter.enqueueDeletion(ids: [UUID()])
        await adapter.enqueue(boards: [Pinboard(name: "b")])
        await adapter.enqueueBoardDeletion(ids: [UUID()])
        await #expect(throws: CancellationError.self) { try await adapter.start() }

        #expect(await adapter.hasLiveEngine == false)
    }

    @Test("A purge found on start stops before an engine exists and keeps the checkpoint")
    func purgeStopsBeforeAnEngineExists() async throws {
        let checkpoint = try PropertyListEncoder().encode(SyncPollTokens(database: Data([1])))
        let saves = Mutex(0)
        let statuses = Mutex<[SyncStatus]>([])
        let log = DiagnosticLog()
        let adapter = makeAdapter(
            store: RecordingStore(), diagnostics: log,
            onStatus: { status in statuses.withLock { $0.append(status) } },
            pollStateStore: SyncStateStore(
                load: { checkpoint }, save: { _ in saves.withLock { $0 += 1 } }))
        await adapter.replaceDatabasePage { _ in
            .init(changedZones: [], purgedZones: [ClipRecordMapper.zoneName], token: Data([2]))
        }

        await #expect(throws: CancellationError.self) { try await adapter.start() }
        await #expect(throws: CancellationError.self) { try await adapter.start() }
        await adapter.emitCurrentStatus()

        #expect(await adapter.hasLiveEngine == false)
        #expect(statuses.withLock { $0 } == [.syncing, .paused(.iCloudDataDeleted)])
        #expect(saves.withLock { $0 } == 0, "a relaunch must find the same purge again")
        #expect(log.entries.count == 1)
    }

    @Test("A purge older than this device's first sync does not stop it")
    func purgeBeforeTheFirstCheckpointIsHistory() async throws {
        let bytes = Mutex<Data?>(nil)
        let store = SyncStateStore(
            load: { bytes.withLock { $0 } }, save: { data in bytes.withLock { $0 = data } })
        let adapter = makeAdapter(store: RecordingStore(), pollStateStore: store)
        await adapter.replaceDatabasePage { _ in
            .init(changedZones: [], purgedZones: [ClipRecordMapper.zoneName], token: Data([2]))
        }

        await adapter.approveUpload()
        try await adapter.pollRemoteChanges()
        #expect(SyncPollTokens.load(from: store).database == Data([2]))
        // With a checkpoint, the same report is news.
        await #expect(throws: CancellationError.self) { try await adapter.pollRemoteChanges() }
    }

    @Test(
        "enqueue skips bare JWTs, credit cards, and sensitive clips without marking upload intent")
    func enqueueSkipsMaskedKinds() async {
        let store = RecordingStore()
        let adapter = makeAdapter(store: store)
        await adapter.stop()

        let jwt = ClipItem(kind: .jwt, preview: "●●●● w5c", contentHash: "jwt", isSensitive: false)
        let card = ClipItem(
            kind: .creditCard, preview: "●●●● 1111", contentHash: "card", isSensitive: false)
        let secret = ClipItem(
            kind: .secret, preview: "●●●● 4Q2v", contentHash: "sec", isSensitive: false)
        let flagged = ClipItem(
            kind: .text, preview: "●●●●", contentHash: "flag", isSensitive: true)
        let plain = ClipItem(kind: .text, preview: "hello", contentHash: "plain")

        await adapter.enqueue([jwt, card, secret, flagged, plain])

        #expect(await store.markedNeedsUploadIDs == [plain.id])
    }

    @Test(
        "A masked kind the store hands over still never becomes a record",
        arguments: [ClipContentKind.jwt, .creditCard, .secret])
    func leakedMaskedKindIsNeverPrepared(kind: ClipContentKind) async throws {
        let store = RecordingStore()
        let item = ClipItem(kind: kind, preview: "●●●●", contentHash: "masked")
        await store.setPendingUpload(item)
        let work = SyncOutboundWork(
            store: store, clipZone: CKRecordZone.ID(zoneName: ClipRecordMapper.zoneName),
            boardZone: CKRecordZone.ID(zoneName: BoardRecordMapper.zoneName),
            maxAssetBytes: ClipRecordMapper.defaultMaxAssetBytes)

        let prepared = try await work.prepare([
            CKRecord.ID(recordName: item.id.uuidString, zoneID: work.clipZone)
        ])
        #expect(prepared.records.isEmpty && prepared.unreadable.isEmpty)
    }

    @Test("A titled clip record applies — the enrichment fruit reaches the store")
    func titledRecordApplies() async throws {
        let store = RecordingStore()
        let adapter = makeAdapter(store: store)
        let boardID = UUID()
        let item = ClipItem(title: "Rotate the credentials", preview: "body", contentHash: "h")
        let record = try #require(
            ClipRecordMapper.record(
                for: item, content: .text("body"), systemFields: nil, zoneID: clipZone,
                boardIDs: [boardID]))

        try await adapter.applyFetched(records: [record], deletions: [])

        let upserts = await store.upserts
        #expect(upserts.map(\.id) == [item.id])
        #expect(upserts.first?.title == "Rotate the credentials")
        // The apply reported success, so membership from the record follows.
        #expect(await store.membershipSets == [[boardID]])
    }

    @Test("A stale remote (LWW skip) is NOT a failure and sets no membership")
    func lastWriterWinsSkipIsSilent() async throws {
        let store = RecordingStore()
        await store.setApplyResult(false)  // local copy is newer
        let log = DiagnosticLog()
        let adapter = makeAdapter(store: store, diagnostics: log)
        let record = try #require(
            ClipRecordMapper.record(
                for: ClipItem(preview: "old", contentHash: "h"), content: .text("old"),
                systemFields: nil, zoneID: clipZone))

        try await adapter.applyFetched(records: [record], deletions: [])

        #expect(await store.membershipSets.isEmpty, "a losing remote must not touch boards")
        #expect(log.entries.isEmpty, "a normal LWW skip must not read as sync trouble")
    }

    @Test("A store error during apply surfaces content-free in the diagnostics")
    func applyFailureIsCounted() async throws {
        let store = RecordingStore()
        await store.setApplyError(RecordingStore.Failure.boom)
        let log = DiagnosticLog()
        let adapter = makeAdapter(store: store, diagnostics: log)
        let record = try #require(
            ClipRecordMapper.record(
                for: ClipItem(preview: "x", contentHash: "h"), content: .text("x"),
                systemFields: nil, zoneID: clipZone))

        await #expect(throws: (any Error).self) {
            try await adapter.applyFetched(records: [record], deletions: [])
        }

        let entry = try #require(log.entries.first)
        #expect(entry.category == "Sync")
        #expect(entry.message.contains("1 failed to apply"))
        #expect(!entry.message.contains("x"), "diagnostics must stay content-free")
    }

    @Test("An undecodable record is counted and skipped; the rest of the page applies")
    func decodeFailureIsCountedNotRetained() async throws {
        let store = RecordingStore()
        let log = DiagnosticLog()
        let adapter = makeAdapter(store: store, diagnostics: log)
        // A clip-type record whose name is not a UUID cannot decode.
        let broken = CKRecord(
            recordType: ClipRecordMapper.recordType,
            recordID: CKRecord.ID(recordName: "not-a-uuid", zoneID: clipZone))
        let item = ClipItem(preview: "synthetic", contentHash: "h")
        let good = try #require(
            ClipRecordMapper.record(
                for: item, content: .text("synthetic"), systemFields: nil, zoneID: clipZone))

        try await adapter.applyFetched(records: [broken, good], deletions: [])

        #expect(await store.upserts.map(\.id) == [item.id])
        #expect(log.entries.first?.message.contains("1 failed to decode") == true)
        #expect(log.entries.first?.message.contains("0 failed to apply") == true)
    }

    @Test("Past the retry limit an apply failure is counted instead of retained")
    func applyFailureCanBeAccepted() async throws {
        let store = RecordingStore()
        await store.setApplyError(RecordingStore.Failure.boom)
        let log = DiagnosticLog()
        let adapter = makeAdapter(store: store, diagnostics: log)
        let record = try #require(
            ClipRecordMapper.record(
                for: ClipItem(preview: "x", contentHash: "h"), content: .text("x"),
                systemFields: nil, zoneID: clipZone))

        try await adapter.applyFetched(
            records: [record], deletions: [], retainingApplyFailures: false)

        #expect(log.entries.first?.message.contains("1 failed to apply") == true)
    }

    @Test("Deletions route by zone: clips to the clip store, boards to the board store")
    func deletionsRouteByZone() async throws {
        let store = RecordingStore()
        let adapter = makeAdapter(store: store)
        let clipID = UUID().uuidString
        let boardID = UUID().uuidString

        try await adapter.applyFetched(
            records: [],
            deletions: [
                CKRecord.ID(recordName: clipID, zoneID: clipZone),
                CKRecord.ID(recordName: boardID, zoneID: boardZone)
            ])

        #expect(await store.clipDeletions == [clipID])
        #expect(await store.boardDeletions == [boardID])
    }

    @Test("A stale conflict whose dirty queue cannot be read remains a failure")
    func staleConflictDirtyReadFailure() async throws {
        let store = RecordingStore()
        await store.setApplyResult(false)
        await store.setPendingIDsError(RecordingStore.Failure.boom)
        let work = SyncOutboundWork(
            store: store, clipZone: clipZone, boardZone: boardZone,
            maxAssetBytes: ClipRecordMapper.defaultMaxAssetBytes)
        let record = try #require(
            ClipRecordMapper.record(
                for: ClipItem(preview: "synthetic", contentHash: "h"),
                content: .text("synthetic"), systemFields: nil, zoneID: clipZone))

        await #expect(throws: RecordingStore.Failure.self) {
            try await work.resolveConflict(record)
        }
    }

    @Test("An applied conflict whose pending state cannot be read retries conservatively")
    func appliedConflictPendingReadFailure() async throws {
        let store = RecordingStore()
        await store.setPendingUploadError(RecordingStore.Failure.boom)
        let work = SyncOutboundWork(
            store: store, clipZone: clipZone, boardZone: boardZone,
            maxAssetBytes: ClipRecordMapper.defaultMaxAssetBytes)
        let record = try #require(
            ClipRecordMapper.record(
                for: ClipItem(preview: "synthetic", contentHash: "h"),
                content: .text("synthetic"), systemFields: nil, zoneID: clipZone))

        #expect(try await work.resolveConflict(record))
    }

    @Test("Zone-missing classification: first-run fetches skip, real errors do not")
    func missingZoneClassification() {
        func ck(_ code: CKError.Code, userInfo: [String: Any] = [:]) -> Error {
            NSError(domain: CKError.errorDomain, code: code.rawValue, userInfo: userInfo)
        }
        #expect(CloudKitSyncPolicy.isMissingZone(ck(.zoneNotFound)))
        #expect(!CloudKitSyncPolicy.isMissingZone(ck(.userDeletedZone)))
        #expect(
            CloudKitSyncPolicy.isMissingZone(
                ck(
                    .partialFailure,
                    userInfo: [CKPartialErrorsByItemIDKey: ["zone": ck(.zoneNotFound)]])))
        #expect(!CloudKitSyncPolicy.isMissingZone(ck(.networkUnavailable)))
        #expect(
            !CloudKitSyncPolicy.isMissingZone(
                ck(
                    .partialFailure,
                    userInfo: [
                        CKPartialErrorsByItemIDKey: [
                            "a": ck(.zoneNotFound), "b": ck(.networkFailure)
                        ]
                    ])),
            "a partial failure with any non-zone error must not read as first-run")
        #expect(!CloudKitSyncPolicy.isMissingZone(RecordingStore.Failure.boom))
    }
}

/// Records what the adapter asks of the local store; scriptable success/skip/
/// throw for the upsert. An actor so the assertions read race-free.
actor RecordingStore: SyncLocalStore {
    enum Failure: Error { case boom }

    private(set) var upserts: [ClipItem] = []
    private(set) var membershipSets: [Set<UUID>] = []
    private(set) var clipDeletions: [String] = []
    private(set) var boardDeletions: [String] = []
    private(set) var markedNeedsUploadIDs: [UUID] = []
    private var applyResult = true
    private var applyError: Error?
    private var needsUploadError: Error?
    private var pendingIDsError: Error?
    private var pendingUploadError: Error?
    private var pendingUploadItem: ClipItem?

    func setApplyResult(_ value: Bool) { applyResult = value }
    func setApplyError(_ error: Error?) { applyError = error }
    func setNeedsUploadError(_ error: Error?) { needsUploadError = error }
    func setPendingIDsError(_ error: Error?) { pendingIDsError = error }
    func setPendingUploadError(_ error: Error?) { pendingUploadError = error }
    func setPendingUpload(_ item: ClipItem) { pendingUploadItem = item }

    func applyRemoteUpsert(
        _ item: ClipItem, content: ClipContent?, systemFields: Data
    ) async throws -> Bool {
        if let applyError { throw applyError }
        upserts.append(item)
        return applyResult
    }
    func setBoardMembership(clipID: UUID, boardIDs: Set<UUID>) async throws {
        membershipSets.append(boardIDs)
    }
    func applyRemoteDeletion(recordID: String) async throws { clipDeletions.append(recordID) }
    func applyRemoteBoardDeletion(recordID: String) async throws {
        boardDeletions.append(recordID)
    }

    // Unexercised by these tests — trivial conformances.
    func pendingUploads() async throws -> [(item: ClipItem, content: ClipContent?)] { [] }
    func pendingUploadCount() async throws -> Int { 0 }
    func pendingUploadIDs() async throws -> [UUID] {
        if let pendingIDsError { throw pendingIDsError }
        return pendingUploadItem.map { [$0.id] } ?? []
    }
    func pendingUpload(id: UUID) async throws -> (item: ClipItem, content: ClipContent?)? {
        if let pendingUploadError { throw pendingUploadError }
        return pendingUploadItem.map { ($0, .text("synthetic")) }
    }
    func pendingDeletionRecordIDs() async throws -> [String] { [] }
    func markUploaded(id: UUID, systemFields: Data, uploadedAt: Date?) async throws {}
    func systemFields(for id: UUID) async throws -> Data? { nil }
    func markNeedsUpload(id: UUID) async throws {
        if let needsUploadError { throw needsUploadError }
        markedNeedsUploadIDs.append(id)
    }
    func clearTombstone(recordID: String) async throws {}
    func forgetAllSyncFields() async throws {}
    func boardIDs(forClip clipID: UUID) async throws -> Set<UUID> {
        []
    }
    func pendingBoardUploads() async throws -> [Pinboard] { [] }
    func markBoardNeedsUpload(id: UUID) async throws {}
    func markBoardUploaded(id: UUID, systemFields: Data, uploaded: Pinboard?) async throws {}
    func boardSystemFields(for id: UUID) async throws -> Data? { nil }
    func applyRemoteBoardUpsert(_ board: Pinboard, systemFields: Data) async throws {}
    func forgetAllBoardSyncFields() async throws {}
    func pendingBoardDeletionRecordIDs() async throws -> [String] { [] }
    func clearBoardTombstone(recordID: String) async throws {}
}
