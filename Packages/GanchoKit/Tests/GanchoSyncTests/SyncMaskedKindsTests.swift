import CloudKit
import Foundation
import Testing

@testable import GanchoKit
@testable import GanchoSync

@Suite("SyncOutboundWork masked-kind defense in depth")
struct SyncMaskedKindsTests {
    @Test("prepare refuses to build CKRecords even if a store leaks masked kinds")
    func prepareRefusesMaskedKindsFromLeakyStore() async throws {
        let jwt = ClipItem(
            kind: .jwt, preview: "●●●● w5c", contentHash: "jwt-1", isSensitive: false)
        let card = ClipItem(
            kind: .creditCard, preview: "●●●● 1111", contentHash: "card-1", isSensitive: false)
        let secret = ClipItem(
            kind: .secret, preview: "●●●● 4Q2v", contentHash: "sec-1", isSensitive: false)
        let clipZone = CKRecordZone.ID(
            zoneName: ClipRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)
        let boardZone = CKRecordZone.ID(
            zoneName: BoardRecordMapper.zoneName, ownerName: CKCurrentUserDefaultName)
        let work = SyncOutboundWork(
            store: LeakyMaskedPendingStore(entries: [
                jwt.id: (jwt, .text("synthetic-jwt")),
                card.id: (card, .text("synthetic-card")),
                secret.id: (secret, .text("synthetic-secret"))
            ]),
            clipZone: clipZone,
            boardZone: boardZone,
            maxAssetBytes: ClipRecordMapper.defaultMaxAssetBytes)
        let ids = [jwt.id, card.id, secret.id].map {
            CKRecord.ID(recordName: $0.uuidString, zoneID: clipZone)
        }

        let prepared = try await work.prepare(ids)
        #expect(prepared.records.isEmpty && prepared.unreadable.isEmpty)
    }
}

private struct LeakyMaskedPendingStore: SyncLocalStore {
    let entries: [UUID: (item: ClipItem, content: ClipContent?)]

    func pendingUploads() async throws -> [(item: ClipItem, content: ClipContent?)] {
        Array(entries.values)
    }
    func pendingUploadCount() async throws -> Int { entries.count }
    func pendingUploadIDs() async throws -> [UUID] { Array(entries.keys) }
    func pendingUpload(id: UUID) async throws -> (item: ClipItem, content: ClipContent?)? {
        entries[id]
    }
    func pendingDeletionRecordIDs() async throws -> [String] { [] }
    func markUploaded(id: UUID, systemFields: Data, uploadedAt: Date?) async throws {}
    func systemFields(for id: UUID) async throws -> Data? { nil }
    func markNeedsUpload(id: UUID) async throws {}
    func applyRemoteUpsert(
        _ item: ClipItem, content: ClipContent?, systemFields: Data
    ) async throws -> Bool { false }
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
