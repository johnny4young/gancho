import CloudKit
import Foundation
import GRDB
import Synchronization
import Testing

@_spi(GanchoInternal) @testable import GanchoKit
@testable import GanchoSync

@Suite("Sync outbound durable outcomes")
struct SyncOutboundWorkTests {
    fileprivate struct Fixture {
        let writer: DatabaseQueue
        let store: GRDBClipboardStore
        let work: SyncOutboundWork
        let directory: URL

        init(maxAssetBytes: Int = ClipRecordMapper.defaultMaxAssetBytes) throws {
            writer = try DatabaseQueue()
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString)
            store = GRDBClipboardStore(writer: writer, blobs: BlobStore(directory: directory))
            try store.migrate()
            work = SyncOutboundWork(
                store: store,
                clipZone: .init(
                    zoneName: ClipRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName),
                boardZone: .init(
                    zoneName: BoardRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName),
                maxAssetBytes: maxAssetBytes)
        }

        func record(_ item: ClipItem) throws -> CKRecord {
            try #require(
                ClipRecordMapper.record(
                    for: item, content: .text("synthetic"), systemFields: nil, zoneID: work.clipZone
                ))
        }

        func insert() async throws -> ClipItem {
            let item = ClipItem(
                updatedAt: Date(timeIntervalSince1970: 1000),
                preview: "synthetic", contentHash: UUID().uuidString)
            try await store.insert(item, content: .text("synthetic"))
            return item
        }

        func clean() { try? FileManager.default.removeItem(at: directory) }
    }

    @Test("Failed reads cannot become empty pending work, zero count or missing records")
    func failedReads() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        let id = try fixture.record(item).recordID
        try await fixture.writer.write { db in try db.execute(sql: "DROP TABLE sync_tombstone") }
        await #expect(throws: (any Error).self) { try await fixture.work.pending() }
        await #expect(throws: (any Error).self) { try await fixture.work.pendingCount() }
        try await fixture.writer.write { db in try db.execute(sql: "DROP TABLE clip") }
        await #expect(throws: (any Error).self) { try await fixture.work.prepare([id]) }
    }

    @Test("Ack failure retains durable dirty row; a later ack succeeds")
    func ackFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        let record = try fixture.record(item)
        try await fixture.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_ack BEFORE UPDATE OF syncSystemFields ON clip
                    BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END
                    """)
        }
        await #expect(throws: (any Error).self) { try await fixture.work.acknowledge(record) }
        #expect(try await fixture.store.pendingUploadIDs() == [item.id])
        #expect(try await fixture.store.systemFields(for: item.id) == nil)
        try await fixture.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_ack") }
        try await fixture.work.acknowledge(record)
        #expect(try await fixture.store.pendingUploadIDs().isEmpty)
    }

    @Test("An old upload ack stores its change tag without clearing a newer local edit")
    func lateClipAck() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        let record = try fixture.record(item)
        try await fixture.store.updateTitle(id: item.id, title: "newer synthetic title")
        try await fixture.work.acknowledge(record)
        #expect(try await fixture.store.pendingUploadIDs() == [item.id])
        #expect(try await fixture.store.systemFields(for: item.id) != nil)
        let newest = try #require(try await fixture.store.pendingUpload(id: item.id)?.item)
        try await fixture.work.acknowledge(fixture.record(newest))
        #expect(try await fixture.store.pendingUploadIDs().isEmpty)
    }

    @Test("A pre-deletion clip ack cannot clear a removed board membership")
    func lateClipAckAfterBoardDeletion() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        let board = try await fixture.store.createPinboard(name: "synthetic board")
        try await fixture.store.assign(clipID: item.id, toBoard: board.id)
        let recordID = try fixture.record(item).recordID
        let inFlight = try #require(try await fixture.work.prepare([recordID]).records[recordID])
        let uploadedAt = try #require(inFlight["updatedAt"] as? Date)
        #expect(ClipRecordMapper.boardIDs(from: inFlight) == [board.id])

        // The delete happens after preparation but can share its timestamp.
        try await fixture.store.deletePinboardForSync(id: board.id, now: uploadedAt)
        try await fixture.work.acknowledge(inFlight)

        #expect(try await fixture.store.pendingUploadIDs() == [item.id])
        let newest = try #require(try await fixture.store.pendingUpload(id: item.id)?.item)
        #expect(newest.updatedAt > uploadedAt)
        let replacement = try #require(try await fixture.work.prepare([recordID]).records[recordID])
        #expect(ClipRecordMapper.boardIDs(from: replacement).isEmpty)
        try await fixture.work.acknowledge(replacement)
        #expect(try await fixture.store.pendingUploadIDs().isEmpty)
    }

    @Test("An old board ack preserves the renamed board as pending")
    func lateBoardAck() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let board = Pinboard(name: "synthetic", createdAt: Date(timeIntervalSince1970: 1000))
        try await fixture.store.applyRemoteBoardUpsert(board, systemFields: Data())
        let record = try #require(
            BoardRecordMapper.record(
                for: board, systemFields: nil, zoneID: fixture.work.boardZone))
        try await fixture.writer.write { db in
            try db.execute(
                sql: "UPDATE pinboard SET name = 'newer', needsUpload = 1 WHERE id = ?",
                arguments: [board.id.uuidString])
        }
        try await fixture.work.acknowledge(record)
        #expect(try await fixture.store.pendingBoardUploads().map(\.id).contains(board.id))
        let newest = try #require(
            try await fixture.store.pendingBoardUploads().first { $0.id == board.id })
        let newestRecord = try #require(
            BoardRecordMapper.record(
                for: newest, systemFields: nil, zoneID: fixture.work.boardZone))
        try await fixture.work.acknowledge(newestRecord)
        #expect(try await !fixture.store.pendingBoardUploads().map(\.id).contains(board.id))
    }

    @Test("Failed deletion ack keeps tombstone across store reconstruction")
    func tombstoneFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        try await fixture.store.deleteForSync(id: item.id)
        let id = try fixture.record(item).recordID
        try await fixture.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_delete BEFORE DELETE ON sync_tombstone
                    BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END
                    """)
        }
        await #expect(throws: (any Error).self) { try await fixture.work.acknowledgeDeletion(id) }
        let reopened = GRDBClipboardStore(
            writer: fixture.writer, blobs: BlobStore(directory: fixture.directory))
        #expect(try await reopened.pendingDeletionRecordIDs() == [item.id.uuidString])
        try await fixture.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_delete") }
        try await fixture.work.acknowledgeDeletion(id)
        #expect(try await reopened.pendingDeletionRecordIDs().isEmpty)
    }

    @Test("Conflict store failure throws, unlike a verified local or server win")
    func conflicts() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        let record = try fixture.record(item)
        try await fixture.store.updateTitle(id: item.id, title: "newer")
        #expect(try await fixture.work.resolveConflict(record))
        try await fixture.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_conflict BEFORE UPDATE ON clip
                    BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END
                    """)
        }
        await #expect(throws: (any Error).self) { try await fixture.work.resolveConflict(record) }
        try await fixture.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_conflict") }
        record["updatedAt"] = Date().addingTimeInterval(60)
        #expect(try await !fixture.work.resolveConflict(record))
        #expect(try await fixture.store.pendingUploadIDs().isEmpty)
    }

    @Test("Adapter cannot report up-to-date after a local read failure")
    func truthfulStatus() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let statuses = Mutex<[SyncStatus]>([])
        let adapter = CKSyncEngineAdapter(
            store: fixture.store, containerIdentifier: "iCloud.test.gancho",
            stateStore: .init(load: { nil }, save: { _ in }),
            onStatus: { status in statuses.withLock { $0.append(status) } })
        try await fixture.writer.write { db in try db.execute(sql: "DROP TABLE sync_tombstone") }
        await adapter.emitCurrentStatus()
        #expect(statuses.withLock { $0 } == [.failed(.unknown)])
    }
    @Test("Failed durable intent is not scheduled and remains visible until persisted")
    func intentFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        try await fixture.store.markUploaded(id: item.id, systemFields: Data([1]))
        let statuses = Mutex<[SyncStatus]>([])
        let adapter = CKSyncEngineAdapter(
            store: fixture.store, containerIdentifier: "iCloud.test.gancho",
            stateStore: .init(load: { nil }, save: { _ in }),
            onStatus: { status in statuses.withLock { $0.append(status) } })
        try await fixture.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_intent BEFORE UPDATE OF needsUpload ON clip
                    BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END
                    """)
        }
        // Failure returns before constructing CKSyncEngine: no account/network.
        await adapter.enqueue([item])
        await adapter.emitCurrentStatus()
        #expect(statuses.withLock { $0.last } == .failed(.unknown))
        #expect(try await fixture.store.pendingUploadIDs().isEmpty)
        try await fixture.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_intent") }
        try await adapter.retryUploadIntents()
        #expect(try await fixture.store.pendingUploadIDs() == [item.id])
        await adapter.emitCurrentStatus()
        #expect(statuses.withLock { $0.last } == .pending(try await fixture.work.pendingCount()))
    }

    @Test("Identity reset journal survives a partial write and resumes after restart")
    func resetReplay() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        try await fixture.store.markUploaded(id: item.id, systemFields: Data([1]))
        let bytes = Mutex<Data?>(nil)
        let journal = SyncStateStore(
            load: { bytes.withLock { $0 } },
            save: { data in bytes.withLock { $0 = data } })
        func adapter() -> CKSyncEngineAdapter {
            CKSyncEngineAdapter(
                store: fixture.store, containerIdentifier: "iCloud.test.gancho",
                stateStore: .init(load: { nil }, save: { _ in }), pollStateStore: journal)
        }
        try await fixture.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_reset BEFORE UPDATE OF syncSystemFields ON pinboard
                    BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END
                    """)
        }
        let zones: Set<String> = [fixture.work.clipZone.zoneName, fixture.work.boardZone.zoneName]
        await #expect(throws: (any Error).self) {
            try await adapter().beginIdentityReset(zones: zones)
        }
        #expect(SyncPollTokens.load(from: journal).identityResetZones == zones)
        #expect(try await fixture.store.systemFields(for: item.id) == nil)
        try await fixture.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_reset") }
        try await adapter().completeIdentityReset()
        #expect(SyncPollTokens.load(from: journal).identityResetZones == nil)
        #expect(try await fixture.store.pendingUploadIDs() == [item.id])
    }

    @Test("A reset journal write failure prevents identity mutation")
    func resetJournalFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        try await fixture.store.markUploaded(id: item.id, systemFields: Data([1]))
        let adapter = CKSyncEngineAdapter(
            store: fixture.store, containerIdentifier: "iCloud.test.gancho",
            stateStore: .init(load: { nil }, save: { _ in }),
            pollStateStore: .init(
                load: { nil }, save: { _ in throw SyncOutboundFailure.localWrite }))
        await #expect(throws: (any Error).self) {
            try await adapter.beginIdentityReset(zones: [fixture.work.clipZone.zoneName])
        }
        #expect(try await fixture.store.systemFields(for: item.id) == Data([1]))
        #expect(try await fixture.store.pendingUploadIDs().isEmpty)
    }

    @Test("Preparation distinguishes a confirmed missing row from a failed read")
    func preparationControls() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        let recordID = try fixture.record(item).recordID
        let records = try await fixture.work.prepare([recordID]).records
        #expect(records[recordID]?.encryptedValues["contentText"] as? String == "synthetic")
        try await fixture.store.deleteForSync(id: item.id)
        #expect(try await fixture.work.prepare([recordID]).records.isEmpty)
        #expect(try await fixture.work.pending().clipDeletionRecordNames == [item.id.uuidString])
    }

    @Test("Board acknowledgement and conflict write errors remain errors")
    func boardWriteFailures() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let board = Pinboard(name: "synthetic", createdAt: Date(timeIntervalSince1970: 1000))
        try await fixture.store.applyRemoteBoardUpsert(board, systemFields: Data())
        try await fixture.store.markBoardNeedsUpload(id: board.id)
        let record = try #require(
            BoardRecordMapper.record(
                for: board, systemFields: nil, zoneID: fixture.work.boardZone))
        try await fixture.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_board BEFORE UPDATE ON pinboard
                    BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END
                    """)
        }
        await #expect(throws: (any Error).self) { try await fixture.work.acknowledge(record) }
        await #expect(throws: (any Error).self) { try await fixture.work.resolveConflict(record) }
        #expect(try await fixture.store.pendingBoardUploads().map(\.id).contains(board.id))
        try await fixture.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_board") }
        #expect(try await !fixture.work.resolveConflict(record))
        #expect(try await !fixture.store.pendingBoardUploads().map(\.id).contains(board.id))
    }

    @Test("A persisted incomplete reset cannot report a resting success state")
    func resetStatus() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        var tokens = SyncPollTokens()
        tokens.identityResetZones = [fixture.work.clipZone.zoneName]
        let data = try PropertyListEncoder().encode(tokens)
        let statuses = Mutex<[SyncStatus]>([])
        let adapter = CKSyncEngineAdapter(
            store: fixture.store, containerIdentifier: "iCloud.test.gancho",
            stateStore: .init(load: { nil }, save: { _ in }),
            onStatus: { status in statuses.withLock { $0.append(status) } },
            pollStateStore: .init(load: { data }, save: { _ in }))
        await adapter.emitCurrentStatus()
        #expect(statuses.withLock { $0 } == [.syncing])
    }

    @Test(
        "Polling deleted or missing zones re-flags local rows without a push callback",
        arguments: [false, true])
    func polledZoneReset(missing: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        try await fixture.store.markUploaded(id: item.id, systemFields: Data([1]))
        let zone = fixture.work.clipZone.zoneName
        let adapter = CKSyncEngineAdapter(
            store: fixture.store, containerIdentifier: "iCloud.test.gancho",
            stateStore: .init(load: { nil }, save: { _ in }))
        let driver = SyncPullDriver(
            databasePage: { _ in
                .init(
                    changedZones: missing ? [zone] : [],
                    deletedZones: missing ? [] : [zone], token: Data([3]))
            },
            zonePage: { _, _ in throw CKError(.zoneNotFound) },
            apply: { _, _ in Issue.record("a missing zone has no records to apply") },
            resetZones: { zones in
                try await adapter.beginIdentityReset(zones: zones, interruptReceive: false)
            })
        let checkpoint = SyncPollTokens(database: Data([1]), zones: [zone: Data([2])])
        let next = try await driver.pull(from: checkpoint, zones: [zone])
        #expect(next.database == Data([3]))
        #expect(next.zones[zone] == nil)
        #expect(try await fixture.store.systemFields(for: item.id) == nil)
        #expect(try await fixture.store.pendingUploadIDs() == [item.id])
    }

    @Test("A polled reset write failure cannot acknowledge the new database checkpoint")
    func polledResetFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        try await fixture.store.markUploaded(id: item.id, systemFields: Data([1]))
        let zone = fixture.work.clipZone.zoneName
        let bytes = Mutex<Data?>(nil)
        let journal = SyncStateStore(
            load: { bytes.withLock { $0 } },
            save: { data in bytes.withLock { $0 = data } })
        let adapter = CKSyncEngineAdapter(
            store: fixture.store, containerIdentifier: "iCloud.test.gancho",
            stateStore: .init(load: { nil }, save: { _ in }), pollStateStore: journal)
        try await fixture.writer.write { db in
            try db.execute(
                sql: """
                    CREATE TRIGGER fail_polled_reset BEFORE UPDATE OF syncSystemFields ON clip
                    BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END
                    """)
        }
        let driver = SyncPullDriver(
            databasePage: { _ in .init(changedZones: [], deletedZones: [zone], token: Data([3])) },
            zonePage: { _, _ in .init(records: [], token: Data([4])) },
            apply: { _, _ in },
            resetZones: { zones in
                try await adapter.beginIdentityReset(zones: zones, interruptReceive: false)
            })
        await #expect(throws: (any Error).self) {
            try await driver.pull(from: .init(database: Data([1])), zones: [zone])
        }
        #expect(SyncPollTokens.load(from: journal).database != Data([3]))
        #expect(SyncPollTokens.load(from: journal).identityResetZones == [zone])
        #expect(try await fixture.store.systemFields(for: item.id) == Data([1]))
    }

    @Test("Polling ignores identity resets for zones the adapter does not own")
    func unrelatedZoneDeletion() async throws {
        let driver = SyncPullDriver(
            databasePage: { _ in
                .init(changedZones: [], deletedZones: ["unrelated"], token: Data([3]))
            },
            zonePage: { _, _ in .init(records: [], token: Data([4])) },
            apply: { _, _ in },
            resetZones: { _ in Issue.record("unowned zone must not reset local data") })
        let next = try await driver.pull(from: .init(), zones: ["clips"])
        #expect(next.database == Data([3]))
    }

}

extension SyncOutboundWorkTests {
    @Test(
        "A server win over a protected restore sends the protection again",
        arguments: [GanchoArchive.RestoreProtection.pinAtRisk, .putAtRiskInBoard(name: "Restored")])
    func conflictResendsRestoredProtection(
        _ protection: GanchoArchive.RestoreProtection
    ) async throws {
        let source = try Fixture()
        let target = try Fixture()
        defer {
            source.clean()
            target.clean()
        }
        // Whole seconds: the store keeps milliseconds, and a rounded-up date
        // would make the same server copy look older.
        let old = Date(timeIntervalSince1970: 1_600_000_000)
        let item = ClipItem(
            createdAt: old, updatedAt: old, preview: "synthetic", contentHash: "old")
        try await source.store.insert(item, content: .text("synthetic"))
        let backup = source.directory.appendingPathComponent("backup")
        try await GanchoArchive.export(from: source.store, to: backup)
        try await GanchoArchive.restore(
            from: backup, into: target.store, protection: protection,
            policy: RetentionPolicy(global: .year))
        let server = try target.record(item)
        server["updatedAt"] = item.updatedAt.addingTimeInterval(60)

        #expect(try await target.work.resolveConflict(server))
        #expect(try await target.store.pendingUploadIDs() == [item.id])

        // Once the server has the pin, the same win has nothing left to send.
        guard protection == .pinAtRisk else { return }
        server["isPinned"] = 1
        #expect(try await !target.work.resolveConflict(server))
    }

    @Test("A conflicted save never requests an upload for a locally deleted clip")
    func deletedClipConflictDoesNotRequestSave() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        let server = try fixture.record(item)
        try await fixture.store.deleteForSync(id: item.id)

        #expect(try await !fixture.work.resolveConflict(server))
        #expect(try await fixture.store.pendingUploadIDs().isEmpty)
        #expect(try await fixture.store.pendingDeletionRecordIDs() == [item.id.uuidString])
    }

    @Test("An unreadable clip is skipped while the rest of its batch uploads")
    func unreadableClipDoesNotBlockBatch() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let good = try await fixture.insert()
        // Sealed under a key this store lacks, so reading its blob throws.
        let sealing = GRDBClipboardStore(
            writer: fixture.writer,
            blobs: BlobStore(
                directory: fixture.directory,
                encryptionKeyData: BlobStore.encryptionKeyData(for: "synthetic")))
        let unreadable = ClipItem(kind: .image, preview: "Image", contentHash: "synthetic-image")
        try await sealing.insert(
            unreadable, content: .binary(data: Data([1, 2, 3]), typeIdentifier: "public.png"))
        let goodID = try fixture.record(good).recordID
        let unreadableID = CKRecord.ID(
            recordName: unreadable.id.uuidString, zoneID: fixture.work.clipZone)

        let prepared = try await fixture.work.prepare([unreadableID, goodID])
        #expect(prepared.records[goodID] != nil)
        #expect(prepared.records[unreadableID] == nil)
        #expect(prepared.unreadable == [unreadableID])
        #expect(Set(try await fixture.store.pendingUploadIDs()) == [good.id, unreadable.id])

        // Once the healthy backlog has drained, the lone row still must not fail the batch.
        let alone = try await fixture.work.prepare([unreadableID])
        #expect(alone.records.isEmpty)
        #expect(alone.unreadable == [unreadableID])
    }

    @Test("A clip too large to sync leaves the queue until its next edit")
    func oversizedClipStaysLocal() async throws {
        let fixture = try Fixture(maxAssetBytes: 4)
        defer { fixture.clean() }
        let big = ClipItem(
            updatedAt: Date(timeIntervalSince1970: 1000), kind: .image, preview: "Image",
            contentHash: "big")
        try await fixture.store.insert(
            big, content: .binary(data: Data(count: 5), typeIdentifier: "public.png"))
        let small = try await fixture.insert()
        let ids = [big.id, small.id].map {
            CKRecord.ID(recordName: $0.uuidString, zoneID: fixture.work.clipZone)
        }

        let prepared = try await fixture.work.prepare(ids)
        #expect(Array(prepared.records.keys) == [ids[1]])
        #expect(prepared.unreadable.isEmpty)
        #expect(prepared.tooLarge == [ids[0]])
        #expect(try await fixture.store.pendingUploadIDs() == [small.id])
        #expect(try await fixture.store.uploadState(id: big.id) == .localOnly)

        try await fixture.store.setPinned(id: big.id, true)
        #expect(try await fixture.store.uploadState(id: big.id) == .waiting)
        // An edit made while the clip was being prepared keeps it in the queue.
        try await fixture.store.markSyncSkipped(id: big.id, editedAt: big.updatedAt)
        #expect(try await fixture.store.uploadState(id: big.id) == .waiting)
    }

    @Test("A store failure still throws when the batch also holds a skippable ID")
    func storeFailureInMixedBatchThrows() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        let id = try fixture.record(item).recordID
        let malformed = CKRecord.ID(recordName: "not-a-uuid", zoneID: fixture.work.clipZone)
        let empty = try await fixture.work.prepare([malformed])
        #expect(empty.records.isEmpty)
        #expect(empty.unreadable.isEmpty)

        try await fixture.writer.write { db in try db.execute(sql: "DROP TABLE clip") }
        await #expect(throws: (any Error).self) {
            try await fixture.work.prepare([malformed, id])
        }
    }

    @Test("Corrupt local system fields fall back to a fresh record instead of blocking")
    func corruptFields() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        let other = try await fixture.insert()
        try await fixture.store.markUploaded(id: item.id, systemFields: Data([1]))
        try await fixture.store.markNeedsUpload(id: item.id)
        let id = try fixture.record(item).recordID
        let otherID = try fixture.record(other).recordID
        let prepared = try await fixture.work.prepare([id, otherID]).records
        #expect(prepared[id] != nil)
        #expect(prepared[id]?.recordChangeTag == nil)
        #expect(prepared[otherID] != nil)
        #expect(Set(try await fixture.store.pendingUploadIDs()) == [item.id, other.id])
    }

    @Test("A sub-millisecond round-trip difference still acknowledges the same revision")
    func clipAckTolerance() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        let record = try fixture.record(item)
        record["updatedAt"] = item.updatedAt.addingTimeInterval(0.0002)
        try await fixture.work.acknowledge(record)
        #expect(try await fixture.store.pendingUploadIDs().isEmpty)
    }

    @Test("A board ack ignores createdAt precision and compares editable fields")
    func boardAckIgnoresCreatedAtPrecision() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let board = Pinboard(name: "synthetic", createdAt: Date(timeIntervalSince1970: 1000))
        try await fixture.store.applyRemoteBoardUpsert(board, systemFields: Data())
        try await fixture.store.markBoardNeedsUpload(id: board.id)
        let record = try #require(
            BoardRecordMapper.record(
                for: board, systemFields: nil, zoneID: fixture.work.boardZone))
        record["createdAt"] = board.createdAt.addingTimeInterval(0.0003)
        try await fixture.work.acknowledge(record)
        #expect(try await !fixture.store.pendingBoardUploads().map(\.id).contains(board.id))
    }

    @Test("A server-wins conflict that drops a pending-deleted board is sent again")
    func serverWinThatStaysDirty() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let item = try await fixture.insert()
        let board = try await fixture.store.createPinboard(name: "synthetic board")
        try await fixture.store.assign(clipID: item.id, toBoard: board.id)
        try await fixture.store.deletePinboardForSync(id: board.id)
        // A newer server copy from another device still names the deleted board.
        var newer = item
        newer.updatedAt = Date().addingTimeInterval(60)
        let server = try #require(
            ClipRecordMapper.record(
                for: newer, content: .text("synthetic"), systemFields: nil,
                zoneID: fixture.work.clipZone, boardIDs: [board.id]))

        #expect(try await fixture.work.resolveConflict(server))
        #expect(try await fixture.store.boardIDs(forClip: item.id).isEmpty)
        #expect(try await fixture.store.pendingUploadIDs() == [item.id])
        let replacement = try #require(
            try await fixture.work.prepare([server.recordID]).records[server.recordID])
        #expect(ClipRecordMapper.boardIDs(from: replacement).isEmpty)
    }

    @Test("Only fetched clips the apply left dirty are registered for sending")
    func fetchedClipsLeftDirty() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let deleted = try await fixture.store.createPinboard(name: "synthetic deleted")
        try await fixture.store.deletePinboardForSync(id: deleted.id)
        let kept = try await fixture.store.createPinboard(name: "synthetic kept")
        try await fixture.store.markBoardUploaded(id: kept.id, systemFields: Data([1]))
        let stale = ClipItem(preview: "synthetic", contentHash: UUID().uuidString)
        let clean = ClipItem(preview: "synthetic", contentHash: UUID().uuidString)
        let staleRecord = try #require(
            ClipRecordMapper.record(
                for: stale, content: .text("synthetic"), systemFields: nil,
                zoneID: fixture.work.clipZone, boardIDs: [deleted.id]))
        let cleanRecord = try #require(
            ClipRecordMapper.record(
                for: clean, content: .text("synthetic"), systemFields: nil,
                zoneID: fixture.work.clipZone, boardIDs: [kept.id]))
        let adapter = CKSyncEngineAdapter(
            store: fixture.store, containerIdentifier: "iCloud.test.gancho",
            stateStore: .init(load: { nil }, save: { _ in }))

        try await adapter.applyFetched(records: [staleRecord, cleanRecord], deletions: [])

        let keptID = CKRecord.ID(recordName: kept.id.uuidString, zoneID: fixture.work.boardZone)
        let dirty = try await fixture.work.stillDirty(
            [staleRecord.recordID, cleanRecord.recordID, keptID])
        #expect(dirty == [staleRecord.recordID])
    }
}

extension SyncOutboundWorkTests {
    @Test("A secret is never pending and never becomes a record")
    func secretNeverBecomesARecord() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let secret = ClipItem(
            kind: .secret, preview: "●●●● 4Q2v", contentHash: "s", isSensitive: true)
        try await fixture.store.insert(secret, content: .text("synthetic key"))
        try await fixture.store.markNeedsUpload(id: secret.id)
        let recordID = CKRecord.ID(recordName: secret.id.uuidString, zoneID: fixture.work.clipZone)

        let pending = try await fixture.work.pending()
        let prepared = try await fixture.work.prepare([recordID])

        #expect(pending.clipUploadIDs.isEmpty && pending.clipDeletionRecordNames.isEmpty)
        #expect(
            try await fixture.work.pendingCount()
                == pending.boardUploadIDs.count + pending.boardDeletionRecordNames.count)
        #expect(prepared.records.isEmpty && prepared.unreadable.isEmpty)
    }

    @Test("Fresh clip winning conflict against an older server record still requests resend")
    func freshClipConflictLocalWinResends() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let newer = Date(timeIntervalSince1970: 2_000)
        let local = ClipItem(updatedAt: newer, preview: "local newer", contentHash: "h-local")
        try await fixture.store.insert(local, content: .text("local newer"))

        var older = local
        older.updatedAt = newer.addingTimeInterval(-60)
        let serverRecord = try fixture.record(older)

        #expect(try await fixture.work.resolveConflict(serverRecord))
        #expect(try await fixture.store.pendingUploadIDs() == [local.id])
    }

    @Test("Retracted remote secrets surface as pending deletions on fetch and conflict")
    func retractedRemoteSecretQueuesDeletion() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let fetchedSecret = ClipItem(
            kind: .secret, preview: "●●●● 1234", contentHash: "sec-1", isSensitive: true)
        let fetchedRecord = try fixture.record(fetchedSecret)
        let adapter = CKSyncEngineAdapter(
            store: fixture.store, containerIdentifier: "iCloud.test.gancho",
            stateStore: .init(load: { nil }, save: { _ in }))

        try await adapter.applyFetched(records: [fetchedRecord], deletions: [])
        #expect(
            try await fixture.work.stillPendingDeletions([fetchedRecord.recordID])
                == [fetchedRecord.recordID])
        #expect(try await fixture.work.stillDirty([fetchedRecord.recordID]).isEmpty)

        // Same when a conflict serverRecord turns out to be a remote secret.
        let conflictSecret = ClipItem(
            kind: .secret, preview: "●●●● 5678", contentHash: "sec-2", isSensitive: true)
        let conflictRecord = try fixture.record(conflictSecret)
        let needsSave = try await fixture.work.resolveConflict(conflictRecord)
        #expect(!needsSave)
        #expect(
            try await fixture.work.stillPendingDeletions([conflictRecord.recordID])
                == [conflictRecord.recordID])
    }

    @Test("Bare JWT and credit card clips never become sync records and retract when fetched")
    func maskedKindsNeverBecomeRecordsAndRetract() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let jwt = ClipItem(
            kind: .jwt, preview: "●●●● w5c", contentHash: "jwt-1", isSensitive: false)
        let card = ClipItem(
            kind: .creditCard, preview: "●●●● 1111", contentHash: "card-1", isSensitive: false)
        try await fixture.store.insert(jwt, content: .text("synthetic-jwt"))
        try await fixture.store.insert(card, content: .text("synthetic-card"))
        try await fixture.store.markNeedsUpload(id: jwt.id)
        try await fixture.store.markNeedsUpload(id: card.id)

        let ids = [jwt.id, card.id].map {
            CKRecord.ID(recordName: $0.uuidString, zoneID: fixture.work.clipZone)
        }
        let pending = try await fixture.work.pending()
        let prepared = try await fixture.work.prepare(ids)
        #expect(pending.clipUploadIDs.isEmpty && pending.clipDeletionRecordNames.isEmpty)
        #expect(prepared.records.isEmpty && prepared.unreadable.isEmpty)

        // Defense in depth: even if a custom store returned a masked kind from
        // pendingUpload(id:), SyncOutboundWork must still refuse to build a CKRecord.
        let remoteJWT = ClipItem(
            kind: .jwt, preview: "●●●● z9y8", contentHash: "jwt-remote", isSensitive: false)
        let remoteRecord = try fixture.record(remoteJWT)
        let adapter = CKSyncEngineAdapter(
            store: fixture.store, containerIdentifier: "iCloud.test.gancho",
            stateStore: .init(load: { nil }, save: { _ in }))
        try await adapter.applyFetched(records: [remoteRecord], deletions: [])
        #expect(
            try await fixture.work.stillPendingDeletions([remoteRecord.recordID])
                == [remoteRecord.recordID])
    }
}
