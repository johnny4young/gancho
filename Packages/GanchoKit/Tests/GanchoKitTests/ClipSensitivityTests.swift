import Foundation
import GRDB
import Testing

@_spi(GanchoInternal) @testable import GanchoKit

@Suite("Clip sensitivity — Not a secret store write")
struct ClipSensitivityTests {
    @Test("Demoting a secret cancels its pending iCloud deletion")
    func demotionClearsPendingTombstone() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("clip-sensitivity-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try DatabaseQueue()
        let store = GRDBClipboardStore(writer: writer, blobs: BlobStore(directory: directory))
        try store.migrate()
        let stored = try await store.insert(
            ClipItem(kind: .secret, preview: "masked", contentHash: "s", isSensitive: true),
            content: .text("not really a secret"))
        try await writer.write { db in
            try GRDBClipboardStore.retractRemoteSecret(stored.id, in: db)
        }
        #expect(try await store.pendingDeletionRecordIDs() == [stored.id.uuidString])

        let demoted = try await store.markNotSensitive(
            id: stored.id, kind: .text, preview: "not really a secret", contentHash: "t")

        #expect(demoted?.isSensitive == false)
        #expect(try await store.pendingDeletionRecordIDs().isEmpty)
    }
}
