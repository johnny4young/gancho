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

    @Test("Marking an old pinned clip as secret drops its title and starts the full lifetime")
    func markSensitiveRestartsLifetime() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("clip-sensitivity-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = GRDBClipboardStore(
            writer: try DatabaseQueue(), blobs: BlobStore(directory: directory))
        try store.migrate()
        let now = Date()
        let stored = try await store.insert(
            ClipItem(
                createdAt: now.addingTimeInterval(-86_400), title: "Prod billing key",
                preview: "plain", contentHash: "p", isPinned: true),
            content: .text("not detected"))

        let marked = try #require(
            try await store.markSensitive(
                id: stored.id, kind: .secret, preview: "masked",
                expiresAt: now.addingTimeInterval(600), now: now))
        #expect(marked.item.title.isEmpty, "a generated title can describe the secret")
        #expect(abs(marked.item.createdAt.timeIntervalSince(now)) < 1)

        let retention = RetentionEngine(store: store)
        let policy = RetentionPolicy(sensitiveLifetime: 600)
        try await retention.runPurge(policy: policy, now: now.addingTimeInterval(300))
        #expect(try await store.item(id: stored.id) != nil, "the countdown still has time left")
        try await retention.runPurge(policy: policy, now: now.addingTimeInterval(601))
        #expect(try await store.item(id: stored.id) == nil)
    }
}
