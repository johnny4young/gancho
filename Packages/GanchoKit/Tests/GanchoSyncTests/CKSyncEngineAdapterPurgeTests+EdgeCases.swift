import CloudKit
import Foundation
import Testing

@_spi(GanchoInternal) @testable import GanchoKit
@testable import GanchoSync

extension CKSyncEngineAdapterPurgeTests {
    @Test("resumingFromPurge does not swallow a later purge once database token advances")
    func resumingFromPurgeDoesNotSwallowLaterPurgeAfterTokenAdvances() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        try CKSyncEngineAdapter.prepareResumeAfterPurge(
            stateStore: fixture.stateStore, pollStateStore: fixture.pollStore)

        let token1 = Data([11])
        let token2 = Data([22])
        let first = fixture.adapter(
            pollHooks: .init(
                databasePage: { _ in .init(changedZones: [], token: token1) },
                zonePage: { _, _ in .init(records: [], token: Data([12])) }),
            onSend: { throw CKError(.networkFailure) })
        await #expect(throws: (any Error).self) { try await first.start() }
        #expect(SyncPollTokens.load(from: fixture.pollStore).database == token1)
        #expect(SyncPollTokens.load(from: fixture.pollStore).resumingFromPurge == true)

        let second = fixture.adapter(
            pollHooks: .init(
                databasePage: { _ in
                    .init(
                        changedZones: [],
                        deletedZones: [ClipRecordMapper.zoneName: .purged],
                        token: token2)
                },
                zonePage: { _, _ in .init(records: [], token: Data([23])) }))
        await #expect(throws: CancellationError.self) { try await second.start() }
        #expect(fixture.statuses.withLock { $0.last } == .paused(.iCloudDataDeleted))
        #expect(SyncPollTokens.load(from: fixture.pollStore).database == token1)
    }

    @Test("mixed partialFailure containing userDeletedZone and networkFailure pauses sync")
    func mixedPartialFailureWithPurgeAndNetworkPauses() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let mixed = CKError(
            .partialFailure,
            userInfo: [
                CKPartialErrorsByItemIDKey: [
                    "a": CKError(.userDeletedZone), "b": CKError(.networkFailure)
                ]
            ])
        let adapter = fixture.adapter(
            pollHooks: .init(
                databasePage: { _ in throw mixed },
                zonePage: { _, _ in .init(records: [], token: Data([1])) }))
        await #expect(throws: CancellationError.self) { try await adapter.start() }
        let statuses = fixture.statuses.withLock { $0 }
        #expect(statuses.last == .paused(.iCloudDataDeleted))
        #expect(fixture.bridgeState.withLock { $0.sendCalls == 0 })
    }

    @Test("cancelled task during purge poll never emits failed unknown or iCloudFull")
    func cancelledPollWithPurgeNeverEmitsFailureOrQuota() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let adapter = fixture.adapter(
            pollHooks: .init(
                databasePage: { _ in
                    entered.continuation.yield()
                    for await _ in release.stream { break }
                    return .init(
                        changedZones: [],
                        deletedZones: [ClipRecordMapper.zoneName: .purged],
                        token: Data([9]))
                },
                zonePage: { _, _ in .init(records: [], token: Data([10])) }))
        let task = Task { try await adapter.start() }
        for await _ in entered.stream { break }
        task.cancel()
        release.continuation.finish()
        await #expect(throws: CancellationError.self) { try await task.value }
        let statuses = fixture.statuses.withLock { $0 }
        #expect(!statuses.contains(.failed(.unknown)))
        #expect(!statuses.contains(.paused(.iCloudFull)))
    }

    @Test("handleFailedSave after stop does not emit quota pause or log diagnostics")
    func handleFailedSaveAfterStopIsNoOp() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let (record, url) = try fixture.stageRecordWithAsset()
        defer { try? FileManager.default.removeItem(at: url) }
        let adapter = fixture.adapter()
        await adapter.trackStagedAsset(for: record)
        await adapter.handlePurgedZones([ClipRecordMapper.zoneName])
        let entriesBefore = fixture.diagnostics.entries.count

        await adapter.handleFailedSave(record: record, error: CKError(.quotaExceeded))

        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(fixture.statuses.withLock { $0 } == [.paused(.iCloudDataDeleted)])
        #expect(fixture.diagnostics.entries.count == entriesBefore)
    }
}
